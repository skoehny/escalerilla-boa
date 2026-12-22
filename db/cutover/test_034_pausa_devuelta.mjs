// Test de la mig 034: la pausa por desafío se contabiliza y, si el desafío no se
// juega, se devuelve; los umbrales se cobran por cruce (umbral_aplicado).
// Reproduce el caso real (Cristian Inostroza: encadenar desafíos que expiran) y
// verifica que ya no protege. Incluye regresión de lo que NO debe cambiar.
// Corre TODO dentro de una transacción que termina en ROLLBACK: no deja rastro
// en la base de test.
import { readFileSync } from 'fs'
import { Client } from 'pg'

for (const line of readFileSync('.env', 'utf8').split('\n')) {
  const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*)\s*$/)
  if (m && !process.env[m[1]]) process.env[m[1]] = m[2].trim()
}
const url = process.env.DATABASE_URL
if (url.includes('rnaqvfmuslddeecgscox')) { console.error('PRODUCCION. Abortando.'); process.exit(1) }

const c = new Client({ connectionString: url, ssl: { rejectUnauthorized: false } })
await c.connect()
const q = async (sql, p) => (await c.query(sql, p)).rows
const one = async (sql, p) => (await q(sql, p))[0]
const ficha = (id) => one(
  `select posicion pos, nombre||' '||apellido j, dias_inactivo d, umbral_aplicado u,
          lesionado les, coalesce(lesion_nota,'') nota from players where id=$1`, [id])
const enPos = (pos) => one(
  `select id, posicion pos, nombre||' '||apellido j, dias_inactivo d, lesionado les
     from players where activo and posicion=$1`, [pos])
const desafio = (id) => one(
  `select status, dias_pausa_challenger pc, dias_pausa_challenged pd, pausa_devuelta_at dev
     from challenges where id=$1`, [id])
const correrCron = async () => {
  await q(`update v2_config set last_cron_daily_date = (now() at time zone 'UTC')::date - 1 where id=1`)
  return (await one('select cron_diario() r')).r
}
const reset = async () => {
  await q(`update challenges set status='expired' where status in ('pending','accepted')`)
  await q(`update reloj_freeze_log set descongelado_en = now() where descongelado_en is null`)
  await q(`update players set dias_inactivo=0, semanas_inactivo=0, umbral_aplicado=0,
                  inactividad_congelada=false, lesionado=false, lesion_nota='', lesion_fecha=null,
                  ultima_fecha_jugada = now() - interval '30 days'
            where activo`)
}
const limpiarResto = (ids) => q(
  `update players set dias_inactivo=0, semanas_inactivo=0, umbral_aplicado=0
    where activo and not (id = any($1))`, [ids])
const setReloj = (id, d) => q(
  `update players set dias_inactivo=$2::int, semanas_inactivo=floor($2::int/7.0)::int where id=$1`, [id, d])
const desafiar = async (a, b) => (await one(
  `insert into challenges (challenger_id, challenged_id, status, deadline)
   values ($1,$2,'pending',current_date+7) returning id`, [a, b])).id
const vencer = (id) => q(`update challenges set deadline = current_date - 1 where id=$1`, [id])
const cancelarUI = (id, quien) => q(   // tal como Desafios.jsx cancel(): UPDATE directo
  `update challenges set status='expired', cancel_reason='no_schedule', cancelled_at=now(), cancelled_by=$2 where id=$1`, [id, quien])
const rechazarUI = (id) => q(`update challenges set status='expired' where id=$1`, [id]) // Desafios.jsx reject()
const jugar = async (chId, ganador) => {
  await q(`update challenges set status='completed', ganador=$2, score_a=9, score_b=3 where id=$1`, [chId, ganador])
  await q(`select aplicar_resultado($1)`, [chId])
}
const devoluciones = async (id) => (await one(
  `select count(*)::int n from ranking_log where player_id=$1 and detalle like 'devolución de % días pausados%'`, [id])).n
let fallas = 0
const ok = (cond, msg) => { if (!cond) fallas++; console.log(`${cond ? 'OK  ' : 'FALLA'} — ${msg}`) }

try {
  await q('begin')

  // ── (a) la pausa se contabiliza en el desafío, por lado ───────────────
  console.log('\n=== (a) un desafío pendiente pausa a los dos y anota los días ===')
  await reset()
  let A = await enPos(6), B = await enPos(4), T = await enPos(8)   // T: testigo sin desafío
  let ch = await desafiar(A.id, B.id)
  for (let i = 0; i < 3; i++) await correrCron()
  let fa = await ficha(A.id), fb = await ficha(B.id), ft = await ficha(T.id), d = await desafio(ch)
  console.log(`A ${fa.j} d=${fa.d} · B ${fb.j} d=${fb.d} · testigo d=${ft.d} · desafío: ${JSON.stringify(d)}`)
  ok(fa.d === 0 && fb.d === 0, 'A y B no suman mientras el desafío está vigente (la pausa sigue existiendo)')
  ok(ft.d === 3, 'el testigo sin desafío sumó 3')
  ok(d.pc === 3 && d.pd === 3, 'el desafío anotó 3 días de pausa para cada lado')

  // ── (b) expira por cron → se devuelven los días ───────────────────────
  console.log('\n=== (b) el desafío expira sin jugarse: el reloj vuelve a "días desde el último partido" ===')
  await vencer(ch)
  const rb = await correrCron()
  fa = await ficha(A.id); fb = await ficha(B.id); ft = await ficha(T.id); d = await desafio(ch)
  console.log(`A d=${fa.d} · B d=${fb.d} · testigo d=${ft.d} · desafío: ${JSON.stringify(d)} · cron.expirados=${rb.expirados}`)
  ok(d.status === 'expired' && d.dev !== null, 'el desafío expiró y quedó marcado como pausa devuelta')
  ok(fa.d === 4 && fb.d === 4, 'A y B recuperan los 3 días pausados + el de hoy = 4, igual que el testigo')
  ok(ft.d === 4, 'el testigo va en 4: A y B quedaron exactamente como si el desafío no hubiera existido')
  ok(await devoluciones(A.id) === 1 && await devoluciones(B.id) === 1, 'queda una fila de devolución por jugador en ranking_log')

  // ── (c) cancelación por UI (UPDATE directo) también devuelve ──────────
  console.log('\n=== (c) cancelar/rechazar desde la app devuelve igual (trigger, no cron) ===')
  ch = await desafiar(A.id, B.id)
  for (let i = 0; i < 2; i++) await correrCron()
  await cancelarUI(ch, A.id)
  fa = await ficha(A.id); fb = await ficha(B.id)
  ok(fa.d === 6 && fb.d === 6, `cancelado por A: ambos recuperan los 2 días al instante (${fa.d}, ${fb.d})`)
  ch = await desafiar(A.id, B.id)
  await correrCron()
  await rechazarUI(ch)
  fa = await ficha(A.id); fb = await ficha(B.id)
  ok(fa.d === 7 && fb.d === 7, `rechazado (UPDATE sin motivo): ambos recuperan el día (${fa.d}, ${fb.d})`)
  ok(await devoluciones(A.id) === 3, 'tres devoluciones registradas para A')

  // ── (d) si se juega, no hay devolución: el reloj va a 0 ───────────────
  console.log('\n=== (d) el desafío se juega: reloj a 0, sin devolución ===')
  ch = await desafiar(A.id, B.id)
  for (let i = 0; i < 4; i++) await correrCron()
  await jugar(ch, 'challenged')
  fa = await ficha(A.id); fb = await ficha(B.id); d = await desafio(ch)
  console.log(`A ${JSON.stringify(fa)} · B ${JSON.stringify(fb)} · desafío ${JSON.stringify(d)}`)
  ok(fa.d === 0 && fb.d === 0 && fa.u === 0, 'los dos quedan en 0 (y umbral 0) tras jugar')
  ok(d.pc === 4 && d.dev === null, 'los 4 días quedan anotados como historia, pero no se devuelven')
  ok(await devoluciones(A.id) === 3, 'ninguna devolución nueva')

  // ── (e) EL CASO REAL: encadenar desafíos que expiran ya no protege ───
  console.log('\n=== (e) encadenar desafíos que nunca se juegan: el reloj igual llega a 28 ===')
  await reset()
  A = await enPos(10); B = await enPos(7)
  await limpiarResto([A.id])
  await setReloj(A.id, 10)
  const pos0 = (await ficha(A.id)).pos
  const traza = []
  for (let ronda = 1; ronda <= 3; ronda++) {
    ch = await desafiar(A.id, B.id)
    for (let i = 0; i < 7; i++) { await limpiarResto([A.id]); await correrCron() }   // 7 días pausado
    await vencer(ch)
    await limpiarResto([A.id])
    const r = await correrCron()                                             // expira + devuelve + cobra
    fa = await ficha(A.id)
    traza.push(`ronda ${ronda}: ${JSON.stringify(fa)} · penalizados=${r.penalizados} lesionados=${r.lesionados_nuevos}`)
  }
  traza.forEach(t => console.log('  ' + t))
  fa = await ficha(A.id)
  ok(fa.d === 34, `tras 3 rondas de 8 días el reloj está en 10+24=34 (${fa.d}), no en 3`)
  ok(fa.les === true && fa.nota === 'Inactividad (4 semanas)', 'cruzó 28: insignia de lesionado')
  ok(fa.u === 28, 'umbral_aplicado = 28: cobrados 14, 21 y 28')
  ok(fa.pos === pos0 + 4, `bajó 2+1+1 = 4 puestos (#${pos0} → #${fa.pos})`)

  // ── (e2) LA VARIANTE FINA: cancelar el día antes y volver a desafiar al tiro ──
  // Nunca hay una corrida en la que el jugador esté sin desafío. Igual se cobra.
  console.log('\n=== (e2) cancelar la víspera y re-desafiar antes de las 08:00: se cobra igual, pausado ===')
  await reset()
  A = await enPos(10); B = await enPos(7)
  await limpiarResto([A.id])
  await setReloj(A.id, 10)
  const pos2 = (await ficha(A.id)).pos
  ch = await desafiar(A.id, B.id)
  const traza2 = []
  for (let ronda = 1; ronda <= 3; ronda++) {
    for (let i = 0; i < 6; i++) { await limpiarResto([A.id]); await correrCron() }   // 6 días pausado
    await cancelarUI(ch, A.id)                                                        // devuelve 6
    ch = await desafiar(A.id, B.id)                                                   // sin dejar pasar el cron
    await limpiarResto([A.id])
    const r = await correrCron()                                                      // sigue pausado… pero cobra
    fa = await ficha(A.id)
    traza2.push(`ronda ${ronda}: ${JSON.stringify(fa)} · penalizados=${r.penalizados} lesionados=${r.lesionados_nuevos}`)
  }
  traza2.forEach(t => console.log('  ' + t))
  fa = await ficha(A.id)
  ok(fa.d === 28, `el reloj está en 10+18=28 (${fa.d}): ningún día se perdió aunque jamás estuvo sin desafío`)
  ok(fa.u === 28 && fa.les === true, 'cobrados 14, 21 y 28 + insignia, estando pausado')
  ok(fa.pos === pos2 + 4, `bajó 4 puestos (#${pos2} → #${fa.pos})`)
  ok(await devoluciones(A.id) === 3, 'tres devoluciones registradas')

  // ── (f) salto grande: se cobran todos los umbrales cruzados ──────────
  console.log('\n=== (f) un salto de 5 a 31 cobra 14, 21 y 28 de una vez ===')
  await reset()
  A = await enPos(9)
  await setReloj(A.id, 5)
  await setReloj(A.id, 30)          // sube directo: el umbral se queda en 0
  const pf = (await ficha(A.id)).pos
  const rf = await correrCron()
  fa = await ficha(A.id)
  console.log(JSON.stringify(fa), '· cron:', JSON.stringify({ penalizados: rf.penalizados, lesionados_nuevos: rf.lesionados_nuevos }))
  ok(fa.d === 31 && fa.u === 28, 'reloj 31, umbral cobrado hasta 28')
  ok(fa.pos === pf + 4 && fa.les === true, `baja 4 puestos (#${pf} → #${fa.pos}) y queda lesionado`)
  const rf2 = await correrCron()
  ok((await ficha(A.id)).pos === fa.pos && rf2.penalizados === 0, 'al día siguiente (32) no cobra nada más')

  // ── (g) vía diaria normal: idéntica a la regla de siempre ────────────
  console.log('\n=== (g) +1 por día: 14 → 2 puestos, 21 → 1, 28 → 1 + insignia, 35 → 1 ===')
  await reset()
  A = await enPos(5)
  const esperado = { 14: 2, 21: 1, 28: 1, 35: 1 }
  let posAnt = (await ficha(A.id)).pos, okDiario = true
  for (let dia = 1; dia <= 35; dia++) {
    await limpiarResto([A.id])
    await correrCron()
    fa = await ficha(A.id)
    const bajo = fa.pos - posAnt
    const esp = esperado[dia] || 0
    if (bajo !== esp) { okDiario = false; console.log(`  día ${dia}: bajó ${bajo}, esperado ${esp}`) }
    posAnt = fa.pos
  }
  ok(okDiario, 'cada umbral cobra exactamente una vez, el día que se toca')
  ok((await ficha(A.id)).les === true, 'insignia a los 28')

  // ── (h) lluvia: un día congelado no se anota como pausa ──────────────
  console.log('\n=== (h) congelamiento global durante la pausa: esos días no se devuelven ===')
  await reset()
  A = await enPos(6); B = await enPos(4)
  ch = await desafiar(A.id, B.id)
  await correrCron()                                                   // 1 día de pausa real
  await q(`select congelar_reloj_global('Lluvia test', 'test')`)
  for (let i = 0; i < 3; i++) await correrCron()                       // 3 días de lluvia
  await q(`select descongelar_reloj_global('test')`)
  await correrCron()                                                   // 1 día de pausa real
  d = await desafio(ch)
  console.log('desafío:', JSON.stringify(d))
  ok(d.pc === 2 && d.pd === 2, 'solo 2 días anotados: la lluvia no cuenta como pausa')
  await vencer(ch); await correrCron()
  fa = await ficha(A.id)
  ok(fa.d === 3, `al expirar recupera 2 (+1 de hoy) = 3 (${fa.d}), no 6`)

  // ── (i) el #1 sano desafiado desde abajo: su pausa no se anota ───────
  console.log('\n=== (i) el #1 sano (congelado) no acumula pausa; el retador sí ===')
  await reset()
  const L = await enPos(1), R = await enPos(3)
  ch = await desafiar(R.id, L.id)
  for (let i = 0; i < 3; i++) await correrCron()
  d = await desafio(ch)
  ok(d.pc === 3 && d.pd === 0, `retador 3, #1 0 (${d.pc}, ${d.pd}): el #1 no habría sumado de todos modos`)
  await vencer(ch); await correrCron()
  ok((await ficha(L.id)).d === 0 && (await ficha(R.id)).d === 4, 'al expirar el #1 sigue en 0 y el retador en 4')

  // ── (j) ajuste manual del admin: fija y alinea, no cobra retroactivo ──
  console.log('\n=== (j) admin_ajustar_reloj(27): al día siguiente cobra solo el 28 ===')
  await reset()
  A = await enPos(8)
  await q(`select admin_ajustar_reloj($1, 27, 'test')`, [A.id])
  fa = await ficha(A.id)
  ok(fa.u === 21, `umbral alineado a 21 (${fa.u})`)
  const pj = fa.pos
  await correrCron()
  fa = await ficha(A.id)
  ok(fa.d === 28 && fa.pos === pj + 1 && fa.les === true, 'baja 1 puesto (no 4) y queda lesionado')

  // ── (k) perdonar inactividad reinicia el ciclo de cobro ──────────────
  console.log('\n=== (k) perdonar → reloj 0, umbral 0; vuelve a cobrar el 14 al llegar ===')
  await q(`select admin_perdonar_inactividad($1, 'test')`, [A.id])
  fa = await ficha(A.id)
  ok(fa.d === 0 && fa.u === 0, 'reloj y umbral en 0')
  await q(`update players set lesionado=false, lesion_nota='' where id=$1`, [A.id])
  const pk = fa.pos
  for (let i = 0; i < 14; i++) { await limpiarResto([A.id]); await correrCron() }
  fa = await ficha(A.id)
  ok(fa.d === 14 && fa.pos === pk + 2, 'a los 14 vuelve a bajar 2')

  // ── (l) idempotencia diaria ───────────────────────────────────────────
  console.log('\n=== (l) idempotencia diaria ===')
  const ri = (await one('select cron_diario() r')).r
  ok(ri.skipped === 'ya_corrio_hoy', 'la segunda corrida del día no hace nada')

  console.log(fallas === 0 ? '\n>>> TODOS LOS ESCENARIOS OK' : `\n>>> ${fallas} FALLA(S)`)
} finally {
  await q('rollback')
  await c.end()
  console.log('\n(rollback: la base de test quedó como estaba)')
}
