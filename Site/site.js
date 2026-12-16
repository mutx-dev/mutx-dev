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

function revealAnswer() {
  const section = document.getElementById(location.hash.slice(1))
  if (section instanceof HTMLDetailsElement) section.open = true
}
window.addEventListener('hashchange', revealAnswer)
revealAnswer()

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

// Illustrative data, in decimal MB. Personal storage stays outside every cleanup plan.
const sweep = [
  { title: 'Simulator caches', icon: 'cache', mb: 2520, path: '~/Library/Developer/CoreSimulator/Caches', detail: 'Simulator rebuilds these on the next boot.' },
  { title: 'Node compile cache', icon: 'cache', mb: 880, path: '/private/tmp/node-compile-cache/v22.6.0', detail: 'Node rebuilds the cache when it next runs.' },
  { title: 'Codex app logs', icon: 'file', mb: 220, path: '~/Library/Logs/com.openai.codex/2026/10/04', detail: 'A day of logs untouched for over two weeks.' },
  { title: 'Claude Code scratch', icon: 'folder', mb: 30, path: '/private/tmp/claude-501/-Users-demo-Orbit/8bd6…', detail: 'Temporary files from an idle session.' }
]
const deep = [
  ...sweep,
  { title: 'Xcode DerivedData', icon: 'cache', mb: 12120, path: '~/Library/Developer/Xcode/DerivedData/Orbit-ktwe…', detail: 'An idle project. Its next build may take longer.' },
  { title: 'Browser cache', icon: 'browser', mb: 1900, path: '~/Library/Caches/Google/Chrome/Default/Cache', detail: 'Chrome is closed. Cookies and history stay in place.' },
  { title: 'Finished worktree', icon: 'branch', mb: 1720, path: '~/.codex/worktrees/a1b2/Orbit', detail: 'Merged changes, clean working tree and no active processes.' }
]
const levels = {
  sweep: { name: 'Sweep', power: 1, title: 'Clear builds and clutter', detail: 'Caches, logs, build output and agent worktrees.', items: sweep },
  deep: { name: 'Deep', power: 2, title: 'Clear developer tools', detail: 'Also simulators, Docker, old Xcode, archives and old sessions.', items: deep },
  moab: {
    name: 'MOAB', power: 3, title: 'Clear everything', detail: 'Also music, movies, downloads, apps, models, VMs and backups.',
    items: [
      ...deep,
      { title: 'Project artifacts', icon: 'folder', mb: 20440, path: '~/Developer/Atlas/target', detail: 'Rust build output. Cargo can rebuild it from source.' },
      { title: 'Idle dependencies', icon: 'folder', mb: 2190, path: '~/Developer/Atlas/web/node_modules', detail: 'No local edits found. Reinstall packages before development.' }
    ]
  }
}
const storage = {
  files: {
    hint: 'Check the file path first. For iCloud, verify the upload in Finder before choosing Remove Download.',
    warning: 'Moving a file can break projects or playlists. Keep a backup before emptying Trash.',
    items: [
      { title: 'Launch edit.mov', mb: 3100, path: '~/Downloads/Launch edit.mov', detail: 'Local video export.' },
      { title: 'Photo archive.zip', mb: 1800, path: 'iCloud Drive/Photos/Photo archive.zip', detail: 'Suggestion only · Check in Finder.', keep: true }
    ]
  },
  copies: {
    hint: 'Matching names and sizes are clues. Choose Compare to check the contents of these two local files byte for byte.',
    warning: 'The other copy stays where it is. Check which path your projects use.',
    items: [
      { title: 'Orbit.mov', mb: 845, path: '~/Downloads/Orbit.mov' },
      { title: 'Orbit.mov', mb: 845, path: '~/Movies/Orbit.mov', detail: 'Stays in place.', keep: true }
    ]
  },
  apps: {
    hint: 'Choose idle apps you own and their caches separately. Settings and saved projects stay in place.',
    warning: 'Moving an app can break shortcuts and integrations. Its cache is a separate choice.',
    items: [
      { title: 'Orbit Studio', mb: 1420, path: '~/Applications/Orbit Studio.app', detail: 'An idle app owned by this user.' },
      { title: 'Orbit Studio cache', mb: 680, path: '~/Library/Caches/dev.orbit.studio/fsCachedData', detail: 'Optional. Checked separately from the app.' }
    ]
  },
  tools: {
    hint: 'These files can be shared by multiple projects. Manage them in the app that created them.',
    items: [
      { title: 'Ollama models', mb: 16100, path: '~/.ollama/models', detail: 'Suggestion only · Manage in Ollama.', keep: true },
      { title: 'Docker virtual disk', mb: 8900, path: '~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw', detail: 'Suggestion only · Manage in Docker Desktop.', keep: true }
    ]
  }
}
const total = items => items.reduce((sum, item) => sum + item.mb, 0)
const size = mb => mb >= 1000 ? (mb / 1000).toFixed(2) + ' GB' : mb + ' MB'
const count = items => items.length + (items.length === 1 ? ' item' : ' items')
const icon = id => '<svg aria-hidden="true"><use href="#' + id + '"/></svg>'

function cleanupDemo(app) {
  const find = selector => app.querySelector(selector)
  const dial = vortex(find('canvas'))
  const effect = find('.effect')
  const primary = find('.demo-actions .primary')
  const review = find('.review')
  const rows = find('.items')
  const sheet = find('dialog')
  const choices = find('.choices')
  const submit = find('.sheet-foot .primary')
  const cancel = find('.cancel')
  const screen = matchMedia('(prefers-color-scheme: dark)')
  let level
  let plan
  let moved
  let kind
  let candidates
  let selected
  let confirming
  let compared

  function screenshot() {
    find('.shot').href = '/' + level.name.toLowerCase() + (screen.matches ? '-dark' : '') + '.webp'
    find('.shot span').textContent = 'View ' + level.name + ' screenshot'
  }

  function showPlan(key, restored = false) {
    level = levels[key]
    plan = [...level.items].sort((a, b) => b.mb - a.mb)
    moved = null
    find('#level-' + key).checked = true
    effect.pause()
    app.classList.remove('receipt', 'playing')
    find('.levels').hidden = false
    find('.scope').hidden = key !== 'moab'
    find('.reading strong').innerHTML = size(total(plan)).replace(' ', ' <small>') + '</small>'
    find('.reading span').textContent = count(plan)
    find('.description h3').textContent = level.title
    find('.description p').textContent = level.detail
    const quick = key === 'sweep'
    primary.querySelector('use').setAttribute('href', quick ? '#bolt' : '#list')
    primary.querySelector('span').textContent = quick ? 'Nuke ' + count(plan) : 'Review ' + count(plan) + '…'
    review.hidden = !quick
    find('.hint').textContent = restored ? 'Undo complete. All sample items are back.' :
      quick ? 'Moves straight to Trash. Undo in Activity.' : 'Nothing moves until you confirm.'
    find('.items-head h3').textContent = 'Included'
    const amount = size(total(plan)) + ' across ' + count(plan) + '.'
    find('.app [role=status]').textContent = restored ? 'All sample items restored.' : level.name + '. ' + amount
    screenshot()
    dial(level.power)
    showRows(plan)
    reveal(find('.reading'), 6)
    reveal(find('.description'), 6)
  }

  function showRows(items) {
    const visible = moved || items.length <= 4 ? items : items.slice(0, 3)
    const remaining = items.slice(visible.length)
    const group = { title: remaining.length + ' more items', icon: 'list', mb: total(remaining) }
    const display = remaining.length ? [...visible, group] : visible
    rows.replaceChildren()
    display.forEach((item, index) => {
      const row = document.createElement(moved ? 'div' : 'button')
      row.className = 'item'
      row.innerHTML = icon(moved ? 'tick' : item.icon) + '<span>' + item.title + '</span>' +
        '<meter aria-hidden="true" min="0" max="' + total(items) + '" value="' + item.mb + '"></meter>' +
        '<b>' + size(item.mb) + '</b>'
      if (!moved) {
        row.type = 'button'
        row.setAttribute('aria-haspopup', 'dialog')
        row.addEventListener('click', () => openReview(null, item === group ? remaining[0] : item))
      }
      reveal(row, 6, index * 36)
      rows.append(row)
    })
  }

  function move(items) {
    if (sheet.open) sheet.close()
    moved = items
    app.classList.add('receipt')
    find('.levels').hidden = true
    find('.scope').hidden = true
    find('.description h3').textContent = 'Moved to Trash'
    const receipt = count(items) + ' · ' + size(total(items))
    find('.description p').textContent = receipt
    find('.items-head h3').textContent = 'Cleanup report'
    primary.querySelector('use').setAttribute('href', '#reset')
    primary.querySelector('span').textContent = 'Undo'
    review.hidden = true
    find('.hint').textContent = 'Items still use space until you empty Trash.'
    find('.app [role=status]').textContent = 'Moved to Trash in the demo. ' + receipt + '. Undo available.'
    if (!reduceMotion.matches && !navigator.connection?.saveData) {
      // These short clips use the app's Metal shader. The receipt and Undo never wait for playback.
      effect.src = '/' + level.name.toLowerCase() + '-run.mp4'
      effect.play().catch(() => app.classList.remove('playing'))
    }
    showRows(items)
    reveal(find('.description'))
    primary.focus({ preventScroll: true })
    const bounds = find('.console').getBoundingClientRect()
    if (bounds.top < 0 || bounds.bottom > innerHeight) find('.toolbar').scrollIntoView()
  }

  function openReview(section, focusItem) {
    kind = section
    candidates = kind ? storage[kind].items : plan
    selected = []
    compared = false
    if (kind) find('#' + kind).checked = true
    showChoices(false)
    if (!sheet.open) {
      sheet.showModal()
      const target = focusItem ? choices.querySelectorAll('input')[candidates.indexOf(focusItem)] : find('#review-title')
      target.focus()
    }
  }

  function showChoices(confirm) {
    confirming = confirm
    find('.kinds').hidden = !kind || confirm
    const title = confirm ? 'Move ' + count(selected) + ' to Trash?' : kind ? 'Mac storage' : 'Review ' + level.name
    find('#review-title').textContent = title
    const reviewHint = kind ? storage[kind].hint : 'Choose what to move. MUTX rechecks each item and skips anything busy, protected or changed.'
    const warning = kind ? storage[kind].warning : 'You can undo this move while these items are still in Trash.'
    find('#guidance').textContent = confirm ? warning : compared ? 'Contents match. You can move the copy in Downloads. The file in Movies stays in place.' : reviewHint
    const compare = kind === 'copies' && !compared
    cancel.textContent = confirm ? 'Back' : kind ? 'Done' : 'Cancel'
    submit.hidden = kind === 'tools'
    submit.textContent = confirm ? 'Move to Trash' : compare ? 'Compare' : kind ? 'Review selection…' : 'Nuke…'
    choices.replaceChildren()
    const items = confirm ? selected : candidates
    items.forEach((item, index) => {
      const selectable = !confirm && !item.keep && !compare
      const row = document.createElement(selectable ? 'label' : 'div')
      row.className = 'choice'
      row.innerHTML = '<span><b>' + item.title + '</b><code>' + item.path.replaceAll('/', '/<wbr>') + '</code>' +
        (item.detail && !confirm ? '<span>' + item.detail + '</span>' : '') + '</span><b>' + size(item.mb) + '</b>'
      if (selectable) {
        const input = document.createElement('input')
        input.type = 'checkbox'
        input.name = 'choice'
        input.value = index
        input.checked = selected.includes(item)
        row.prepend(input)
      }
      choices.append(row)
    })
    updateSelection()
    if (confirm) find('#review-title').focus()
  }

  function updateSelection() {
    const compare = kind === 'copies' && !compared
    submit.disabled = selected.length === 0 && !compare
    find('.sheet-foot [role=status]').textContent = (kind === 'tools' || compare) ? '' :
      selected.length + ' selected · ' + size(total(selected))
  }

  effect.addEventListener('playing', () => {
    if (moved && !reduceMotion.matches) app.classList.add('playing')
  })
  effect.addEventListener('ended', () => app.classList.remove('playing'))
  reduceMotion.addEventListener('change', () => {
    effect.pause()
    app.classList.remove('playing')
  })
  choices.addEventListener('change', () => {
    selected = Array.from(choices.querySelectorAll('input:checked'), input => candidates[input.value])
    updateSelection()
  })
  cancel.addEventListener('click', () => {
    if (confirming) showChoices(false)
    else sheet.close()
  })
  submit.addEventListener('click', () => {
    if (kind === 'copies' && !compared) {
      compared = true
      showChoices(false)
      choices.querySelector('input').focus()
    } else if (selected.length) {
      if (confirming) move(selected)
      else showChoices(true)
    }
  })
  find('.kinds').addEventListener('change', event => openReview(event.target.value))
  find('.storage').addEventListener('click', () => openReview('files'))
  review.addEventListener('click', () => openReview(null))
  primary.addEventListener('click', () => {
    if (moved) showPlan(level.name.toLowerCase(), true)
    else if (level === levels.sweep) move(plan)
    else openReview(null)
  })
  find('.levels').addEventListener('change', event => showPlan(event.target.value))
  find('.reset').addEventListener('click', () => showPlan('sweep'))
  screen.addEventListener('change', screenshot)
  showPlan('sweep')
  document.querySelector('.preview').remove()
  document.querySelector('.try span').textContent = 'Try the demo'
  app.hidden = false
}

const app = document.querySelector('.demo')
if (app.querySelector('canvas').getContext('2d') && app.querySelector('dialog').showModal) cleanupDemo(app)
if ('IntersectionObserver' in window) {
  horizon()
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue
      observer.unobserve(entry.target)
      const index = entry.target.matches('.stats div') ? [...entry.target.parentElement.children].indexOf(entry.target) : 0
      reveal(entry.target, 20, index * 70)
    }
  })
  document.querySelectorAll('.app, .options, .speed-head, .stats div, .guide').forEach(element => observer.observe(element))
}
