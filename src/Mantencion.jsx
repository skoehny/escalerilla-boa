// Pantalla estática de fuera de servicio. Sin dependencias ni llamadas de red.
export default function Mantencion() {
  return (
    <div
      style={{
        position: 'fixed',
        inset: 0,
        overflow: 'hidden',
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
      {/* Pelota de tenis de fondo: 110% del lado menor, se recorta en los bordes. */}
      <svg
        aria-hidden="true"
        viewBox="0 0 100 100"
        style={{
          position: 'absolute',
          top: '50%',
          left: '50%',
          width: '110vmin',
          height: '110vmin',
          transform: 'translate(-50%, -50%)',
          pointerEvents: 'none',
        }}
      >
        <circle cx="50" cy="50" r="50" fill="#D4E157" fillOpacity="0.28" />
        <g fill="none" stroke="#fff" strokeOpacity="0.35" strokeWidth="2.5" strokeLinecap="round">
          <path d="M 18 12 C 42 35, 42 65, 18 88" />
          <path d="M 82 12 C 58 35, 58 65, 82 88" />
        </g>
      </svg>

      <h1 style={{ position: 'relative', margin: 0, fontSize: '32px', fontWeight: 700 }}>Escalerilla</h1>
      <p style={{ position: 'relative', margin: 0, fontSize: '18px', opacity: 0.9 }}>Servicio fuera de funcionamiento.</p>
    </div>
  )
}
