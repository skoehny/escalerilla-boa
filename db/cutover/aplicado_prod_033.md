# Aplicado a PRODUCCIÓN — Registro histórico cerrado + criterio único de desafío activo (mig 033)

**Fecha:** 14/09/2026
**Base:** producción `rnaqvfmuslddeecgscox`
**Aplicado por:** Sebastián, a mano vía el SQL editor del dashboard de Supabase
(regla del proyecto: `apply.mjs` bloquea prod; el SQL de prod nunca se aplica por conexión directa).

---

## 1. El incidente que la motivó

Se registró desde **Admin → Acciones → "Agregar historial"** un partido ya jugado entre
**Juan Pablo Larraín y Pedro Ossa** (9–5, miércoles 26 de agosto). Tres síntomas en prod:

1. El partido aparecía en **"Jugados esta semana"** (pestaña Desafíos) aunque era del 26-ago.
2. Ambos jugadores quedaron con el **check verde de desafío activo** en el Ranking (Ossa #19,
   Larraín #24), sin forma de desactivarlo.
3. Ese "desafío activo" **no aparecía** en "Todos los desafíos activos" de Desafíos.

### Causa raíz

"Agregar historial" hacía un **INSERT directo por PostgREST**:

```js
supabase.from('challenges').insert({ status: 'completed', score_a, score_b, ganador,
  slot_court, slot_day, created_at: <fecha 12:00 local>, pago_confirmado: true })  // error ignorado
```

La fila nació con `status='completed'` y `ranking_applied=false` (default de la columna), y con
`anotado_por`, `sets`, `resultado_ingresado_at` y `applied_at` en NULL. `resultado_ingresado_at`
quedó NULL porque `trg_stamp_resultado` es `BEFORE UPDATE` y no corre en un INSERT. Nunca pasó por
`aplicar_resultado`.

Ese es el estado que la v2 entiende como **"resultado anotado, en tránsito a aplicarse"**, y
nada podía cerrarlo:

| vía de cierre | por qué no |
|---|---|
| cron `aplicar_pendientes` (*/5) | exige `resultado_validado` o ventana vencida; con `resultado_ingresado_at` NULL la ventana nunca empieza |
| Validar en Resultados | el botón exige `ranking_applied === true` |
| `corregir_resultado` / Corregir en Admin | "El resultado aún no está aplicado" |
| Cancelar / Caducar en Admin → Desafíos | esa pestaña solo lista `pending`/`accepted` |

**La discrepancia entre pantallas:** Ranking, JugadorPerfil y el "Nuevo desafío" de Admin contaban
como activo `pending || accepted || (completed && !ranking_applied)`. Desafíos, `crear_desafio` y
el `_paused` del cron solo `pending || accepted`. "Jugados esta semana" filtraba
`completed && ranking_applied === false`, sin ninguna fecha. Con la aplicación instantánea de la v2
esa sección **solo podía mostrar resultados colgados**, nunca los partidos reales.

**El efecto grave:** la fila **bloqueaba sin pausar el reloj**. La UI les quitaba Desafiar / Wild
Card a los dos y nadie los podía desafiar, pero como `_paused` solo mira `pending/accepted` su
reloj de inactividad seguía corriendo. Estaban expuestos a una penalización por un bloqueo que no
causaron. Además el ranking no se movió, no hubo `ranking_log`, y `recalcular_stats` (que cuenta
todo `completed`) iba a sumarles el partido en silencio la próxima vez que jugaran.

Diagnóstico confirmado en prod: huella exacta del INSERT de "Agregar historial", **único resultado
colgado de la liga**, ventana real de prod = 120 min.

---

## 2. Destrabe manual (ya corrido en prod, antes de la 033)

UPDATE de la fila **`96c22ca9-…`** con motivo y log:

- `ranking_applied = true`, `resultado_validado = true`;
- `applied_at = '2026-08-26'` — **retroactivo** a la fecha del partido y no `now()`, para que no
  se volviera el "último aplicado" de la liga ni bloqueara la corrección del último partido real;
- `ranking_log` con `causa = 'admin'` para ambos jugadores.

Sin movimiento de ranking ni cambios en relojes. No queda remediación de datos pendiente.

---

## 3. Fix estructural (mig 033 + front)

### 3.1 RPC `admin_registrar_historico`

`SECURITY DEFINER`, `pg_advisory_xact_lock(hashtext('aplicar_resultado'))`, marcador validado con
`validar_marcador` según el formato vigente.

```
admin_registrar_historico(p_challenger uuid, p_challenged uuid, p_ganador text, p_sets jsonb,
                          p_fecha date, p_admin uuid, p_court text DEFAULT NULL, p_hora text DEFAULT NULL)
```

Inserta el partido **ya cerrado** en una sola sentencia: `status='completed'`,
`ranking_applied=true`, `resultado_validado=true`, `applied_at = created_at = fecha del partido
00:00 America/Santiago`, `anotado_por = validado_por = admin`, `slot_day = fecha`. Escribe
`ranking_log` (`causa='admin'`, desde = hasta, `challenge_id`) para ambos jugadores.

**Un histórico es un registro, no un resultado competitivo:** no mueve el ranking, no toca relojes
(`dias_inactivo`, `semanas_inactivo`, `dias_ajuste_saneo`, `inactividad_congelada`), ni
`ultima_fecha_jugada`, ni la lesión. Si el admin quiere además efectos deportivos, usa las RPC
existentes caso a caso y con motivo: `admin_ajustar_posicion`, `admin_ajustar_reloj`,
`admin_perdonar_inactividad`.

### 3.2 RLS de INSERT

```sql
CREATE POLICY challenges_insert_solo_activos ON public.challenges
  AS RESTRICTIVE FOR INSERT WITH CHECK (status IN ('pending', 'accepted'));
```

Por PostgREST ninguna fila puede nacer `completed` (ni `expired`). Las RPC `SECURITY DEFINER`
(dueño `postgres`, BYPASSRLS) no quedan afectadas. Los flujos que insertan desde el cliente siguen
funcionando: `createChallengeAdmin` (`accepted`) y `createChallenge` (`pending`, sin uso actual).

### 3.3 Front

- **`src/lib/desafios.js`** (nuevo): `esDesafioActivo`, `tieneDesafioActivo`,
  `esResultadoSinAplicar`, `jugadoEstaSemana`. Los usan las páginas y el test.
- **Criterio único de "desafío activo" = `pending | accepted`**, alineado con `crear_desafio` y
  `_paused`: en `Ranking.jsx` (`hasActive`, `targetHasActive`), `JugadorPerfil.jsx`, `Desafios.jsx`
  y `Admin.jsx` (`chBusy`/`cdBusy`). Un resultado colgado deja de bloquear en silencio.
- **"Jugados esta semana"** (Desafíos y Resumen WA de Admin): `applied_at >= weekly_config.fecha_inicio`,
  mostrando `slot_day` como etiqueta. Mismo criterio que la foto del jueves. Ahora muestra los partidos
  reales de la semana y un histórico con `applied_at` retroactivo no aparece.
- **Alerta en el panel Admin**: "Resultado sin aplicar: X vs Y, fecha" cuando exista algún
  `completed && !ranking_applied`. Solo visibilidad, sin acción: es la red de seguridad.
- **Modal "Agregar historial"** conectado a la RPC, con `SetsInput` del formato vigente. Tres bugs
  corregidos:
  1. `!h.score_b` rechazaba cualquier marcador con 0: **un 9–0 no se podía registrar**.
  2. El empate se le asignaba al desafiado (`score_a > score_b ? challenger : challenged`): ahora
     **se rechaza con mensaje**.
  3. El error del INSERT se ignoraba y mostraba "agregado" igual: ahora el error se muestra en el
     modal.

---

## 4. Decisiones extra (más allá de lo pedido)

1. **`recalcular_stats` al registrar.** Victorias/derrotas se recalculan siempre desde `challenges`
   y cuentan todo `completed`, así que el histórico se sumaría solo la próxima vez que cualquiera de
   los dos jugara. Recalcular al registrar evita la diferencia silenciosa entre el V/D del Ranking y
   el historial del perfil. No toca nada más de `players`.
2. **La fecha debe ser anterior al último resultado aplicado de la liga.** `applied_at` = fecha del
   partido no basta: un histórico reciente podría quedar igual como el último aplicado
   (`ORDER BY applied_at DESC` en `corregir_resultado` y `Resultados.jsx`). Con el rechazo, la garantía
   no depende de la fecha que elija el admin. Contra: un histórico más nuevo que todo lo jugado en la
   liga no se puede registrar (caso raro; el mensaje lo explica).
3. **Duplicados:** se rechaza un segundo `completed` entre el mismo par (en cualquier orden) con el
   mismo `slot_day`. Cubre el doble click y la carga repetida.
4. **Política RESTRICTIVE, no reemplazo de la permisiva.** Las permisivas se combinan con OR: sumar
   otra no restringe nada mientras exista `challenges_insert_all WITH CHECK (true)`. Una RESTRICTIVE
   se combina con AND, así que acota el INSERT sin depender del nombre de las existentes y sin borrar
   ninguna. En prod la permisiva también se llama `challenges_insert_all`, igual que en test.

---

## 5. Huecos declarados

1. **UPDATE legítimo a `completed`.** La RLS nueva es solo de INSERT. El flujo normal ("Jugamos",
   Resultados, Admin → Ingresar resultado) sí pasa `pending/accepted → completed` por UPDATE y después
   llama a `aplicar_resultado`. Si ese llamado fallara, la fila quedaría sin aplicar, pero **con red de
   rescate**: el UPDATE dispara `trg_stamp_resultado`, que estampa `resultado_ingresado_at`, y
   `aplicar_pendientes` la aplica al vencer la ventana. Mientras tanto la alerta de Admin la muestra.
   No vuelve a darse la fila colgada para siempre, que solo era posible por INSERT.
2. **`challenges_delete USING (true)`.** Cualquier cliente con la anon key puede borrar challenges
   por PostgREST. Fuera del alcance de la 033; **anotado al backlog**.

---

## 6. Verificación en TEST antes de aplicar

**`db/cutover/test_033_registro_historico.mjs` — 33 asserts**, todo en una transacción con
`ROLLBACK`. Las llamadas "como la app" usan `SET LOCAL ROLE anon`, y los criterios del front se
importan de `src/lib/desafios.js`.

| | escenario | resultado |
|---|---|---|
| (t1) | histórico con fecha antigua | nace cerrado; `applied_at` = fecha 00:00 Chile; ranking, relojes, lesión y `ultima_fecha_jugada` intactos en todos los activos; V/D sincronizados; "último aplicado" sin cambio; 2 filas de log desde = hasta; ninguno queda "activo"; no aparece en "Jugados esta semana"; sin alerta; `crear_desafio` funciona al instante (#6→#5, #7→#6, #5→#4) |
| (t2) | 9–0 y 0–9 | se registran con el marcador y ganador correctos |
| (t3) | rechazos | empate 8-8 y 9-9, ganador que no coincide, marcador inválido, no admin, fecha futura, fecha no anterior al último aplicado, duplicado, mismo jugador — todos con mensaje claro |
| (t4) | RLS de INSERT | como `anon`: `completed` y `expired` → `42501`; `pending`, `accepted` y sin status → permitidos. **Por PostgREST real con la anon key:** `completed` → `42501` |
| (t5) | flujo normal de punta a punta | `crear_desafio` → UPDATE a completed como anon → `aplicar_resultado` mueve el ranking; **sí** aparece en "Jugados esta semana"; es el último aplicado; `corregir_resultado` sobre él funciona |

**Regresión `test_032_reloj_sin_rivales.mjs` — 48 asserts, todos OK** (la 033 no toca
`cron_diario`; se corrió igual como red).

Después de ambas suites, TEST sin filas nuevas en `challenges` ni en `ranking_log` y sin resultados
colgados. `npm run build` OK.

---

## 7. Hashes

Fórmula normalizada del proyecto (los applies por dashboard convierten LF a CRLF):

```sql
SELECT md5(replace(pg_get_functiondef('public.admin_registrar_historico(uuid,uuid,text,jsonb,date,uuid,text,text)'::regprocedure), chr(13), ''));
SELECT md5(replace(pg_get_functiondef('public.cron_diario()'::regprocedure), chr(13), ''));
SELECT policyname, permissive, cmd, with_check FROM pg_policies
 WHERE schemaname = 'public' AND tablename = 'challenges' ORDER BY policyname;
```

| | hash normalizado / estado |
|---|---|
| `admin_registrar_historico(...)` antes | no existía |
| `admin_registrar_historico(...)` después | `14cf6ded93ff8d11328171ddd995d67f` ✅ verificado en prod |
| `cron_diario()` (sin cambio) | `86050a3ccb96b7a65b33e61d9800f03f` ✅ verificado en prod |
| política `challenges_insert_solo_activos` | ✅ presente en prod: `RESTRICTIVE` · `INSERT` · `status IN ('pending','accepted')` |

En TEST, además, `aplicar_resultado`, `aplicar_pendientes`, `crear_desafio`, `corregir_resultado`,
`validar_resultado`, `marcar_wo`, `recalcular_stats`, `validar_marcador` y
`stamp_resultado_ingresado` dieron el mismo hash antes y después de aplicar.

---

## Deploy de front

Merge de `feature/registro-historico` → `main` y push a `origin/main`. Vercel deploya automáticamente
desde `main`. Orden respetado: **la 033 en prod primero, después el front** (el modal nuevo llama a
una RPC que tiene que existir).

Archivos: `src/lib/desafios.js` (nuevo), `src/pages/Admin.jsx`, `src/pages/Desafios.jsx`,
`src/pages/JugadorPerfil.jsx`, `src/pages/Ranking.jsx`.

## Notas

- Sin crons nuevos ni cambios de datos: la 033 crea una función y una política.
- La numeración **029** sigue reservada para los RPCs de saneo.
- Backlog: endurecer `challenges_delete USING (true)`.
