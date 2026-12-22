-- =====================================================================
-- SANEO 034 — devolver las pausas que se perdieron ANTES de la mig 034
-- =====================================================================
-- REQUISITO: la mig 034 ya aplicada (columnas dias_pausa_*, umbral_aplicado).
-- Correr en el SQL editor del dashboard (prod) o con apply.mjs (prueba).
--
-- QUÉ HACE
--   Para cada jugador con reloj, calcula el reloj que tendría si TODAS las pausas
--   por desafíos que no se jugaron se hubieran devuelto (la regla de la 034):
--
--     reloj_nuevo = días de corrida desde el último partido
--                   − días de lluvia (freeze global)        ← no son pausa
--                   − dias_ajuste_saneo (residuo de julio)  ← no son pausa
--                   − pausa del desafío VIGENTE (si tiene)  ← esa se devuelve
--                                                            cuando ese desafío
--                                                            termine, no ahora
--   Nunca BAJA un reloj: reloj_nuevo = GREATEST(reloj_actual, cálculo).
--   Además SIEMBRA los contadores dias_pausa_* de los desafíos vigentes con los
--   días de pausa que llevan, para que la 034 pueda devolverlos si expiran.
--
-- A QUIÉN NO TOCA (su reloj es menor que el calendario por una razón legítima)
--   • el #1 sano (congelado por no tener rivales, mig 031)
--   • congelados individualmente por el admin (inactividad_congelada)
--   • quienes tuvieron un ajuste o perdón de reloj del admin después de su
--     último partido (ranking_log causa 'admin' con la marca de admin_ajustar_reloj,
--     admin_descongelar_inactividad, o 'perdón' en el motivo libre de
--     admin_perdonar_inactividad): su reloj no sale del calendario y recalcularlo
--     pisaría esa decisión. Se listan en la vista previa con tocar = false.
--   • debutantes y sin ultima_fecha_jugada (no tienen reloj).
--   Aproximación asumida: no se reconstruyen congelamientos "sin rivales" (mig
--   032) pasados. Hoy ningún jugador está en ese estado y no hay registro
--   histórico de ellos; si alguno lo estuvo, su reloj_nuevo saldría alto. Revisar
--   la vista previa antes de aplicar.
--
-- EFECTO EN LA CORRIDA SIGUIENTE DEL CRON
--   umbral_aplicado quedó alineado al reloj ACTUAL al aplicar la 034. Al subir el
--   reloj acá, el cron cobra en su próxima corrida todos los umbrales cruzados
--   (14: 2 puestos; 21, 28, 35…: 1 cada uno) e insignia si cruzó 28 — frenado por
--   el barrier como siempre. La columna "cobro_proximo_cron" lo anticipa.
--
-- USO
--   1) Ejecutar el PASO 1 (vista previa). Revisar.
--   2) Ejecutar el PASO 2 (aplicación) en la MISMA sesión (usa la tabla temporal).
-- =====================================================================

-- ── PASO 1: vista previa ──────────────────────────────────────────────
DROP TABLE IF EXISTS saneo_034;
CREATE TEMP TABLE saneo_034 AS
WITH cfg AS (
  SELECT last_cron_daily_date AS ult_cron FROM v2_config WHERE id = 1
),
base AS (
  SELECT p.id, p.nombre || ' ' || p.apellido AS jugador, p.posicion, p.lesionado,
         p.dias_inactivo, p.umbral_aplicado, p.dias_ajuste_saneo,
         p.ultima_fecha_jugada::date AS ult,
         -- razones para no tocar
         (p.posicion = 1 AND NOT COALESCE(p.lesionado, false))            AS es_lider_sano,
         COALESCE(p.inactividad_congelada, false)                          AS congelado_admin,
         EXISTS (SELECT 1 FROM ranking_log l
                  WHERE l.player_id = p.id AND l.causa = 'admin'
                    AND l.created_at > p.ultima_fecha_jugada
                    AND (l.detalle LIKE '% — reloj ajustado a %'      -- admin_ajustar_reloj
                         OR l.detalle LIKE '% — reloj descongelado'   -- admin_descongelar_inactividad
                         OR l.detalle ILIKE '%perdon%')) AS ajuste_admin   -- admin_perdonar (motivo libre)
    FROM players p
   WHERE p.activo AND p.posicion IS NOT NULL
     AND p.ultima_fecha_jugada IS NOT NULL
     AND NOT (COALESCE(p.victorias, 0) = 0 AND COALESCE(p.derrotas, 0) = 0)
),
dias AS (
  -- una fila por (jugador, corrida del cron) desde el día siguiente al último
  -- partido hasta la última corrida registrada; ts = 08:00 UTC de ese día
  SELECT b.id, d::date AS dia,
         ((d::date)::timestamp + interval '8 hours') AT TIME ZONE 'UTC' AS ts
    FROM base b, cfg, generate_series(b.ult + 1, cfg.ult_cron, interval '1 day') AS d
),
clasif AS (
  SELECT x.id, x.dia,
         EXISTS (SELECT 1 FROM reloj_freeze_log f
                  WHERE f.congelado_desde <= x.ts
                    AND (f.descongelado_en IS NULL OR f.descongelado_en > x.ts)) AS lluvia,
         EXISTS (SELECT 1 FROM challenges c
                  WHERE (c.challenger_id = x.id OR c.challenged_id = x.id)
                    AND c.status IN ('pending', 'accepted')
                    AND c.created_at < x.ts) AS pausa_vigente
    FROM dias x
),
agg AS (
  SELECT id,
         count(*) FILTER (WHERE NOT lluvia)                    AS dias_netos,
         count(*) FILTER (WHERE NOT lluvia AND pausa_vigente)  AS pausa_vigente
    FROM clasif GROUP BY id
)
SELECT b.id, b.posicion, b.jugador, b.ult, b.lesionado,
       b.dias_inactivo                                   AS reloj_actual,
       COALESCE(a.dias_netos, 0)                         AS dias_netos,
       b.dias_ajuste_saneo                               AS ajuste_julio,
       COALESCE(a.pausa_vigente, 0)::int                 AS pausa_vigente,
       GREATEST(b.dias_inactivo,
                COALESCE(a.dias_netos, 0) - b.dias_ajuste_saneo - COALESCE(a.pausa_vigente, 0))::int
                                                         AS reloj_nuevo,
       NOT (b.es_lider_sano OR b.congelado_admin OR b.ajuste_admin) AS tocar,
       CASE WHEN b.es_lider_sano THEN '#1 sano (congelado)'
            WHEN b.congelado_admin THEN 'congelado por admin'
            WHEN b.ajuste_admin THEN 'ajuste/perdón admin tras su último partido'
            ELSE '' END                                  AS motivo_no_tocar,
       b.umbral_aplicado
  FROM base b LEFT JOIN agg a ON a.id = b.id;

SELECT posicion, jugador, ult AS ultimo_partido, lesionado,
       reloj_actual, reloj_nuevo, reloj_nuevo - reloj_actual AS dias_devueltos,
       pausa_vigente, ajuste_julio, tocar, motivo_no_tocar,
       -- lo que cobrará el cron en su próxima corrida (sin contar el barrier)
       CASE WHEN NOT tocar OR reloj_nuevo = reloj_actual THEN ''
            ELSE concat_ws(' ',
              CASE WHEN umbral_inactividad(reloj_nuevo) > umbral_aplicado THEN
                '-' || ((CASE WHEN umbral_aplicado < 14 THEN 2 ELSE 0 END)
                        + (umbral_inactividad(reloj_nuevo) - GREATEST(umbral_aplicado, 14)) / 7) || ' puestos'
              END,
              CASE WHEN reloj_nuevo >= 28 AND umbral_aplicado < 28 AND NOT lesionado THEN '+ insignia' END)
       END AS cobro_proximo_cron
  FROM saneo_034
 ORDER BY posicion;

-- ── PASO 2: aplicar (misma sesión) ────────────────────────────────────
-- Descomentar y ejecutar SOLO después de revisar la vista previa.
/*
BEGIN;

-- a) devolver las pausas perdidas (solo sube, solo a quienes "tocar")
UPDATE players p
   SET dias_inactivo    = s.reloj_nuevo,
       semanas_inactivo = floor(s.reloj_nuevo / 7.0)::int
  FROM saneo_034 s
 WHERE p.id = s.id AND s.tocar AND s.reloj_nuevo > s.reloj_actual;

INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta)
SELECT s.id, 'admin',
       'saneo 034: devolución de ' || (s.reloj_nuevo - s.reloj_actual)
       || ' días pausados por desafíos no jugados (reloj ' || s.reloj_actual || ' → ' || s.reloj_nuevo || ')',
       s.posicion, s.posicion
  FROM saneo_034 s
 WHERE s.tocar AND s.reloj_nuevo > s.reloj_actual;

-- b) sembrar los contadores de los desafíos vigentes con la pausa que ya llevan
UPDATE challenges c SET dias_pausa_challenger = s.pausa_vigente
  FROM saneo_034 s
 WHERE c.status IN ('pending', 'accepted') AND c.challenger_id = s.id AND s.tocar;

UPDATE challenges c SET dias_pausa_challenged = s.pausa_vigente
  FROM saneo_034 s
 WHERE c.status IN ('pending', 'accepted') AND c.challenged_id = s.id AND s.tocar;

COMMIT;
*/
