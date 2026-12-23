// Loads the app window when it is about a screen away. Until then the page shows it as plain, inert HTML.
const mac = document.querySelector('.mac')
const near = new IntersectionObserver(async ([entry]) => {
  if (!entry.isIntersecting) return
  near.disconnect()
  const { start } = await import('./window-app.js')
  start(mac)
}, { rootMargin: '1200px 0px' })
near.observe(mac)
