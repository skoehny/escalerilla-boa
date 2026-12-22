-- V2 — Migración 034: la pausa por desafío es un préstamo — si el desafío no se juega, se devuelve
-- =====================================================================
-- EL CASO QUE LA MOTIVA (prod, 15/10/2026)
--   Cristian Inostroza llegó al #3 sin jugar desde el 08-sep (37 días), y Pato
--   Galilea al #2 con 10 derrotas. Ninguno ganó un partido: subieron por
--   "reacomodo por inactividad", porque el cron, al penalizar a los de arriba,
--   los baja intercambiándolos con el primer jugador de abajo que NO es barrera
--   (reloj < 14). Entre el #4 y el #13 casi todos eran barrera (lesionados o con
--   reloj >= 14); los únicos escalones disponibles eran Cristian y Pato.
--
--   ¿Por qué tenían reloj bajo sin jugar? Porque un desafío pendiente PAUSA el
--   reloj, y la pausa se regalaba: al expirar sin jugarse, el reloj "se reanudaba
--   donde iba" (mig 013) y los días pausados se perdían para siempre. Cristian
--   encadenó cinco desafíos que nunca se jugaron (cuatro contra Pato): de 37 días
--   sin jugar, 27 estuvieron pausados. Reloj en 10; debió estar en 37, lesionado
--   y barrera como los demás. Pato, del otro lado de esos desafíos, igual.
--
-- LA REGLA (la que siempre debió ser)
--   La pausa existe para no castigar a quien está coordinando un partido real.
--   Si el partido se juega, el reloj vuelve a 0 y la pausa fue irrelevante.
--   Si NO se juega (expira o se cancela sin resultado), la pausa se DEVUELVE:
--   el reloj vuelve a contar desde el último partido jugado, como si el desafío
--   nunca hubiera existido. Encadenar desafíos ya no protege a nadie.
--
-- CÓMO
--   1) Contabilidad de la pausa, por desafío y por lado:
--        challenges.dias_pausa_challenger / dias_pausa_challenged
--      El cron suma 1 al lado correspondiente cada corrida en que ese jugador
--      HABRÍA sumado reloj de no estar pausado (misma regla que _incr menos la
--      pausa: activo, con rival sano arriba o lesionado, no congelado, no
--      debutante, no jugó hoy). Un día de lluvia, o un #1 congelado, NO es un día
--      "robado" por la pausa, así que no se cuenta ni se devuelve.
--   2) Devolución: trigger BEFORE UPDATE OF status en challenges. Cuando un
--      desafío pending/accepted pasa a 'expired' (vence por cron, lo rechaza el
--      desafiado, lo cancela cualquiera de los dos o el admin), cada lado recibe
--      sus días de vuelta en dias_inactivo, con fila en ranking_log
--      ('inactividad', "devolución de N días pausados: desafío no jugado"). Un
--      trigger y no código en el cron, porque las cancelaciones por UI son
--      UPDATEs directos por PostgREST (Desafios.jsx reject, Admin.jsx cancelar/
--      caducar/rechazar) y así ninguna vía queda fuera.
--   3) Umbrales por CRUCE, no por TOQUE: con la devolución el reloj puede saltar
--      (10 → 37 de una vez) y la regla vieja (dias = 14, = 21, = 28…) no se
--      enteraría. players.umbral_aplicado guarda el último umbral ya cobrado; el
--      cron cobra TODOS los umbrales entre ese y el reloj actual: 14 (2 puestos)
--      + 21, 28, 35… (1 puesto cada uno), y la insignia si cruzó 28. Un trigger en
--      players realinea umbral_aplicado cuando el reloj BAJA (jugar → 0, perdonar
--      → 0, ajuste admin hacia abajo), así nunca se cobra dos veces un umbral.
--      Por la vía diaria normal (+1 por día) el comportamiento es IDÉNTICO al de
--      antes: se cruza un umbral a la vez.
--
-- LO QUE NO CAMBIA
--   La pausa sigue existiendo mientras el desafío está vigente (no te penalizan
--   mientras coordinas). Barrier/floor, congelamientos (023/025/026/030/031/032),
--   aplicar_resultado, crear_desafio, foto_jueves, dias_ajuste_saneo (027).
--   admin_ajustar_reloj se reemplaza solo para alinear umbral_aplicado al valor
--   fijado: "fijar días NO penaliza" sigue siendo cierto (no hay cobro
--   retroactivo por un ajuste manual).
--
-- SANEO DE LOS RELOJES ACTUALES: NO está aquí. Es db/cutover/saneo_034_pausas_perdidas.sql
--   (vista previa + aplicación), para decidirlo con los números a la vista.
--
-- ALCANCE
--   Columnas nuevas, umbral_inactividad(), 2 triggers, CREATE OR REPLACE de
--   cron_diario() (base: mig 032) y de admin_ajustar_reloj() (base: mig 023).
-- =====================================================================

-- ── 1) Columnas ───────────────────────────────────────────────────────
ALTER TABLE public.challenges
  ADD COLUMN IF NOT EXISTS dias_pausa_challenger integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS dias_pausa_challenged integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS pausa_devuelta_at     timestamptz;

ALTER TABLE public.players
  ADD COLUMN IF NOT EXISTS umbral_aplicado integer NOT NULL DEFAULT 0;

-- ── 2) umbral_inactividad(d): el mayor umbral <= d (0 si d < 14) ──────
-- Umbrales: 14, 21, 28, 35, … (14 + 7k).
CREATE OR REPLACE FUNCTION public.umbral_inactividad(p_dias integer)
RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN COALESCE(p_dias, 0) < 14 THEN 0
              ELSE 14 + 7 * ((p_dias - 14) / 7) END
$$;

-- Inicialización: nadie debe recibir un cobro retroactivo por el solo hecho de
-- aplicar esta migración. Cada jugador parte con el umbral que ya le corresponde
-- a su reloj actual.
UPDATE public.players SET umbral_aplicado = public.umbral_inactividad(dias_inactivo);

-- ── 3) Trigger players: si el reloj BAJA, el umbral se realinea ──────
-- Cubre aplicar_resultado (→ 0), admin_perdonar_inactividad (→ 0), ajustes hacia
-- abajo y cualquier UPDATE directo. Si el reloj SUBE (cron +1, devolución de
-- pausa) el umbral se queda: es justamente lo que permite cobrar lo cruzado.
CREATE OR REPLACE FUNCTION public.trg_players_umbral_fn()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
  IF NEW.dias_inactivo < OLD.dias_inactivo THEN
    NEW.umbral_aplicado := public.umbral_inactividad(NEW.dias_inactivo);
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_players_umbral ON public.players;
CREATE TRIGGER trg_players_umbral
  BEFORE UPDATE OF dias_inactivo ON public.players
  FOR EACH ROW EXECUTE FUNCTION public.trg_players_umbral_fn();

-- ── 4) Trigger challenges: devolver la pausa al cerrar sin resultado ──
-- SECURITY DEFINER: el UPDATE que lo dispara puede venir de anon por PostgREST,
-- y la función debe poder escribir players y ranking_log sin depender de RLS.
CREATE OR REPLACE FUNCTION public.trg_challenges_devolver_pausa_fn()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE
  v_pos integer;
BEGIN
  IF OLD.status IN ('pending', 'accepted') AND NEW.status = 'expired' THEN
    IF NEW.dias_pausa_challenger > 0 AND NEW.challenger_id IS NOT NULL THEN
      UPDATE players
         SET dias_inactivo    = dias_inactivo + NEW.dias_pausa_challenger,
             semanas_inactivo = floor((dias_inactivo + NEW.dias_pausa_challenger) / 7.0)::int
       WHERE id = NEW.challenger_id AND activo
       RETURNING posicion INTO v_pos;
      IF FOUND THEN
        INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta, challenge_id)
        VALUES (NEW.challenger_id, 'inactividad',
                'devolución de ' || NEW.dias_pausa_challenger || ' días pausados: desafío no jugado',
                v_pos, v_pos, NEW.id);
      END IF;
    END IF;
    IF NEW.dias_pausa_challenged > 0 AND NEW.challenged_id IS NOT NULL THEN
      UPDATE players
         SET dias_inactivo    = dias_inactivo + NEW.dias_pausa_challenged,
             semanas_inactivo = floor((dias_inactivo + NEW.dias_pausa_challenged) / 7.0)::int
       WHERE id = NEW.challenged_id AND activo
       RETURNING posicion INTO v_pos;
      IF FOUND THEN
        INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta, challenge_id)
        VALUES (NEW.challenged_id, 'inactividad',
                'devolución de ' || NEW.dias_pausa_challenged || ' días pausados: desafío no jugado',
                v_pos, v_pos, NEW.id);
      END IF;
    END IF;
    NEW.pausa_devuelta_at := now();
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_challenges_devolver_pausa ON public.challenges;
CREATE TRIGGER trg_challenges_devolver_pausa
  BEFORE UPDATE OF status ON public.challenges
  FOR EACH ROW EXECUTE FUNCTION public.trg_challenges_devolver_pausa_fn();

-- ── 5) cron_diario: contabiliza la pausa + cobra umbrales por cruce ───
CREATE OR REPLACE FUNCTION public.cron_diario()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_today date; v_last_date date; v_dias_exp integer;
  v_congel_motivo text; n_aplaz integer := 0;
  n_exp integer := 0; n_pen integer := 0; n_les integer := 0; n_sin_riv integer := 0;
  n_pausa integer := 0;
  arr_id uuid[]; n integer; k integer; idx integer; step integer; rec RECORD;
  movio boolean := false; moved jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('aplicar_resultado'));

  v_today := (now() AT TIME ZONE 'UTC')::date;
  SELECT last_cron_daily_date, COALESCE(dias_expiracion_desafio, 7)
    INTO v_last_date, v_dias_exp FROM v2_config WHERE id = 1;

  -- Guard de idempotencia diaria (aplica a AMBAS ramas: normal y congelada).
  IF v_last_date = v_today THEN
    RETURN jsonb_build_object('ok', true, 'skipped', 'ya_corrio_hoy', 'fecha', v_today);
  END IF;

  -- ── RAMA CONGELADA (mig 026) ────────────────────────────────────────
  -- Única acción: aplazar +1 día el deadline de los desafíos vigentes.
  -- NO suma dias_inactivo, NO expira, NO penaliza, NO procesa WO, y (mig 034)
  -- NO contabiliza pausa: un día de lluvia no es un día robado por el desafío.
  SELECT motivo INTO v_congel_motivo
    FROM reloj_freeze_log WHERE descongelado_en IS NULL LIMIT 1;
  IF v_congel_motivo IS NOT NULL THEN
    UPDATE challenges
       SET deadline = COALESCE(deadline, created_at::date + v_dias_exp) + 1
     WHERE status IN ('pending', 'accepted');
    GET DIAGNOSTICS n_aplaz = ROW_COUNT;

    INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta, challenge_id)
    SELECT challenger_id, 'admin', 'aplazamiento diario por congelamiento', NULL, NULL, id
      FROM challenges WHERE status IN ('pending', 'accepted');

    UPDATE v2_config SET last_cron_daily_date = v_today WHERE id = 1;

    RETURN jsonb_build_object('ok', true, 'skipped', 'reloj_congelado',
      'motivo', v_congel_motivo, 'aplazados', n_aplaz, 'fecha', v_today);
  END IF;

  -- ── RAMA NORMAL ─────────────────────────────────────────────────────
  -- Expirar. El UPDATE dispara trg_challenges_devolver_pausa: los días pausados
  -- vuelven a dias_inactivo de cada lado ANTES de calcular _paused e _incr, así
  -- que el jugador que hoy se libera entra a la corrida con su reloj real.
  UPDATE challenges SET status = 'expired'
   WHERE status IN ('pending','accepted')
     AND ( (deadline IS NOT NULL AND deadline < v_today)
        OR (deadline IS NULL AND created_at + make_interval(days => v_dias_exp) < now()) );
  GET DIAGNOSTICS n_exp = ROW_COUNT;

  DROP TABLE IF EXISTS _paused;
  CREATE TEMP TABLE _paused ON COMMIT DROP AS
    SELECT challenger_id AS pid FROM challenges WHERE status IN ('pending','accepted') AND challenger_id IS NOT NULL
    UNION
    SELECT challenged_id       FROM challenges WHERE status IN ('pending','accepted') AND challenged_id IS NOT NULL;

  -- CANDIDATOS: los que hoy sumarían reloj si no fuera por la pausa. Es la regla
  -- completa de _incr (mig 032) SIN el filtro de pausa:
  --   1. lesionado           → siempre entra: su reloj es lo que destraba la punta.
  --   2. posicion IS NULL    → entra, como siempre.
  --   3. EXISTS un sano arriba → tiene rival desafiable. Sin ninguno, se congela.
  --   + no congelado individualmente, no jugó hoy, no debutante.
  DROP TABLE IF EXISTS _cand;
  CREATE TEMP TABLE _cand ON COMMIT DROP AS
    SELECT p.id
      FROM players p
     WHERE p.activo
       AND ( COALESCE(p.lesionado, false)
             OR p.posicion IS NULL
             OR EXISTS (SELECT 1 FROM players q
                         WHERE q.activo AND q.posicion IS NOT NULL
                           AND q.posicion < p.posicion
                           AND NOT COALESCE(q.lesionado, false)) )
       AND NOT COALESCE(p.inactividad_congelada, false)
       AND (p.ultima_fecha_jugada IS NULL OR p.ultima_fecha_jugada::date < v_today)
       AND NOT (COALESCE(p.victorias,0) = 0 AND COALESCE(p.derrotas,0) = 0);

  -- INCREMENTO: candidatos no pausados. Quedar fuera de _incr es TODA la
  -- implementación del congelamiento y de la pausa: ningún UPDATE toca el reloj
  -- de quien no está acá.
  DROP TABLE IF EXISTS _incr;
  CREATE TEMP TABLE _incr ON COMMIT DROP AS
    SELECT id FROM _cand WHERE id NOT IN (SELECT pid FROM _paused);

  -- PAUSA CONTABILIZADA (mig 034): candidatos pausados. Hoy no suman, pero el día
  -- queda anotado en su desafío vigente; si ese desafío no se juega, se devuelve.
  UPDATE challenges c SET dias_pausa_challenger = c.dias_pausa_challenger + 1
   WHERE c.status IN ('pending','accepted')
     AND c.challenger_id IN (SELECT id FROM _cand WHERE id IN (SELECT pid FROM _paused));
  GET DIAGNOSTICS n_pausa = ROW_COUNT;
  UPDATE challenges c SET dias_pausa_challenged = c.dias_pausa_challenged + 1
   WHERE c.status IN ('pending','accepted')
     AND c.challenged_id IN (SELECT id FROM _cand WHERE id IN (SELECT pid FROM _paused));
  GET DIAGNOSTICS k = ROW_COUNT;
  n_pausa := n_pausa + k;

  -- Observabilidad: cuántos sanos no tenían rival desafiable arriba en esta
  -- corrida (el #1 sano incluido). Se evalúa con el estado de entrada.
  SELECT count(*) INTO n_sin_riv
    FROM players p
   WHERE p.activo AND p.posicion IS NOT NULL
     AND NOT COALESCE(p.lesionado, false)
     AND NOT EXISTS (SELECT 1 FROM players q
                      WHERE q.activo AND q.posicion IS NOT NULL
                        AND q.posicion < p.posicion
                        AND NOT COALESCE(q.lesionado, false));

  UPDATE players SET dias_inactivo = dias_inactivo + 1 WHERE id IN (SELECT id FROM _incr);

  UPDATE players SET semanas_inactivo = floor(dias_inactivo / 7.0)::int
   WHERE activo AND semanas_inactivo IS DISTINCT FROM floor(dias_inactivo / 7.0)::int;

  -- PENALIZACIONES POR CRUCE (mig 034). Se cobran todos los umbrales entre el
  -- último ya cobrado (umbral_aplicado) y el reloj actual:
  --   14 → 2 puestos; 21, 28, 35, … → 1 puesto cada uno.
  -- Por la vía diaria (+1) esto es exactamente la regla de siempre; con un salto
  -- (devolución de pausa) cobra lo que el salto cruzó.
  --
  -- El cobro NO depende de estar en _incr. El reloj solo se adelanta a su umbral
  -- por dos vías: el +1 diario (que exige estar en _incr) o una devolución de
  -- pausa (días reales que el desafío había dejado sin contar). Si el cobro
  -- exigiera "no pausado", bastaría cancelar y volver a desafiar antes de las
  -- 08:00 para que el reloj creciera sin que nunca se cobrara nada: la trampa
  -- con otro disfraz. Por eso se cobra a TODO activo con umbral atrasado,
  -- pausado o no. Los congelados (#1 sano, sin rivales, congelado por admin)
  -- no tienen cómo atrasar su umbral — no suman ni acumulan pausa —, así que
  -- en la práctica nunca entran acá; y admin_ajustar_reloj alinea el umbral al
  -- fijar días, así que un ajuste manual tampoco cobra retroactivo.
  DROP TABLE IF EXISTS _pen;
  CREATE TEMP TABLE _pen ON COMMIT DROP AS
    SELECT p.id, p.posicion AS pos_ini,
           (CASE WHEN p.umbral_aplicado < 14 THEN 2 ELSE 0 END)
           + (umbral_inactividad(p.dias_inactivo) - GREATEST(p.umbral_aplicado, 14)) / 7 AS steps
      FROM players p
     WHERE p.activo
       AND umbral_inactividad(p.dias_inactivo) > p.umbral_aplicado;
  SELECT count(*) INTO n_pen FROM _pen;

  -- Insignia automática al cruzar 28 (una sola vez por ciclo de reloj). Mismo
  -- alcance que el cobro, por la misma razón.
  DROP TABLE IF EXISTS _les;
  CREATE TEMP TABLE _les ON COMMIT DROP AS
    SELECT p.id, p.posicion
      FROM players p
     WHERE p.activo
       AND p.dias_inactivo >= 28 AND p.umbral_aplicado < 28;
  UPDATE players
     SET lesionado = true, lesion_fecha = now(),
         lesion_nota = CASE WHEN COALESCE(lesion_nota,'') = '' THEN 'Inactividad (4 semanas)' ELSE lesion_nota END
   WHERE id IN (SELECT id FROM _les);
  GET DIAGNOSTICS n_les = ROW_COUNT;

  -- Los umbrales cruzados quedan cobrados (aunque el barrier frene el
  -- movimiento: el cobro es el intento, igual que antes).
  UPDATE players SET umbral_aplicado = umbral_inactividad(dias_inactivo)
   WHERE activo
     AND umbral_inactividad(dias_inactivo) > umbral_aplicado;

  DROP TABLE IF EXISTS _barrier;
  CREATE TEMP TABLE _barrier ON COMMIT DROP AS
    SELECT id FROM players
     WHERE activo AND posicion IS NOT NULL
       AND ( dias_inactivo >= 14 OR (COALESCE(victorias,0) = 0 AND COALESCE(derrotas,0) = 0) );

  DROP TABLE IF EXISTS _before;
  CREATE TEMP TABLE _before ON COMMIT DROP AS
    SELECT id, posicion FROM players WHERE activo AND posicion IS NOT NULL;

  SELECT array_agg(id ORDER BY posicion) INTO arr_id FROM players WHERE activo AND posicion IS NOT NULL;
  n := COALESCE(array_length(arr_id, 1), 0);

  IF n > 0 THEN
    FOR rec IN SELECT pen.id, pen.steps FROM _pen pen JOIN players p ON p.id = pen.id ORDER BY p.posicion DESC LOOP
      idx := array_position(arr_id, rec.id);
      IF idx IS NULL THEN CONTINUE; END IF;
      FOR step IN 1..rec.steps LOOP
        IF idx + 1 > n THEN EXIT; END IF;
        IF EXISTS (SELECT 1 FROM _barrier b WHERE b.id = arr_id[idx + 1]) THEN EXIT; END IF;
        arr_id[idx] := arr_id[idx + 1]; arr_id[idx + 1] := rec.id; idx := idx + 1; movio := true;
      END LOOP;
    END LOOP;
    IF movio THEN
      UPDATE players SET posicion = -posicion WHERE activo AND posicion IS NOT NULL;
      FOR k IN 1..n LOOP UPDATE players SET posicion = k WHERE id = arr_id[k]; END LOOP;
    END IF;
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', b.id, 'desde', b.posicion, 'hasta', p.posicion, 'delta', b.posicion - p.posicion) ORDER BY p.posicion), '[]'::jsonb)
    INTO moved FROM _before b JOIN players p ON p.id = b.id WHERE b.posicion IS DISTINCT FROM p.posicion;

  INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta)
  SELECT b.id, 'inactividad',
         CASE WHEN pen.id IS NOT NULL THEN 'penalización por inactividad' ELSE 'reacomodo por inactividad' END,
         b.posicion, p.posicion
    FROM _before b JOIN players p ON p.id = b.id LEFT JOIN _pen pen ON pen.id = b.id
   WHERE b.posicion IS DISTINCT FROM p.posicion;

  INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta)
  SELECT l.id, 'inactividad', 'lesionado por inactividad (28 días)', l.posicion, l.posicion
    FROM _les l;

  IF movio THEN UPDATE v2_config SET last_cron_movement_at = now() WHERE id = 1; END IF;
  UPDATE v2_config SET last_cron_daily_date = v_today WHERE id = 1;

  RETURN jsonb_build_object('ok', true, 'fecha', v_today, 'expirados', n_exp,
    'penalizados', n_pen, 'lesionados_nuevos', n_les, 'congelados_sin_rivales', n_sin_riv,
    'pausas_contabilizadas', n_pausa,
    'movio', movio, 'movimientos', moved);
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'cron_diario falló: %', SQLERRM;
END;
$function$;

-- ── 6) admin_ajustar_reloj: fijar días alinea el umbral (NO cobra retroactivo) ──
CREATE OR REPLACE FUNCTION public.admin_ajustar_reloj(p_player uuid, p_dias integer, p_motivo text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE v_pos integer; v_activo boolean;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('aplicar_resultado'));
  IF p_motivo IS NULL OR btrim(p_motivo) = '' THEN RAISE EXCEPTION 'Debes indicar un motivo'; END IF;
  IF p_dias IS NULL OR p_dias < 0 THEN RAISE EXCEPTION 'Los días deben ser un entero ≥ 0'; END IF;
  SELECT posicion, activo INTO v_pos, v_activo FROM players WHERE id = p_player;
  IF NOT FOUND OR NOT v_activo THEN RAISE EXCEPTION 'El jugador no está activo en el ranking'; END IF;
  UPDATE players
     SET dias_inactivo    = p_dias,
         semanas_inactivo = floor(p_dias / 7.0)::int,
         umbral_aplicado  = umbral_inactividad(p_dias)
   WHERE id = p_player;
  INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta)
  VALUES (p_player, 'admin', p_motivo || ' — reloj ajustado a ' || p_dias || ' días', v_pos, v_pos);
  RETURN jsonb_build_object('ok', true, 'dias', p_dias);
EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'admin_ajustar_reloj falló: %', SQLERRM;
END;
$function$;
