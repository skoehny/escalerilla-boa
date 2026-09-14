-- V2 — Migración 033: registro de partidos históricos + ninguna fila nace 'completed' por PostgREST
-- =====================================================================
-- INCIDENTE QUE LA MOTIVA (prod, 14/09/2026)
--   "Agregar historial" (Admin → Acciones) hacía un INSERT directo por PostgREST:
--     status='completed' SIN ranking_applied (default false), sin anotado_por, sin
--     sets, sin resultado_ingresado_at (el trigger trg_stamp_resultado es BEFORE
--     UPDATE: no corre en INSERT) y sin revisar el error.
--   La fila nació en el estado "resultado anotado, en tránsito a aplicarse" y nada
--   podía cerrarlo: aplicar_pendientes exige validado o ventana vencida (con
--   resultado_ingresado_at NULL la ventana nunca empieza), la UI de validar y
--   corregir exige ranking_applied=true, y Admin → Desafíos solo lista
--   pending/accepted. El front, que contaba ese estado como "desafío activo",
--   bloqueó en silencio a los dos jugadores (sin Desafiar, sin ser desafiables)
--   mientras su reloj de inactividad seguía corriendo.
--   Destrabe puntual ya aplicado a mano en prod. Esta migración es el fix estructural.
--
-- QUÉ HACE
--   1) RPC admin_registrar_historico: inserta el partido YA CERRADO en una sola
--      sentencia, con lock y log. Nunca pasa por el estado en tránsito.
--   2) Política RLS RESTRICTIVE de INSERT sobre challenges: ninguna fila puede
--      nacer con status distinto de pending/accepted por PostgREST. Solo una
--      función SECURITY DEFINER (dueño postgres, BYPASSRLS) puede insertar
--      'completed' — hoy, únicamente esta RPC.
--
-- UN HISTÓRICO ES UN REGISTRO, NO UN RESULTADO COMPETITIVO
--   La RPC NO mueve el ranking, NO toca relojes (dias_inactivo, semanas_inactivo,
--   dias_ajuste_saneo, inactividad_congelada), NO toca ultima_fecha_jugada ni la
--   lesión. Si además el admin quiere efectos deportivos, las herramientas son las
--   RPC existentes, caso a caso y con motivo (todas con lock y ranking_log):
--     • admin_ajustar_posicion(p_player, p_nueva_pos, p_motivo)
--     • admin_ajustar_reloj(p_player, p_dias, p_motivo)
--     • admin_perdonar_inactividad(p_player, p_motivo)
--   Lo único derivado que SÍ se sincroniza es victorias/derrotas, vía
--   recalcular_stats: esos contadores se recalculan SIEMPRE desde challenges
--   (cuentan todo 'completed'), así que un histórico igual se sumaría solo la
--   próxima vez que cualquiera de los dos jugara. Recalcular ahora evita esa
--   diferencia silenciosa entre el V/D del Ranking y el historial del perfil.
--
-- APPLIED_AT = FECHA DEL PARTIDO (00:00 America/Santiago), NO now()
--   corregir_resultado y Resultados.jsx toman como "último aplicado" el
--   ORDER BY applied_at DESC. Un histórico con now() se volvería el último y
--   bloquearía la corrección del último partido real. Por eso:
--     • applied_at = fecha del partido;
--     • y se RECHAZA si esa fecha no queda estrictamente antes del último resultado
--       aplicado de la liga (caso raro: histórico más nuevo que todo lo jugado).
--       Así la garantía no depende de la fecha que elija el admin.
--   Consecuencias buscadas: "Jugados esta semana" (applied_at >= inicio de semana)
--   y la foto del jueves (applied_at en los últimos 7 días) solo lo muestran si el
--   partido de verdad cae en ese rango.
--
-- MARCADOR
--   Se valida con validar_marcador según el formato VIGENTE (v2_config), igual que
--   todo resultado. Un set empatado se rechaza con mensaje propio antes de validar
--   (validar_marcador solo diría "Marcador inválido"). p_ganador es explícito y debe
--   coincidir con el que se deriva del marcador: nada se adivina.
--
-- POLÍTICA RLS: por qué RESTRICTIVE
--   Las políticas PERMISSIVE se combinan con OR: agregar una más no restringe nada
--   si ya existe otra con WITH CHECK (true) (en test se llama challenges_insert_all;
--   en prod el nombre puede ser otro). Una RESTRICTIVE se combina con AND con todas
--   las permisivas, así que acota el INSERT sin depender de cómo se llamen las
--   existentes y sin borrar ninguna. Flujos que insertan por PostgREST hoy:
--     • Admin.jsx createChallengeAdmin → status 'accepted'  ✔
--     • supabase.js createChallenge   → status 'pending'   ✔ (sin uso actual)
--     • Admin.jsx addHistorial        → pasa a esta RPC
--   crear_desafio, marcar_wo, aplicar_resultado… son SECURITY DEFINER con dueño
--   postgres (BYPASSRLS): la política no los alcanza.
--   NO cubre UPDATE: el flujo normal ("Jugamos", Resultados, Admin) sí pasa
--   pending/accepted → completed por UPDATE y luego llama aplicar_resultado; si ese
--   llamado fallara, el trigger ya estampó resultado_ingresado_at y
--   aplicar_pendientes lo rescata al vencer la ventana. La alerta nueva del panel
--   Admin es la red de seguridad para cualquier resto.
--
-- LO QUE NO TOCA
--   cron_diario, aplicar_resultado, aplicar_pendientes, crear_desafio,
--   corregir_resultado, validar_resultado, marcar_wo, foto_jueves, triggers.
-- =====================================================================

-- ── 1) RPC admin_registrar_historico ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_registrar_historico(
  p_challenger uuid,
  p_challenged uuid,
  p_ganador    text,              -- 'challenger' | 'challenged'
  p_sets       jsonb,             -- [{a,b}, ...] según el formato vigente
  p_fecha      date,              -- día en que se jugó
  p_admin      uuid,              -- quien lo registra (debe ser admin)
  p_court      text DEFAULT NULL,
  p_hora       text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  ch          players%ROWTYPE;
  cd          players%ROWTYPE;
  v_formato   text;
  v_val       jsonb;
  v_ganador   text;
  v_ts        timestamptz;
  v_ultimo    timestamptz;
  v_hoy       date := (now() AT TIME ZONE 'America/Santiago')::date;
  v_id        uuid;
  v_marcador  text;
  i           integer;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('aplicar_resultado'));

  IF NOT EXISTS (SELECT 1 FROM players WHERE id = p_admin AND COALESCE(es_admin, false)) THEN
    RAISE EXCEPTION 'Solo un administrador puede registrar partidos históricos';
  END IF;

  IF p_challenger IS NULL OR p_challenged IS NULL THEN
    RAISE EXCEPTION 'Selecciona ambos jugadores';
  END IF;
  IF p_challenger = p_challenged THEN
    RAISE EXCEPTION 'Un jugador no puede jugar contra sí mismo';
  END IF;
  SELECT * INTO ch FROM players WHERE id = p_challenger;
  IF NOT FOUND THEN RAISE EXCEPTION 'Jugador A no encontrado'; END IF;
  SELECT * INTO cd FROM players WHERE id = p_challenged;
  IF NOT FOUND THEN RAISE EXCEPTION 'Jugador B no encontrado'; END IF;

  IF p_fecha IS NULL THEN RAISE EXCEPTION 'Indica la fecha del partido'; END IF;
  IF p_fecha > v_hoy THEN RAISE EXCEPTION 'La fecha del partido no puede ser futura'; END IF;

  IF p_ganador IS NULL OR p_ganador NOT IN ('challenger', 'challenged') THEN
    RAISE EXCEPTION 'Indica el ganador (challenger o challenged)';
  END IF;

  -- Empate: se rechaza explícitamente, antes de validar_marcador.
  IF p_sets IS NOT NULL AND jsonb_typeof(p_sets) = 'array' THEN
    FOR i IN 0 .. jsonb_array_length(p_sets) - 1 LOOP
      IF (p_sets->i->>'a') IS NOT NULL AND (p_sets->i->>'a') = (p_sets->i->>'b') THEN
        RAISE EXCEPTION 'Marcador empatado (%-%): un partido no puede terminar empatado, revisa el marcador',
          p_sets->i->>'a', p_sets->i->>'b';
      END IF;
    END LOOP;
  END IF;

  SELECT COALESCE(formato_partido, 'set9') INTO v_formato FROM v2_config WHERE id = 1;
  v_val := validar_marcador(v_formato, p_sets);
  IF NOT (v_val->>'ok')::boolean THEN
    RAISE EXCEPTION '%', v_val->>'error';
  END IF;
  v_ganador := CASE WHEN v_val->>'ganador' = 'a' THEN 'challenger' ELSE 'challenged' END;
  IF v_ganador <> p_ganador THEN
    RAISE EXCEPTION 'El ganador indicado no coincide con el marcador';
  END IF;

  -- applied_at = fecha del partido, y nunca el "último aplicado" de la liga.
  v_ts := p_fecha::timestamp AT TIME ZONE 'America/Santiago';
  SELECT max(applied_at) INTO v_ultimo FROM challenges WHERE ranking_applied AND applied_at IS NOT NULL;
  IF v_ultimo IS NOT NULL AND v_ts >= v_ultimo THEN
    RAISE EXCEPTION 'La fecha (%) no es anterior al último resultado aplicado de la liga (%): un histórico no puede quedar como el último aplicado',
      to_char(p_fecha, 'DD-MM-YYYY'), to_char(v_ultimo AT TIME ZONE 'America/Santiago', 'DD-MM-YYYY HH24:MI');
  END IF;

  -- Doble registro (doble click, o el mismo partido cargado dos veces).
  IF EXISTS (SELECT 1 FROM challenges
              WHERE status = 'completed' AND slot_day = to_char(p_fecha, 'YYYY-MM-DD')
                AND ((challenger_id = p_challenger AND challenged_id = p_challenged)
                  OR (challenger_id = p_challenged AND challenged_id = p_challenger))) THEN
    RAISE EXCEPTION 'Ya hay un partido registrado entre ambos el %', to_char(p_fecha, 'DD-MM-YYYY');
  END IF;

  INSERT INTO challenges (
    challenger_id, challenged_id, status, ganador, score_a, score_b, sets,
    slot_day, slot_court, slot_hour, pago_confirmado, created_at,
    ranking_applied, applied_at, resultado_validado, validado_por, anotado_por,
    is_wo, is_wildcard, disputado
  ) VALUES (
    p_challenger, p_challenged, 'completed', v_ganador,
    (v_val->>'score_a')::int, (v_val->>'score_b')::int, p_sets,
    to_char(p_fecha, 'YYYY-MM-DD'), NULLIF(btrim(COALESCE(p_court, '')), ''), NULLIF(btrim(COALESCE(p_hora, '')), ''),
    true, v_ts,
    true, v_ts, true, p_admin, p_admin,
    false, false, false
  )
  RETURNING id INTO v_id;

  -- V/D derivados de challenges (ver cabecera). Nada más de players se toca.
  PERFORM recalcular_stats(p_challenger, p_challenged);

  v_marcador := (SELECT string_agg((s->>'a') || '-' || (s->>'b'), ' ') FROM jsonb_array_elements(p_sets) s);
  INSERT INTO ranking_log (player_id, causa, detalle, desde, hasta, challenge_id)
  VALUES
    (p_challenger, 'admin',
     'partido histórico registrado (' || to_char(p_fecha, 'DD-MM-YYYY') || ', ' || v_marcador || ', '
       || CASE WHEN v_ganador = 'challenger' THEN 'gana' ELSE 'pierde' END || ') — sin efecto en ranking ni reloj',
     ch.posicion, ch.posicion, v_id),
    (p_challenged, 'admin',
     'partido histórico registrado (' || to_char(p_fecha, 'DD-MM-YYYY') || ', ' || v_marcador || ', '
       || CASE WHEN v_ganador = 'challenged' THEN 'gana' ELSE 'pierde' END || ') — sin efecto en ranking ni reloj',
     cd.posicion, cd.posicion, v_id);

  RETURN jsonb_build_object('ok', true, 'challenge_id', v_id, 'ganador', v_ganador,
    'score_a', (v_val->>'score_a')::int, 'score_b', (v_val->>'score_b')::int, 'applied_at', v_ts);
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'admin_registrar_historico falló: %', SQLERRM;
END;
$function$;
GRANT EXECUTE ON FUNCTION public.admin_registrar_historico(uuid, uuid, text, jsonb, date, uuid, text, text) TO anon, authenticated;

-- ── 2) RLS: ninguna fila nace fuera de pending/accepted por PostgREST ─
DROP POLICY IF EXISTS challenges_insert_solo_activos ON public.challenges;
CREATE POLICY challenges_insert_solo_activos ON public.challenges
  AS RESTRICTIVE
  FOR INSERT
  WITH CHECK (status IN ('pending', 'accepted'));
