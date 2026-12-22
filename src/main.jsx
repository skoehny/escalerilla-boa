import React from 'react'
import ReactDOM from 'react-dom/client'
import Mantencion from './Mantencion'

// true  → pantalla de fuera de servicio; no se carga la app ni el cliente de Supabase.
// false → la app normal.
const MANTENCION = true;

const root = ReactDOM.createRoot(document.getElementById('root'))

if (MANTENCION) {
  root.render(
    <React.StrictMode>
      <Mantencion />
    </React.StrictMode>
  )

  // Que nadie siga viendo la app vieja: fuera el service worker y sus cachés.
  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.getRegistrations()
      .then(regs => Promise.all(regs.map(r => r.unregister())))
      .catch(() => {})
  }
  if ('caches' in window) {
    caches.keys()
      .then(keys => Promise.all(keys.map(k => caches.delete(k))))
      .catch(() => {})
  }
} else {
  // import() dinámico: en modo mantención este chunk (y Supabase) ni se descarga.
  import('./App').then(({ default: App }) => {
    root.render(
      <React.StrictMode>
        <App />
      </React.StrictMode>
    )
  })

  if ('serviceWorker' in navigator) {
    window.addEventListener('load', () => {
      navigator.serviceWorker.register('/sw.js')
    })
  }
}
