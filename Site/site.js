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
      copy.classList.add('done')
      status.textContent = 'Copied'
    } catch {
      const selection = window.getSelection()
      selection.selectAllChildren(command)
      status.textContent = 'Command selected. Use Copy to continue.'
    }
    timer = setTimeout(() => {
      copy.classList.remove('done')
      status.textContent = ''
    }, 2000)
  })
}

const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)')

function horizon() {
  const art = document.querySelector('.horizon')
  const canvas = art.querySelector('canvas')
  const toggle = document.querySelector('.motion')
  // Leave the network and GPU to the still and the page until everything else has loaded.
  const loaded = document.readyState === 'complete' ? Promise.resolve() : new Promise(done => addEventListener('load', done, { once: true }))
  let hole
  let paused = false
  let visible = false

  const still = () => reduceMotion.matches || navigator.connection?.saveData
  const wanted = () => !still() && !paused && visible && !document.hidden

  async function update() {
    toggle.hidden = still() || hole === null
    if (hole === null) return
    if (!wanted()) return hole?.pause?.()
    hole ??= loaded.then(() => import('/horizon.js')).then(({ blackHole }) =>
      blackHole(canvas, { onReady: () => art.classList.add('live') }))
    const ready = await hole
    if (!ready) {
      // No WebGL 2 with float targets: keep the still.
      hole = null
      toggle.hidden = true
      return
    }
    hole = ready
    if (wanted()) ready.play()
    else ready.pause()
  }
  function showState() {
    toggle.classList.toggle('paused', paused)
    toggle.setAttribute('aria-label', paused ? 'Play animation' : 'Pause animation')
  }
  canvas.addEventListener('horizonlost', () => art.classList.remove('live'))
  toggle.addEventListener('click', () => {
    paused = !paused
    showState()
    update()
  })
  document.addEventListener('visibilitychange', update)
  reduceMotion.addEventListener('change', update)
  new IntersectionObserver(([entry]) => {
    visible = entry.isIntersecting
    update()
  }).observe(art)
}

const easing = 'cubic-bezier(.2,.8,.2,1)'
function reveal(element, distance = 12, delay = 0) {
  if (reduceMotion.matches || !element.animate) return
  element.animate([
    { opacity: 0, transform: 'translateY(' + distance + 'px)' },
    { opacity: 1, transform: 'translateY(0)' }
  ], { duration: 540, delay, easing, fill: 'backwards' })
}

// Match the SwiftUI Vortex in NukeDial.swift. Only draw frames during a transition.
function drawDial(ctx, power) {
  const tau = 2 * Math.PI
  const energy = (power - 1) / 2
  const turn = .29 + energy * .88
  const radius = ctx.canvas.width / 2
  const point = (angle, r) => [Math.cos(angle) * r, Math.sin(angle) * r]
  ctx.setTransform(radius, 0, 0, radius, radius, radius)
  ctx.clearRect(-1, -1, 2, 2)
  const halo = ctx.createRadialGradient(0, 0, .35, 0, 0, 1)
  halo.addColorStop(0, '#fe4a0200')
  halo.addColorStop(.58, 'rgba(254,74,2,' + (.13 + energy * .12) + ')')
  halo.addColorStop(1, '#fe4a0200')
  ctx.fillStyle = halo
  ctx.fillRect(-1, -1, 2, 2)
  for (let i = 0; i < 120; i++) {
    const angle = tau * i / 120
    const major = i % 10 === 0
    ctx.strokeStyle = major ? '#ffffff75' : '#ffffff36'
    ctx.lineWidth = major ? .0065 : .0045
    ctx.beginPath()
    ctx.moveTo(...point(angle, major ? .959 : .977))
    ctx.lineTo(...point(angle, .994))
    ctx.stroke()
  }
  const step = tau / 156
  for (let i = 0; i < 156; i++) {
    const a = i * step
    const angle = a + energy * 1.65
    const ripple = Math.cos(4 * a + power * 1.08) * (1 - energy) + Math.cos(3 * a + power * .8) * energy
    const light = (Math.cos(2 * a - .47 + energy * 1.3) + 1) / 2
    const outer = .85 + (.061 + energy * .027) * ripple + .01 * Math.sin(a * 6 + energy)
    const inner = .658 - .095 * energy + (.022 + .014 * energy) * Math.sin(3 * a + power)
    const end = angle + turn + .105 * ripple
    const width = step * (.84 + energy * .1)
    const begin = point(angle, inner)
    const tip = point(end, outer)
    const shade = ctx.createLinearGradient(...begin, ...tip)
    shade.addColorStop(0, 'rgba(255,' + (97 - 56 * energy + 117 * light) + ',' + (17 + 61 * light) + ',' + (.64 + light * .36) + ')')
    shade.addColorStop(.52, 'rgba(255,' + (66 - 54 * energy + 71 * light) + ',' + (10 + 18 * light) + ',.98)')
    shade.addColorStop(1, 'rgba(255,' + (79 - 51 * energy) + ',4,' + (.29 + light * .69) + ')')
    ctx.fillStyle = shade
    ctx.beginPath()
    ctx.moveTo(...begin)
    ctx.bezierCurveTo(...point(angle + turn * .32, inner + .018), ...point(end - turn * .33, outer + .022), ...tip)
    ctx.bezierCurveTo(...point(end - turn * .33 + width * 1.55, outer + .022),
      ...point(angle + turn * .32 + width, inner + .018), ...point(angle + width * .72, inner))
    ctx.closePath()
    ctx.fill()
  }
}

function vortex(canvas) {
  const ctx = canvas.getContext('2d')
  let frame
  let power = 1
  return level => {
    cancelAnimationFrame(frame)
    const from = power
    const start = performance.now()
    function step(time) {
      const t = reduceMotion.matches ? 1 : Math.min(1, Math.max(0, (time - start) / 650))
      power = from + (level - from) * (1 - (1 - t) ** 3)
      drawDial(ctx, power)
      if (t < 1) frame = requestAnimationFrame(step)
    }
    if (from === level) drawDial(ctx, level)
    else step(start)
  }
}

// Sample data in decimal GB, grouped like the app's categories. Like the app, only `trash` items go to the Trash.
const sweep = [
  { title: 'Linked worktrees', icon: 'branch', gb: 18.2, n: 34 },
  { title: 'Abandoned agent worktrees', icon: 'branch', gb: 11.1, n: 21 },
  { title: 'Xcode DerivedData', icon: 'cache', gb: 9.6, n: 12 },
  { title: 'Landed agent worktrees', icon: 'branch', gb: 2.8, n: 9 },
  { title: 'Download caches', icon: 'download', gb: 2.6, n: 7 },
  { title: 'npx installs', icon: 'folder', gb: 1.9, n: 13 },
  { title: 'Logs', icon: 'file', gb: .9, n: 40 }
]
const deep = [
  ...sweep,
  { title: 'Installed toolchains', icon: 'chip', gb: 15.1, n: 23 },
  { title: 'Simulators', icon: 'phone', gb: 6.4, n: 8 },
  { title: 'Docker images', icon: 'cube', gb: 4.2, n: 16 },
  { title: 'Old screenshots', icon: 'image', gb: 3.5, n: 3895, trash: true },
  { title: 'Xcode archives', icon: 'cache', gb: 2.3, n: 5, trash: true }
]
const levels = {
  sweep: { name: 'Sweep', power: 1, title: 'Clear builds and clutter', detail: 'Caches, logs, build output and agent worktrees.', items: sweep },
  deep: { name: 'Deep', power: 2, title: 'Clear developer tools', detail: 'Also simulators, Docker, toolchains, archives and old screenshots.', items: deep },
  moab: {
    name: 'MOAB', power: 3, title: 'Clear everything', detail: 'Also music, movies, downloads, apps, models, VMs and backups.',
    items: [
      ...deep,
      { title: 'Music, movies and downloads', icon: 'film', gb: 69.2, n: 1638, trash: true },
      { title: 'Virtual machine disks', icon: 'cube', gb: 27, n: 2, trash: true },
      { title: 'Agent context folders', icon: 'context', gb: 22.4, n: 131, trash: true },
      { title: 'Local AI models', icon: 'chip', gb: 18.6, n: 2, trash: true },
      { title: 'Device backups', icon: 'phone', gb: 12.1, n: 2, trash: true },
      { title: 'Large apps', icon: 'app', gb: 9.8, n: 6, trash: true }
    ]
  }
}
const size = gb => gb < 1 ? Math.round(gb * 1000) + ' MB' : (gb >= 100 ? gb.toFixed(0) : gb.toFixed(1)) + ' GB'
const items = n => n.toLocaleString('en-US') + (n === 1 ? ' item' : ' items')
const icon = id => '<svg aria-hidden="true"><use href="#' + id + '"/></svg>'

function cleanupDemo(app) {
  const find = selector => app.querySelector(selector)
  const dial = vortex(find('canvas'))
  const effect = find('.effect')
  const primary = find('.demo-actions .primary')
  const secondary = find('.demo-actions .secondary')
  const rows = find('.items')
  const alert = find('.alert')
  const status = find('.app [role=status]')
  let free = 182.4
  let level
  let off
  let open
  let state

  const chosen = () => level.items.filter(item => !off.has(item.title))
  const sum = list => list.reduce((total, item) => total + item.gb, 0)
  const count = list => list.reduce((total, item) => total + item.n, 0)
  function showFree() { find('.free b').textContent = size(free) }

  function showPlan(key) {
    level = levels[key]
    off = new Set()
    open = false
    state = 'plan'
    find('#level-' + key).checked = true
    effect.pause()
    app.classList.remove('receipt', 'playing')
    find('.levels').hidden = false
    find('.description h3').textContent = level.title
    find('.description p').textContent = level.detail
    dial(level.power)
    update()
    reveal(find('.description'), 6)
  }

  function update() {
    const list = chosen()
    find('.reading strong').innerHTML = size(sum(list)).replace(' ', ' <small>') + '</small>'
    find('.reading span').textContent = items(count(list))
    primary.querySelector('use').setAttribute('href', '#bolt')
    primary.querySelector('span').textContent = list.length ? 'Nuke ' + size(sum(list)) : 'Nothing selected'
    primary.disabled = !list.length
    secondary.hidden = true
    find('.hint').textContent = level === levels.sweep
      ? 'What you can rebuild or download again is deleted for good.'
      : 'What you can rebuild or download again is deleted for good. The rest goes to the Trash.'
    status.textContent = level.name + '. ' + size(sum(list)) + ' selected.'
    showRows()
  }

  function showRows() {
    const sorted = [...level.items].sort((a, b) => b.gb - a.gb)
    const shown = open || sorted.length <= 7 ? sorted : sorted.slice(0, 6)
    rows.replaceChildren()
    shown.forEach((item, index) => {
      const row = document.createElement('label')
      row.className = 'item'
      row.innerHTML = '<input type="checkbox" role="switch"' + (off.has(item.title) ? '' : ' checked') + '>' +
        icon(item.icon) + '<span>' + item.title + ' <small>' + items(item.n) + '</small></span><b>' + size(item.gb) + '</b>'
      row.querySelector('input').addEventListener('change', event => {
        if (event.target.checked) off.delete(item.title)
        else off.add(item.title)
        update()
      })
      if (state === 'plan') reveal(row, 6, index * 30)
      rows.append(row)
    })
    if (shown.length < sorted.length) {
      const more = document.createElement('button')
      more.type = 'button'
      more.className = 'item more-rows'
      const rest = sorted.slice(shown.length)
      more.innerHTML = icon('list') + '<span>' + rest.length + ' more categories</span><b>' + size(sum(rest)) + '</b>'
      more.addEventListener('click', () => { open = true; showRows() })
      rows.append(more)
    }
  }

  function nuke() {
    const list = chosen()
    if (alert.open) alert.close()
    const trashed = list.filter(item => item.trash)
    const moved = sum(trashed)
    const deleted = sum(list) - moved
    free += deleted
    showFree()
    find('.description h3').textContent = size(deleted || moved) + (deleted ? ' freed' : ' in Trash')
    primary.dataset.moved = moved
    if (moved) {
      state = 'trash'
      find('.description p').textContent = (deleted ? size(moved) + ' more is in Trash. ' : '') +
        'Empty it to get that back now, or Undo to put it back.'
      primary.querySelector('use').setAttribute('href', '#bolt')
      primary.querySelector('span').textContent = 'Empty Trash'
      secondary.hidden = false
      secondary.textContent = 'Undo'
      find('.hint').textContent = 'Only what this cleanup moved is deleted.'
    } else finish('Gone for good. You can rebuild, download or check these out again.')
    primary.disabled = false
    status.textContent = find('.description h3').textContent + '.'
    if (!reduceMotion.matches && !navigator.connection?.saveData) {
      // Short clips of the app's Metal shader. The result never waits for playback.
      effect.src = '/' + level.name.toLowerCase() + '-run.mp4'
      effect.play().catch(() => app.classList.remove('playing'))
    }
    reveal(find('.description'))
    primary.focus({ preventScroll: true })
  }

  function finish(detail) {
    state = 'freed'
    find('.description p').textContent = detail
    primary.querySelector('use').setAttribute('href', '#reset')
    primary.querySelector('span').textContent = 'Start over'
    secondary.hidden = true
    find('.hint').textContent = 'Sample data. This demo can’t see your Mac.'
  }

  function empty() {
    free += Number(primary.dataset.moved)
    showFree()
    find('.description h3').textContent = size(sum(chosen())) + ' freed'
    finish('Gone for good. ' + size(free) + ' free now.')
    status.textContent = find('.description h3').textContent + '.'
    reveal(find('.description'))
  }

  function ask() {
    const list = chosen()
    const personal = level === levels.moab ? sum(list.filter(item => ['film', 'app'].includes(item.icon))) : 0
    const permanent = list.filter(item => ['Simulators', 'Docker images'].includes(item.title)).length
    find('#alert-title').textContent = 'Nuke ' + size(sum(list)) + '?'
    find('#alert-text').textContent = 'Anything in use or changed since the scan stays put.' +
      (personal ? ' This includes ' + size(personal) + ' of your music, movies, downloads and apps.' : '') +
      (permanent ? ' Simulators and Docker data can’t be put back.' : '') +
      ' What you can rebuild or download again is deleted for good.' +
      (list.some(item => item.trash) ? ' Put the rest back from History.' : '')
    find('.alert .nuke').textContent = 'Nuke ' + items(count(list))
    alert.showModal()
    find('.alert .cancel').focus()
  }

  effect.addEventListener('playing', () => {
    if (state !== 'plan' && !reduceMotion.matches) app.classList.add('playing')
  })
  effect.addEventListener('ended', () => app.classList.remove('playing'))
  reduceMotion.addEventListener('change', () => {
    effect.pause()
    app.classList.remove('playing')
  })
  primary.addEventListener('click', () => {
    if (state === 'plan') level === levels.sweep ? nuke() : ask()
    else if (state === 'trash') empty()
    else { free = 182.4; showFree(); showPlan(level.name.toLowerCase()) }
  })
  secondary.addEventListener('click', () => {
    finish('Undo complete. What was in the Trash is back.')
    status.textContent = 'Undo complete.'
    primary.focus({ preventScroll: true })
  })
  find('.alert .nuke').addEventListener('click', nuke)
  find('.alert .cancel').addEventListener('click', () => alert.close())
  find('.levels').addEventListener('change', event => showPlan(event.target.value))
  showFree()
  showPlan('sweep')
  app.hidden = false
  document.querySelector('.try').hidden = false
}

const app = document.querySelector('.demo')
if (app.querySelector('canvas').getContext('2d') && app.querySelector('dialog').showModal) cleanupDemo(app)
// Content below the fold is never hidden and faded back in: a reveal that starts after the content is already on
// screen makes it blink out while scrolling, worst on phones.
if ('IntersectionObserver' in window) horizon()
