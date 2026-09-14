// Criterios únicos sobre el estado de un desafío (sin dependencias: los usan las
// páginas y también los tests de db/cutover).

// Desafío activo = pending | accepted. Es el MISMO criterio de la ley:
// crear_desafio (1 desafío activo por jugador) y la pausa del reloj en cron_diario
// (_paused). Un resultado 'completed' sin aplicar NO cuenta como activo: es una
// anomalía que se muestra en el panel Admin, no un bloqueo silencioso (mig 033).
export function esDesafioActivo(c) {
  return c?.status === 'pending' || c?.status === 'accepted'
}

export function tieneDesafioActivo(challenges, playerId) {
  if (!playerId) return false
  return (challenges || []).some(c =>
    (c.challenger_id === playerId || c.challenged_id === playerId) && esDesafioActivo(c))
}

// Resultado anotado que nunca llegó al ranking (red de seguridad, mig 033).
export function esResultadoSinAplicar(c) {
  return c?.status === 'completed' && c?.ranking_applied !== true
}

// "Jugados esta semana" = resultados APLICADOS desde el inicio de la semana
// (weekly_config.fecha_inicio, 00:00 hora local). Mismo espíritu que foto_jueves,
// que resume por applied_at. Un histórico registrado con applied_at retroactivo
// (mig 033) no aparece. fechaInicio: 'YYYY-MM-DD' (PostgREST) o Date.
export function jugadoEstaSemana(c, fechaInicio) {
  if (c?.status !== 'completed' || c?.ranking_applied !== true || !c?.applied_at || !fechaInicio) return false
  const inicio = fechaInicio instanceof Date ? fechaInicio : new Date(`${fechaInicio}T00:00:00`)
  return new Date(c.applied_at).getTime() >= inicio.getTime()
}
