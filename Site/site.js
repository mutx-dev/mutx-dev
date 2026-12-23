import { buildDisk, buildFrame, levels, FREE } from './disk.js'
import { createRenderer, rest } from './cube.js'

const find = selector => document.querySelector(selector)
const still = matchMedia('(prefers-reduced-motion: reduce)')
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x))
const mix = (a, b, t) => a + (b - a) * t
const ease = t => t * t * t * (t * (t * 6 - 15) + 10)
// 0 before a, 1 after b, smooth between.
const ramp = (x, a, b) => ease(clamp((x - a) / (b - a)))
const linear = (x, a, b) => clamp((x - a) / (b - a))
const gb = n => (n >= 100 && Math.abs(n - Math.round(n)) < .15 && n > 400 ? Math.round(n) : n.toFixed(1)) + ' GB'

const story = find('.story')
const stage = find('.stage')
const stillImage = find('.still')

/* ---- The story: a pose for every scroll position. u is 0 at the hero, then 1 to 4 for each step. ---- */

function track(u, ...stops) {
  let value = stops[0][1]
  for (let i = 1; i < stops.length; i++) value = mix(value, stops[i][1], ramp(u, stops[i - 1][0], stops[i][0]))
  return value
}

function storyPose(u) {
  const blast = .5 * linear(u, 2.4, 3) + .5 * linear(u, 3.05, 3.7)
  return {
    out1: linear(u, .3, .95),
    out2: linear(u, 1.3, 1.95),
    gone1: blast, gone2: blast, trash2: blast, trash3: blast,
    lit1: 1,
    lit2: 1 - ramp(u, .2, .6) + ramp(u, 1.1, 1.5),
    lit3: 1 - ramp(u, .2, .6) + ramp(u, 2, 2.35),
    shock: .07 * ramp(u, 2.42, 2.65) * (1 - ramp(u, 3.6, 3.95)),
    settle: linear(u, 3.2, 3.85),
    yaw: track(u, [0, rest.yaw], [1, -.74], [2, -.6], [3, -.66], [3.9, 0]),
    pitch: track(u, [0, rest.pitch], [1, .3], [2, .32], [3, .34], [3.9, .05]),
    zoom: track(u, [0, 1], [1, .92], [2, .92], [3, .7], [3.9, 1])
  }
}

/* ---- The Nuke button: tracks of [time, value] over the same pose. ---- */

const sample = (stops, t) => {
  if (t <= stops[0][0]) return stops[0][1]
  for (let i = 1; i < stops.length; i++) {
    const [[a, from], [b, to, curve = ease]] = [stops[i - 1], stops[i]]
    if (t < b) return mix(from, to, curve((t - a) / (b - a)))
  }
  return stops.at(-1)[1]
}
const flat = t => t
const front = { yaw: -.66, pitch: .33 }

// Each returns { tracks, length, count }: count is when the free space counter runs.
function nukeTracks(level, from) {
  // Rebuild the block first if the story has already taken it apart.
  const apart = from.out1 + from.gone1 + from.trash3 + from.settle > .001
  const a = apart ? .8 : 0
  const to = (key, ...stops) => [[0, from[key]], [a || .001, key.startsWith('lit') ? 1 : 0], ...stops]
  const b = a + (level === 1 ? .5 : .62)
  const gone = [[b, 0], [b + 1.7, 1, flat]]
  const held = [[b, 0], [b + .85, .5, flat]]
  const tracks = {
    out1: to('out1', [a + .6, 1, flat]),
    out2: to('out2', ...(level > 1 ? [[a + .1, 0], [a + .7, 1, flat]] : [])),
    gone1: to('gone1', ...gone),
    gone2: to('gone2', ...(level > 1 ? gone : [])),
    trash2: to('trash2', ...(level > 1 ? held : [])),
    trash3: to('trash3', ...(level > 2 ? held : [])),
    settle: to('settle'),
    shock: to('shock', [b, 0], [b + .18, level === 3 ? .1 : .035], [b + 1.3, level === 3 ? .02 : 0]),
    lit1: to('lit1'), lit2: to('lit2'), lit3: to('lit3'),
    yaw: [[0, from.yaw], [a || .7, front.yaw]],
    pitch: [[0, from.pitch], [a || .7, front.pitch]],
    zoom: [[0, from.zoom], [a + .7, level === 3 ? .7 : .92]]
  }
  return { tracks, length: b + 1.75, count: [b, b + 1.1] }
}
const hold = from => Object.fromEntries(Object.entries(from).map(([key, value]) => [key, [[0, value]]]))

function emptyTracks(level, from) {
  const tracks = { ...hold(from), trash2: [[0, from.trash2], [.9, level > 1 ? 1 : 0, flat]], trash3: [[0, from.trash3], [.9, level > 2 ? 1 : 0, flat]] }
  if (level > 2) Object.assign(tracks, {
    settle: [[.45, 0], [1.75, 1, flat]],
    shock: [[0, from.shock], [.6, .1], [1.2, .1], [1.9, 0]],
    zoom: [[0, from.zoom], [1.9, 1]]
  })
  return { tracks, length: level > 2 ? 1.9 : .9, count: [.1, .9] }
}
const undoTracks = from => ({
  tracks: { ...hold(from), trash2: [[0, from.trash2], [.85, 0, flat]], trash3: [[0, from.trash3], [.85, 0, flat]], out2: [[.6, from.out2], [1.15, 0, flat]], shock: [[0, from.shock], [.9, 0]], zoom: [[0, from.zoom], [1.1, .95]] },
  length: 1.15, count: [0, .1]
})
function resetTracks(from) {
  const calm = { out1: 0, out2: 0, gone1: 0, gone2: 0, trash2: 0, trash3: 0, settle: 0, shock: 0 }
  const tracks = hold(from)
  for (const key in calm) tracks[key] = [[0, from[key]], [1, calm[key]]]
  tracks.zoom = [[0, from.zoom], [1, 1]]
  return { tracks, length: 1, count: [0, .8] }
}

/* ---- Layout: read the boxes CSS lays out, only when the size changes. ---- */

const steps = [...document.querySelectorAll('.step')]
let layout
function measure() {
  const square = el => ({ x: el.offsetLeft + el.offsetWidth / 2, y: el.offsetTop + el.offsetHeight / 2, side: el.offsetWidth })
  const room = find('.room')
  const roomTop = parseFloat(getComputedStyle(room).top)
  const side = room.offsetWidth / .527
  const view = find('.view canvas')
  layout = {
    width: view.offsetWidth, height: view.offsetHeight, screen: stage.offsetHeight,
    hero: square(stillImage),
    spot: square(find('.spot')),
    room: { x: room.offsetLeft + room.offsetWidth / 2, y: roomTop + room.offsetHeight / 2 + side * .0066, side },
    top: story.getBoundingClientRect().top + scrollY,
    // Where each step's text comes to rest under the stage.
    stops: steps.map(step => step.offsetTop + parseFloat(getComputedStyle(step).paddingTop) - parseFloat(getComputedStyle(step.firstElementChild).top))
  }
}
function scrollProgress() {
  const y = scrollY - layout.top
  const H = layout.screen
  let u = 0
  layout.stops.forEach((stop, i) => { u += linear(y, Math.max(0, stop - H * .86), stop + H * (i === 3 ? .12 : i === 2 ? .3 : .06)) })
  return u
}
function place(u) {
  const { hero, spot, room } = layout
  const a = ramp(u, 0, .9), b = ramp(u, 3.25, 3.9)
  const at = key => mix(mix(hero[key], spot[key], a), room[key], b)
  return { width: layout.width, height: layout.height, x: at('x'), y: at('y'), side: at('side') }
}

/* ---- One loop. It draws while something moves and stops when nothing does. ---- */

const dock = find('.dock')
const pick = find('.pick')
const result = find('.result')
const message = result.querySelector('p')
const freeLabel = find('.free')
let renderer = null
let visible = true
let u = 0
let frame = 0
let last = 0
let demo = null       // { tracks, length, count, start, free: [from, to], at }
let back = null       // { from, start } while returning to the story
let turn = 0, spin = 0, held = false
let sharp = Math.min(devicePixelRatio || 1, 2)
let slow = 0
let shown = { ...rest }
let free = FREE

function wake() {
  if (!frame && visible && !document.hidden && layout) { last = 0; frame = requestAnimationFrame(tick) }
}

function tick(now) {
  frame = 0
  const dt = last ? Math.min(.05, (now - last) / 1000) : 1 / 120
  // A phone that cannot keep up gets fewer pixels instead of fewer frames.
  if (last && renderer && now - last > 24) slow++; else slow = Math.max(0, slow - .5)
  if (slow > 24 && sharp > 1) { sharp = Math.max(1, sharp - .5); slow = 0 }
  last = now

  const goal = still.matches ? Math.round(scrollProgress()) : scrollProgress()
  let busy = false
  if (still.matches || Math.abs(goal - u) < .0004) u = goal
  else { u += (goal - u) * (1 - Math.exp(-dt / .055)); busy = true }

  if (!held && spin) {
    turn += spin * dt
    spin *= Math.exp(-dt / .32)
    if (Math.abs(spin) < .01) spin = 0
    else busy = true
  }

  const pose = storyPose(u)
  if (demo) {
    if (Math.abs(scrollY - demo.at) > layout.screen * .35) release(now)
    else {
      const t = still.matches ? demo.length : (now - demo.start) / 1000
      for (const key in demo.tracks) pose[key] = sample(demo.tracks[key], t)
      free = mix(...demo.free, 1 - (1 - linear(t, ...demo.count)) ** 3)
      showFree()
      if (t < demo.length) busy = true
    }
  }
  if (!demo) {
    free = FREE + total(3) * linear(u, 3.02, 3.6)
    showFree()
  }
  if (back) {
    const t = still.matches ? 1 : (now - back.start) / 650
    if (t >= 1) back = null
    else { for (const key in pose) pose[key] = mix(back.from[key], pose[key], ease(t)); busy = true }
  }
  shown = pose

  if (renderer) {
    const facing = demo ? 1 : 1 - ramp(u, 3.2, 3.8)
    renderer.draw({ ...pose, yaw: pose.yaw + turn * facing }, place(u), sharp)
    if (!story.classList.contains('live')) story.classList.add('live')
  } else {
    // Without WebGL the stills stand in for the story.
    const wanted = pose.settle > .5 || pose.trash3 > .4 ? 'disk-free.webp' : ''
    if (wanted !== (stillImage.dataset.now || '')) {
      stillImage.dataset.now = wanted
      if (wanted) { stillImage.srcset = ''; stillImage.src = wanted } else { stillImage.srcset = 'disk-900.webp 900w, disk-1500.webp 1500w' }
    }
  }
  follow()
  if (busy) frame = requestAnimationFrame(tick)
  else last = 0
}

/* ---- Dock ---- */

let chosen = false
let lastFree = ''
const picked = () => Number(pick.elements.level.value)
const showFree = () => { const text = gb(free); if (text !== lastFree) freeLabel.textContent = lastFree = text }
const total = level => levels[level - 1].gone + levels[level - 1].trash
const showPick = () => { pick.querySelector('.nuke span').textContent = gb(total(picked())) }

// Until someone picks a level, the dock follows the story.
function follow() {
  if (chosen || demo) return
  const level = clamp(Math.round(u), 1, 3)
  if (level !== picked()) { pick.elements.level.value = level; showPick() }
}
function say(text, ...buttons) {
  pick.hidden = true
  result.hidden = false
  message.textContent = text
  for (const name of ['undo', 'empty', 'again']) result.querySelector('.' + name).hidden = !buttons.includes(name)
}
function play(make, level, to) {
  demo = { ...make, level, start: performance.now(), at: scrollY, free: [free, to] }
  back = null
  wake()
}
function release(now) {
  back = { from: shown, start: now }
  demo = null
  pick.hidden = false
  result.hidden = true
}
pick.addEventListener('change', () => { chosen = true; showPick() })
pick.addEventListener('submit', event => {
  event.preventDefault()
  const level = picked(), { gone, trash } = levels[level - 1]
  free = FREE
  play(nukeTracks(level, shown), level, FREE + gone)
  say(gb(gone) + ' freed.' + (trash ? ' ' + gb(trash) + ' in Trash.' : ''), ...(trash ? ['undo', 'empty'] : ['again']))
  result.querySelector(trash ? '.empty' : '.again').focus({ preventScroll: true })
})
result.addEventListener('click', event => {
  if (!demo || event.target.localName !== 'button') return
  const { level } = demo, { gone, trash } = levels[level - 1]
  if (event.target.className === 'empty') {
    play(emptyTracks(level, shown), level, FREE + gone + trash)
    say(gb(gone + trash) + ' freed.', 'again')
  } else if (event.target.className === 'undo') {
    play(undoTracks(shown), level, FREE + gone)
    say(gb(trash) + ' put back.', 'again')
  } else {
    play(resetTracks(shown), level, FREE)
    const { start, length } = demo
    setTimeout(() => { if (demo?.start === start) { release(performance.now()); wake() } }, still.matches ? 0 : length * 1000)
    pick.hidden = false
    result.hidden = true
    pick.querySelector('.nuke').focus({ preventScroll: true })
    return
  }
  result.querySelector('.again').focus({ preventScroll: true })
})

/* ---- Turning the block. Vertical touches still scroll the page (touch-action: pan-y). ---- */

let grabbed = null
story.addEventListener('pointerdown', event => {
  if (event.button || !renderer || event.target.closest('a, button, .dock')) return
  grabbed = { id: event.pointerId, x: event.clientX, time: event.timeStamp }
  spin = 0
})
addEventListener('pointermove', event => {
  if (grabbed?.id !== event.pointerId) return
  const dx = event.clientX - grabbed.x
  const dt = Math.max(1, event.timeStamp - grabbed.time) / 1000
  if (!held && Math.abs(dx) < 4) return
  if (!held) story.classList.add('held')
  held = true
  const angle = dx / Math.min(innerWidth, 900) * 2.8
  turn += angle
  spin = mix(spin, clamp(angle / dt, -6, 6), .5)
  grabbed = { id: event.pointerId, x: event.clientX, time: event.timeStamp }
  wake()
})
const drop = event => {
  if (grabbed?.id !== event.pointerId) return
  if (still.matches || event.timeStamp - grabbed.time > 80) spin = 0
  grabbed = null
  held = false
  story.classList.remove('held')
  wake()
}
addEventListener('pointerup', drop)
addEventListener('pointercancel', drop)

/* ---- Start ---- */

measure()
u = scrollProgress()
dock.hidden = false
showPick()
wake()
addEventListener('scroll', wake, { passive: true })
document.addEventListener('visibilitychange', wake)
addEventListener('pageshow', wake)
still.addEventListener('change', wake)
new ResizeObserver(() => { measure(); wake() }).observe(story)
new ResizeObserver(() => { measure(); wake() }).observe(find('.view canvas'))
new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; wake() }).observe(story)

async function start() {
  const canvas = find('.view canvas')
  try { renderer = await createRenderer(canvas, [...buildDisk(), ...buildFrame()]) } catch { renderer = null }
  wake()
}
find('.view canvas').addEventListener('webglcontextlost', event => {
  event.preventDefault()
  renderer = null
  story.classList.remove('live')
  wake()
})
find('.view canvas').addEventListener('webglcontextrestored', start)
start()

/* ---- 48 worktrees, in the time it really took ---- */

const lanes = [...document.querySelectorAll('.lane')]
for (const lane of lanes) for (let i = 0; i < 48; i++) lane.querySelector('.cubes').append(document.createElement('i'))
const run = find('.run')
if (Element.prototype.animate) {
  run.hidden = false
  run.addEventListener('click', () => {
    run.disabled = true
    const start = performance.now()
    const clocks = lanes.map(lane => ({ label: lane.querySelector('span'), time: Number(lane.dataset.seconds) }))
    for (const lane of lanes) {
      const time = Number(lane.dataset.seconds) * 1000
      lane.querySelectorAll('i').forEach((cube, i) => {
        cube.animate([{ opacity: 1, transform: 'none' }, { opacity: 0, transform: still.matches ? 'none' : 'translateY(-45%) scale(.5)' }],
          { duration: 180, delay: Math.max(0, time * (i + 1) / 48 - 180), easing: 'ease-in', fill: 'forwards' })
      })
    }
    const count = now => {
      const t = Math.max(0, now - start) / 1000
      for (const clock of clocks) clock.label.textContent = Math.min(t, clock.time).toFixed(1) + ' s'
      if (t < 10.9) return requestAnimationFrame(count)
      setTimeout(() => {
        lanes.forEach(lane => lane.querySelectorAll('i').forEach(cube => cube.getAnimations().forEach(a => a.cancel())))
        run.disabled = false
      }, 900)
    }
    requestAnimationFrame(count)
  })
}

/* ---- Copy ---- */

const install = find('.install')
const copy = install.querySelector('button')
if (navigator.clipboard) {
  copy.hidden = false
  let timer
  copy.addEventListener('click', async () => {
    const command = find('#brew')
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
