// Pantalla estática de fuera de servicio. Sin dependencias ni llamadas de red.
export default function Mantencion() {
  return (
    <div
      style={{
        position: 'fixed',
        inset: 0,
        display: 'flex',
        flexDirection: 'column',
        alignItems: 'center',
        justifyContent: 'center',
        gap: '12px',
        padding: '24px',
        textAlign: 'center',
        background: '#1B5E20',
        color: '#fff',
        fontFamily: 'system-ui, -apple-system, "Segoe UI", Roboto, sans-serif',
      }}
    >
      <h1 style={{ margin: 0, fontSize: '32px', fontWeight: 700 }}>Escalerilla BOA</h1>
      <p style={{ margin: 0, fontSize: '18px', opacity: 0.9 }}>Servicio fuera de funcionamiento.</p>
    </div>
  )
}
