// Everything below the window. Each scene is fetched and started when it comes near, so none of it delays the story.
const scenes = [['.fate', './fate.js'], ['.speed', './race.js'], ['.more', './tools.js'], ['.end', './finale.js']]
for (const [name, file] of scenes) {
  const watch = new IntersectionObserver(([entry]) => {
    if (!entry.isIntersecting) return
    watch.disconnect()
    import(file)
  }, { rootMargin: '900px 0px' })
  watch.observe(document.querySelector(name))
}

/* ---- Copy ---- */

const install = document.querySelector('.install')
const copy = install.querySelector('button')
if (navigator.clipboard) {
  copy.hidden = false
  let timer
  copy.addEventListener('click', async () => {
    const command = document.querySelector('#brew')
    const status = install.querySelector('[role=status]')
    clearTimeout(timer)
    try {
      await navigator.clipboard.writeText(command.textContent)
      copy.textContent = 'Copied'
      status.textContent = 'Copied'
    } catch {
      getSelection().selectAllChildren(command)
      status.textContent = 'Command selected. Use Copy to continue.'
    }
    timer = setTimeout(() => { copy.textContent = 'Copy'; status.textContent = '' }, 2000)
  })
}
