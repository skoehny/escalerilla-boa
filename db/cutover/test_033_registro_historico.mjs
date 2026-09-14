// Test de la mig 033: registro histórico cerrado + RLS de INSERT + criterio único de
// "desafío activo" + "Jugados esta semana" por applied_at.
// Todo lo que toca la base corre dentro de una transacción que termina en ROLLBACK.
// Las llamadas "como la app" se hacen con SET LOCAL ROLE anon (lo mismo que hace
// PostgREST con la anon key). Única excepción: (t4d) prueba la RLS por PostgREST de
// verdad con un INSERT que DEBE ser rechazado (si no lo fuera, se borra al instante y
// cuenta como falla).
// Los criterios del front se importan de src/lib/desafios.js: se prueba el código real.
import { readFileSync } from 'fs'
import { Client } from 'pg'
import { createClient } from '@supabase/supabase-js'
import { esDesafioActivo, tieneDesafioActivo, esResultadoSinAplicar, jugadoEstaSemana } from '../../src/lib/desafios.js'

for (const line of readFileSync('.env', 'utf8').split('\n')) {
  const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*)\s*$/)
  if (m && !process.env[m[1]]) process.env[m[1]] = m[2].trim()
}
const url = process.env.DATABASE_URL
if (url.includes('rnaqvfmuslddeecgscox') || (process.env.VITE_SUPABASE_URL || '').includes('rnaqvfmuslddeecgscox')) {
  console.error('PRODUCCION. Abortando.'); process.exit(1)
}

const c = new Client({ connectionString: url, ssl: { rejectUnauthorized: false } })
await c.connect()
const q = async (sql, p) => (await c.query(sql, p)).rows
const one = async (sql, p) => (await q(sql, p))[0]

let fallas = 0
const ok = (cond, msg) => { if (!cond) fallas++; console.log(`${cond ? 'OK  ' : 'FALLA'} — ${msg}`) }

// Corre fn como el rol anon (PostgREST). Si falla, deshace solo ese tramo y devuelve el error.
let sp = 0
const comoApp = async (fn) => {
  const name = `sp${++sp}`
  await q(`savepoint ${name}`)
  try {
    await q('set local role anon')
    const r = await fn()
    await q('reset role')
    await q(`release savepoint ${name}`)
    return { ok: true, r }
  } catch (err) {
    await q(`rollback to savepoint ${name}`)
    return { ok: false, err }
  }
}
// Igual que comoApp pero siempre deshace (para probar algo sin dejarlo en la transacción).
const probarYDeshacer = async (fn) => {
  const name = `sp${++sp}`
  await q(`savepoint ${name}`)
  try { await q('set local role anon'); return { ok: true, r: await fn() } }
  catch (err) { return { ok: false, err } }
  finally { await q(`rollback to savepoint ${name}`) }
}

// Filas como las entrega PostgREST (timestamps ISO), para pasarlas a los helpers del front.
const challengesApp = () => q(
  `select id, challenger_id, challenged_id, status, ranking_applied, resultado_validado,
          to_json(applied_at)#>>'{}' as applied_at, slot_day
     from challenges`)
const fechaInicio = async () => (await one(`select fecha_inicio::text f from weekly_config where id = 1`)).f
const fotoJugadores = () => q(
  `select id, posicion, dias_inactivo, semanas_inactivo, dias_ajuste_saneo, inactividad_congelada,
          lesionado, to_json(ultima_fecha_jugada)#>>'{}' ufj
     from players where activo order by id`)
const ultimoAplicado = async () => (await one(
  `select id from challenges where ranking_applied and applied_at is not null order by applied_at desc limit 1`))?.id
const enPos = (pos) => one(
  `select id, posicion pos, nombre||' '||apellido j from players where activo and posicion = $1`, [pos])
const statsReales = (id) => one(
  `select (select count(*)::int from challenges c where c.status='completed'
             and ((c.challenger_id=$1 and c.ganador='challenger') or (c.challenged_id=$1 and c.ganador='challenged'))) v,
          (select count(*)::int from challenges c where c.status='completed'
             and ((c.challenger_id=$1 and c.ganador='challenged') or (c.challenged_id=$1 and c.ganador='challenger'))) d,
          (select victorias from players where id=$1) pv, (select derrotas from players where id=$1) pd`, [id])
const registrar = (a, b, ganador, sets, fecha, admin) => q(
  `select admin_registrar_historico($1, $2, $3, $4::jsonb, $5::date, $6, 'c1', null) r`,
  [a, b, ganador, JSON.stringify(sets), fecha, admin])

try {
  await q('begin')

  // Estado conocido: sin desafíos vigentes y los jugadores del test sanos.
  await q(`update challenges set status='expired' where status in ('pending','accepted')`)
  await q(`update players set lesionado=false, lesion_nota='', lesion_fecha=null where activo and posicion between 1 and 12`)
  const admin = await one(`select id, nombre||' '||apellido j from players where es_admin order by posicion nulls last limit 1`)
  const p5 = await enPos(5), p6 = await enPos(6), p7 = await enPos(7), p8 = await enPos(8), p9 = await enPos(9)
  const hoy = (await one(`select (now() at time zone 'America/Santiago')::date::text d`)).d
  const maxAplicado = (await one(`select (max(applied_at) at time zone 'America/Santiago')::date::text d
                                    from challenges where ranking_applied`)).d
  // Fecha antigua: 19 días atrás, y siempre antes del último resultado aplicado de la liga.
  const fechaVieja = (await one(`select least(current_date - 19, coalesce($1::date, current_date) - 1)::text d`, [maxAplicado])).d
  console.log(`admin: ${admin.j} · #6 ${p6.j} · #5 ${p5.j} · hoy ${hoy} · último aplicado ${maxAplicado} · fecha histórico ${fechaVieja}`)

  // ════════════════════════════════════════════════════════════════════
  // (t1) histórico con fecha antigua
  // ════════════════════════════════════════════════════════════════════
  console.log('\n=== (t1) la RPC registra un histórico con fecha antigua ===')
  const antesJug = await fotoJugadores()
  const antesUltimo = await ultimoAplicado()
  const t1 = await comoApp(() => registrar(p6.id, p5.id, 'challenger', [{ a: 9, b: 5 }], fechaVieja, admin.id))
  ok(t1.ok, `la RPC corre como anon (PostgREST)${t1.ok ? '' : ': ' + t1.err.message}`)
  const h1id = t1.r?.[0]?.r?.challenge_id
  const h1 = await one(
    `select status, ranking_applied, resultado_validado, ganador, score_a, score_b, sets, slot_day, slot_court,
            anotado_por, validado_por, resultado_ingresado_at, disputado, is_wo, pago_confirmado,
            (applied_at = ($1::date)::timestamp at time zone 'America/Santiago') applied_ok,
            (created_at = applied_at) created_ok
       from challenges where id = $2`, [fechaVieja, h1id])
  console.log(JSON.stringify(h1))
  ok(h1?.status === 'completed' && h1.ranking_applied === true && h1.resultado_validado === true,
     'nace cerrada: completed + ranking_applied + resultado_validado')
  ok(h1?.applied_ok && h1.created_ok, 'applied_at (y created_at) = fecha del partido 00:00 America/Santiago, no now()')
  ok(h1?.anotado_por === admin.id && h1.validado_por === admin.id, 'anotado_por y validado_por = admin')
  ok(h1?.slot_day === fechaVieja && h1.ganador === 'challenger' && h1.score_a === 9 && h1.score_b === 5
     && JSON.stringify(h1.sets) === JSON.stringify([{ a: 9, b: 5 }]), 'slot_day = fecha, marcador y sets correctos')
  ok(h1?.resultado_ingresado_at === null && h1.disputado === false && h1.is_wo === false,
     'no deja nada para aplicar_pendientes (sin resultado_ingresado_at, no disputado)')

  const despuesJug = await fotoJugadores()
  ok(JSON.stringify(antesJug) === JSON.stringify(despuesJug),
     'ranking y relojes intactos en TODOS los activos (posicion, dias/semanas_inactivo, ajuste saneo, congelado, lesión, ultima_fecha_jugada)')
  const s6 = await statsReales(p6.id), s5 = await statsReales(p5.id)
  ok(s6.pv === s6.v && s6.pd === s6.d && s5.pv === s5.v && s5.pd === s5.d,
     `V/D sincronizados con challenges vía recalcular_stats (#6 ${s6.pv}V ${s6.pd}D · #5 ${s5.pv}V ${s5.pd}D)`)
  ok(await ultimoAplicado() === antesUltimo, 'el "último aplicado" de la liga no cambió')

  const log1 = await q(`select player_id, causa, desde, hasta, detalle from ranking_log where challenge_id = $1 order by desde`, [h1id])
  log1.forEach(l => console.log('  log:', l.causa, l.desde, '→', l.hasta, '·', l.detalle))
  ok(log1.length === 2 && log1.every(l => l.causa === 'admin' && l.desde === l.hasta)
     && log1.some(l => l.player_id === p6.id && l.desde === 6) && log1.some(l => l.player_id === p5.id && l.desde === 5),
     'ranking_log: una fila causa=admin por jugador, desde = hasta = su posición, con challenge_id')

  let chs = await challengesApp()
  const fi = await fechaInicio()
  ok(!tieneDesafioActivo(chs, p6.id) && !tieneDesafioActivo(chs, p5.id), 'front: ninguno de los dos queda con "desafío activo"')
  ok(!jugadoEstaSemana(chs.find(x => x.id === h1id), fi), `front: no aparece en "Jugados esta semana" (inicio ${fi})`)
  ok(!chs.some(esResultadoSinAplicar), 'front: no dispara la alerta de "Resultado sin aplicar"')

  const cd1 = await probarYDeshacer(() => q(`select crear_desafio($1, $2, false) r`, [p6.id, p5.id]))
  ok(cd1.ok, `crear_desafio #6 → #5 funciona inmediatamente después${cd1.ok ? '' : ': ' + cd1.err.message}`)
  const cd2 = await probarYDeshacer(() => q(`select crear_desafio($1, $2, false) r`, [p7.id, p6.id]))
  ok(cd2.ok, `#6 puede ser desafiado desde abajo (#7 → #6)${cd2.ok ? '' : ': ' + cd2.err.message}`)
  const p4 = await enPos(4)
  const cd3 = await probarYDeshacer(() => q(`select crear_desafio($1, $2, false) r`, [p5.id, p4.id]))
  ok(cd3.ok, `#5 puede desafiar hacia arriba (#5 → #4)${cd3.ok ? '' : ': ' + cd3.err.message}`)

  // ════════════════════════════════════════════════════════════════════
  // (t2) 9–0
  // ════════════════════════════════════════════════════════════════════
  console.log('\n=== (t2) marcador 9–0 ===')
  const t2 = await comoApp(() => registrar(p8.id, p7.id, 'challenger', [{ a: 9, b: 0 }], fechaVieja, admin.id))
  ok(t2.ok, `9–0 se registra${t2.ok ? '' : ': ' + t2.err.message}`)
  const h2 = t2.ok ? await one(`select score_a, score_b, ganador from challenges where id = $1`, [t2.r[0].r.challenge_id]) : null
  ok(h2?.score_a === 9 && h2?.score_b === 0 && h2?.ganador === 'challenger', `quedó 9–0 para el challenger (${JSON.stringify(h2)})`)
  const t2b = await probarYDeshacer(() => registrar(p9.id, p8.id, 'challenged', [{ a: 0, b: 9 }], fechaVieja, admin.id))
  ok(t2b.ok, `0–9 (gana el challenged) también${t2b.ok ? '' : ': ' + t2b.err.message}`)

  // ════════════════════════════════════════════════════════════════════
  // (t3) empate y demás rechazos
  // ════════════════════════════════════════════════════════════════════
  console.log('\n=== (t3) empate y rechazos con mensaje claro ===')
  const rechazo = async (label, fn, patron) => {
    const r = await probarYDeshacer(fn)
    console.log(`  ${label}: ${r.ok ? '(no falló)' : r.err.message}`)
    ok(!r.ok && patron.test(r.err.message), `${label} → rechazado`)
  }
  await rechazo('empate 8-8', () => registrar(p9.id, p8.id, 'challenger', [{ a: 8, b: 8 }], fechaVieja, admin.id), /empatado \(8-8\)/)
  await rechazo('empate 9-9', () => registrar(p9.id, p8.id, 'challenged', [{ a: 9, b: 9 }], fechaVieja, admin.id), /empatado \(9-9\)/)
  await rechazo('ganador que no coincide', () => registrar(p9.id, p8.id, 'challenged', [{ a: 9, b: 3 }], fechaVieja, admin.id), /no coincide con el marcador/)
  await rechazo('marcador inválido 7-3', () => registrar(p9.id, p8.id, 'challenger', [{ a: 7, b: 3 }], fechaVieja, admin.id), /Set a 9/)
  await rechazo('no admin', () => registrar(p9.id, p8.id, 'challenger', [{ a: 9, b: 3 }], fechaVieja, p9.id), /Solo un administrador/)
  await rechazo('fecha futura', () => registrar(p9.id, p8.id, 'challenger', [{ a: 9, b: 3 }], '2099-01-01', admin.id), /no puede ser futura/)
  await rechazo('fecha no anterior al último aplicado', () => registrar(p9.id, p8.id, 'challenger', [{ a: 9, b: 3 }], hoy, admin.id), /último resultado aplicado/)
  await rechazo('duplicado (mismo par y fecha que t1)', () => registrar(p5.id, p6.id, 'challenger', [{ a: 9, b: 2 }], fechaVieja, admin.id), /Ya hay un partido/)
  await rechazo('mismo jugador', () => registrar(p9.id, p9.id, 'challenger', [{ a: 9, b: 3 }], fechaVieja, admin.id), /contra sí mismo/)

  // ════════════════════════════════════════════════════════════════════
  // (t4) RLS de INSERT
  // ════════════════════════════════════════════════════════════════════
  console.log('\n=== (t4) INSERT directo como la app ===')
  const ins = (status) => q(
    `insert into challenges (challenger_id, challenged_id, status, ganador, score_a, score_b, ranking_applied)
     values ($1, $2, $3, case when $3 = 'completed' then 'challenger' end,
             case when $3 = 'completed' then 9 end, case when $3 = 'completed' then 5 end, false)`,
    [p9.id, p8.id, status])
  for (const st of ['completed', 'expired']) {
    const r = await probarYDeshacer(() => ins(st))
    console.log(`  status='${st}': ${r.ok ? '(aceptado)' : r.err.code + ' ' + r.err.message}`)
    ok(!r.ok && r.err.code === '42501', `INSERT con status='${st}' rechazado por la RLS (42501)`)
  }
  for (const st of ['pending', 'accepted']) {
    const r = await probarYDeshacer(() => ins(st))
    ok(r.ok, `INSERT con status='${st}' sigue permitido (createChallenge / createChallengeAdmin)${r.ok ? '' : ': ' + r.err.message}`)
  }
  const rDef = await probarYDeshacer(() => q(`insert into challenges (challenger_id, challenged_id) values ($1, $2)`, [p9.id, p8.id]))
  ok(rDef.ok, 'INSERT sin status (default pending) sigue permitido')

  // (t4d) por PostgREST real, con la anon key
  const sb = createClient(process.env.VITE_SUPABASE_URL, process.env.VITE_SUPABASE_ANON_KEY)
  const { data: filtrada, error: restErr } = await sb.from('challenges').insert({
    challenger_id: p9.id, challenged_id: p8.id, status: 'completed', ganador: 'challenger', score_a: 9, score_b: 5,
  }).select('id')
  console.log(`  PostgREST: ${restErr ? restErr.code + ' ' + restErr.message : 'ACEPTADO ' + JSON.stringify(filtrada)}`)
  if (!restErr && filtrada?.length) {
    const lim = new Client({ connectionString: url, ssl: { rejectUnauthorized: false } })
    await lim.connect(); await lim.query(`delete from challenges where id = any($1)`, [filtrada.map(x => x.id)]); await lim.end()
    console.log('  (fila filtrada borrada)')
  }
  ok(restErr?.code === '42501', 'PostgREST real (anon key): INSERT completed rechazado por la RLS')

  // ════════════════════════════════════════════════════════════════════
  // (t5) partido normal de punta a punta
  // ════════════════════════════════════════════════════════════════════
  console.log('\n=== (t5) crear desafío → resultado → aplicar (flujo "Jugamos") ===')
  const rt = await enPos(10), rd = await enPos(9)
  const t5a = await comoApp(() => q(`select crear_desafio($1, $2, false) r`, [rt.id, rd.id]))
  ok(t5a.ok, `crear_desafio #10 → #9${t5a.ok ? '' : ': ' + t5a.err.message}`)
  const ch5 = await one(`select id from challenges where challenger_id = $1 and challenged_id = $2 and status = 'pending'`, [rt.id, rd.id])
  chs = await challengesApp()
  ok(tieneDesafioActivo(chs, rt.id) && tieneDesafioActivo(chs, rd.id) && esDesafioActivo(chs.find(x => x.id === ch5?.id)),
     'con el desafío pending ambos tienen "desafío activo"')

  // Paso 1 de Desafios.jsx markAsPlayed: UPDATE por PostgREST (permitido: la RLS nueva es solo de INSERT)
  const t5b = await comoApp(() => q(
    `update challenges set status='completed', slot_court='c1', slot_day=$2, slot_hour='18:00',
            score_a=9, score_b=6, ganador='challenger', sets='[{"a":9,"b":6}]'::jsonb,
            anotado_por=$3, ranking_applied=false, resultado_validado=false
      where id = $1`, [ch5.id, hoy, rt.id]))
  ok(t5b.ok, `UPDATE a completed como anon${t5b.ok ? '' : ': ' + t5b.err.message}`)
  chs = await challengesApp()
  ok(!tieneDesafioActivo(chs, rt.id) && esResultadoSinAplicar(chs.find(x => x.id === ch5.id)),
     'en el instante previo a aplicar: ya no es "activo" y la alerta de Admin lo vería como sin aplicar')

  // Paso 2: aplicar_resultado
  const t5c = await comoApp(() => q(`select aplicar_resultado($1) r`, [ch5.id]))
  ok(t5c.ok && t5c.r[0].r.movio_ranking === true, `aplicar_resultado mueve el ranking${t5c.ok ? '' : ': ' + t5c.err.message}`)
  const post5 = { rt: await one(`select posicion, dias_inactivo from players where id=$1`, [rt.id]),
                  rd: await one(`select posicion, dias_inactivo from players where id=$1`, [rd.id]) }
  ok(post5.rt.posicion === 9 && post5.rd.posicion === 10 && post5.rt.dias_inactivo === 0 && post5.rd.dias_inactivo === 0,
     `el challenger sube a #9, el desafiado baja a #10, relojes en 0 (${JSON.stringify(post5)})`)
  chs = await challengesApp()
  const c5 = chs.find(x => x.id === ch5.id)
  ok(jugadoEstaSemana(c5, fi), `SÍ aparece en "Jugados esta semana" (applied_at ${c5.applied_at} ≥ ${fi})`)
  ok(!jugadoEstaSemana(chs.find(x => x.id === h1id), fi), 'el histórico de t1 sigue sin aparecer')
  ok(!chs.some(esResultadoSinAplicar), 'sin alertas de "Resultado sin aplicar"')
  ok(!tieneDesafioActivo(chs, rt.id) && !tieneDesafioActivo(chs, rd.id), 'ninguno queda con "desafío activo"')
  ok(await ultimoAplicado() === ch5.id, 'el partido real es el "último aplicado" (los históricos no le quitan el lugar)')

  // El último partido real sigue corregible (lo que el applied_at retroactivo protege)
  const t5d = await comoApp(() => q(`select corregir_resultado($1, $2, 9, 7, null, null, '[{"a":9,"b":7}]'::jsonb) r`, [ch5.id, rd.id]))
  ok(t5d.ok, `corregir_resultado sobre el último partido real funciona${t5d.ok ? '' : ': ' + t5d.err.message}`)

  console.log(fallas === 0 ? '\n>>> TODOS LOS ESCENARIOS OK' : `\n>>> ${fallas} FALLA(S)`)
} finally {
  await q('rollback')
  await c.end()
  console.log('\n(rollback: la base de test quedó como estaba)')
}
process.exitCode = fallas === 0 ? 0 : 1
