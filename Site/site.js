import { buildDisk, buildFrame, levels, FREE } from './disk.js'
import { createRenderer, rest } from './cube.js'
import { nuke, empty, undo, arrival, travel, whole, full, sample, ease } from './nuke.js'
import { createTags } from './tags.js'

const find = selector => document.querySelector(selector)
const still = matchMedia('(prefers-reduced-motion: reduce)')
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x))
const mix = (a, b, t) => a + (b - a) * t
// 0 before a, 1 after b, smooth between.
const ramp = (x, a, b) => ease(clamp((x - a) / (b - a)))
const linear = (x, a, b) => clamp((x - a) / (b - a))
// The same angle, no more than half a turn away.
const wrap = angle => angle - 2 * Math.PI * Math.round(angle / 2 / Math.PI)
const gb = n => (n >= 100 && Math.abs(n - Math.round(n)) < .15 && n > 400 ? Math.round(n) : n.toFixed(1)) + '\u00a0GB'

const story = find('.story')
const stage = find('.still-rail .stage')
const stillImage = find('.still')
const canvas = find('.view canvas')

/* ---- The story: a pose for every scroll position. s counts screens scrolled, u counts acts: 0 is the hero, 1 to 3
   are the levels and 4 is the room that is left. ---- */

const acts = [[.06, .72], [1.12, 1.6], [2.02, 2.6], [3.0, 3.78]]
const progress = s => acts.reduce((u, [from, to]) => u + linear(s, from, to), 0)
// Where each act is read, for reduced motion and for placing labels.
const held = [0, .9, 1.8, 2.8, 4]
// When each act's words come and go. One set is always on its way in as the last one leaves.
const words = [[.42, .54, 1.14, 1.23], [1.22, 1.33, 2.05, 2.14], [2.13, 2.24, 3.02, 3.14], [3.24, 3.46, 9, 10]]
// The labels wait for the cubes they name to arrive.
const named = [[.56, .8, 1.12, 1.22], [1.42, 1.64, 2.03, 2.13], [2.4, 2.64, 3, 3.08]]

function track(x, ...stops) {
  let value = stops[0][1]
  for (let i = 1; i < stops.length; i++) value = mix(value, stops[i][1], ramp(x, stops[i - 1][0], stops[i][0]))
  return value
}

function storyPose(s) {
  const u = progress(s)
  const blast = .5 * linear(u, 2.1, 2.95) + .5 * linear(u, 3.02, 3.5)
  return {
    ...rest,
    out1: linear(u, .25, .95) * (1 - linear(u, 3.6, 3.9)),
    out2: linear(u, 1.2, 1.95) * (1 - linear(u, 3.6, 3.9)),
    gone1: blast, gone2: blast, trash2: blast, trash3: blast,
    lit2: 1 - ramp(u, .2, .6) + ramp(u, 1.1, 1.5),
    lit3: 1 - ramp(u, .2, .6) + ramp(u, 2, 2.3),
    settle: linear(u, 3.16, 3.94),
    // Between the turns the block keeps drifting a little, so no stretch of the scroll is still.
    yaw: track(s, [0, rest.yaw], [.72, -.73], [1.12, -.78], [1.6, -.6], [2.02, -.55], [2.6, -.66], [3, -.71], [3.7, 0]),
    pitch: track(s, [0, rest.pitch], [.72, .31], [1.6, .33], [2.6, .32], [3, .3], [3.75, .05]),
    zoom: track(s, [0, 1], [.72, .84], [1.6, .82], [2.02, .84], [2.6, .66], [3, .69], [3.75, 1]),
    aim: track(s, [2.1, 0], [2.6, 1.7], [3, 1.7], [3.6, 0]),
    glass: 1 - ramp(u, .15, .45) + ramp(u, 3.75, 4)
  }
}

/* ---- Layout: read the boxes CSS lays out, only when the size changes. ---- */

const dock = find('.dock')
const pick = find('.pick')
const result = find('.result')
const bar = find('.going')
const note = find('.note')
const freeLabel = find('.free')
const texts = [...document.querySelectorAll('.text')]
const room = find('.room')
const after = find('.after')
const tagList = find('.tags')
const cubes = buildDisk()
const tags = createTags(tagList, cubes)

let layout
let placed = null     // the turn the labels were laid out for
function measure() {
  const square = el => ({ x: el.offsetLeft + el.offsetWidth / 2, y: el.offsetTop + el.offsetHeight / 2, side: el.offsetWidth })
  const side = room.offsetWidth / .535
  layout = {
    width: canvas.offsetWidth, height: canvas.offsetHeight, screen: stage.offsetHeight,
    hero: square(stillImage),
    spot: square(find('.spot')),
    room: { x: room.offsetLeft + room.offsetWidth / 2, y: room.offsetTop + room.offsetHeight / 2 + side * .0075, side },
    top: story.getBoundingClientRect().top + scrollY
  }
  placed = null
  laid = 0
}
const scrolled = () => clamp((scrollY - layout.top) / layout.screen, 0, 4)
function place(s) {
  const { hero, spot, room } = layout
  // In the room the empty case fills the screen. A block that is playing there needs more air around it.
  const a = ramp(s, 0, .66), b = renderer ? ramp(s, 3.05, 3.75) : 0
  const end = { ...room, side: mix(room.side, spot.side, airy) }
  const at = key => mix(mix(hero[key], spot[key], a), end[key], b)
  return { width: layout.width, height: layout.height, x: at('x'), y: at('y'), side: at('side') }
}

// One act each time, so that no frame has to wait for all three.
let laid = 0
function layTags() {
  const wide = texts[0].offsetWidth < layout.width * .6
  const box = el => ({ left: el.offsetLeft - 10, top: el.offsetTop - 10, right: el.offsetLeft + el.offsetWidth + 10, bottom: el.offsetTop + el.offsetHeight + 10 })
  const keep = texts.map(text => {
    const area = box(text)
    // On a wide screen only the words themselves are in the way, not the whole column.
    if (wide) area.right = text.offsetLeft + Math.max(...[...text.querySelectorAll('b, p')].map(el => el.offsetWidth)) + 24
    return area
  })
  const base = layout.screen - dock.offsetHeight - (layout.width < 900 ? 10 : 28)
  keep.push({ left: dock.offsetLeft - 12, right: dock.offsetLeft + dock.offsetWidth + 12, top: base - 12, bottom: base + 200 })
  const looks = [[.62, .92, 1.2], [1.47, 1.8, 2.11], [2.46, 2.8, 3.06]][laid].map(at => {
    const pose = storyPose(at)
    return [{ ...pose, yaw: pose.yaw + turn }, place(at)]
  })
  const edge = wide ? 24 : 12
  tags.arrange(++laid, looks, { left: edge, right: layout.width - edge, top: wide ? 24 : 14, bottom: layout.screen - edge }, keep)
  if (laid === 3) { placed = turn; laid = 0 }
}

/* ---- One loop. It draws while something moves and stops when nothing does. ---- */

let renderer = null
let visible = true
let s = 0
let frame = 0
let last = 0
let demo = null       // what the dock plays: { tracks or pose, length, count, free: [from, to], at, time }
let back = null       // { from, change, free, time } while returning to the story
let emptied = false   // the story has been to the room, so the way back up is a refill
let airy = 0
let turn = 0, spin = 0, dragging = false
const lean = { x: 0, y: 0, toX: 0, toY: 0 } // the block leans after the pointer
let sharp = Math.min(devicePixelRatio || 1, 2)
let slow = 0
let shown = { ...rest }
let free = FREE

function wake() {
  if (!frame && visible && !document.hidden && layout) { last = 0; frame = requestAnimationFrame(tick) }
}

function tick(now) {
  frame = 0
  const passed = last ? (now - last) / 1000 : 1 / 120
  const dt = Math.min(.05, passed)
  // A phone that cannot keep up gets fewer pixels instead of fewer frames.
  if (last && renderer && now - last > 24) slow++; else slow = Math.max(0, slow - .5)
  if (slow > 24 && sharp > 1) { sharp = Math.max(1, sharp - .5); slow = 0 }
  last = now

  const goal = still.matches ? held[Math.round(progress(scrolled()))] : scrolled()
  let busy = false
  if (still.matches || Math.abs(goal - s) < .0004) s = goal
  else { s += (goal - s) * (1 - Math.exp(-dt / .055)); busy = true }

  if (!dragging && spin) {
    turn += spin * dt
    spin *= Math.exp(-dt / .32)
    if (Math.abs(spin) < .01) spin = 0
    else busy = true
  }
  for (const [at, to] of [['x', 'toX'], ['y', 'toY']]) {
    if (Math.abs(lean[to] - lean[at]) < .002) lean[at] = lean[to]
    else { lean[at] += (lean[to] - lean[at]) * (1 - Math.exp(-dt / .16)); busy = true }
  }

  // The block shows the same face after a full turn, so this is never seen.
  if (!dragging && Math.abs(turn) > Math.PI) turn = wrap(turn)
  // In the room the block faces you: it gives way to a drag and swings back.
  if (!demo && !dragging && turn && progress(s) > 3.05) {
    turn *= Math.exp(-dt / .2)
    if (Math.abs(turn) < .002) turn = 0
    busy = true
  }
  const airyTo = demo && !demo.loading ? 1 : 0
  if (airy !== airyTo) {
    airy = still.matches || Math.abs(airyTo - airy) < .002 ? airyTo : airy + (airyTo - airy) * (1 - Math.exp(-dt / .15))
    busy = true
  }

  const since = thing => { const step = thing.seen === undefined ? 0 : now - thing.seen; thing.seen = now; return Math.max(0, step) / 1000 }
  let pose = told()
  if (demo) {
    if (Math.abs(scrollY - demo.at) > layout.screen * (demo.loading ? .12 : .3)) leave()
    else {
      // Whatever waits for this one makes it hurry.
      demo.time = still.matches ? demo.length : demo.time + since(demo) * (demo.hurry ? 2.5 : 1)
      pose = posed(demo, demo.time, pose)
      if (demo.count) {
        const landed = linear(demo.time, ...demo.count)
        free = mix(...demo.free, landed * (1.6 - .6 * landed))
        if (demo.done) fill(linear(demo.time, 0, demo.count[1]))
        if (landed === 1 && !demo.landed) land()
      }
      if (demo.time < demo.length) busy = true
      else if (demo.loading) demo = null
      else if (demo.next) { shown = pose; demo.next() }
    }
  }
  if (!demo && !back) {
    // However fast the page is thrown, the counter runs instead of jumping.
    const to = storyFree()
    if (still.matches || Math.abs(to - free) < .05) free = to
    else { free += (to - free) * (1 - Math.exp(-passed / .1)); busy = true }
  }
  if (back) {
    const { from, change } = back
    back.time = still.matches ? change.length : back.time + since(back)
    if (back.time < change.length) {
      pose = change.pose(from(back.time), pose, back.time)
      free = mix(back.free, storyFree(), ease(back.time / change.length))
      busy = true
    } else back = null
  }
  showFree()
  shown = pose

  const view = place(s)
  if (renderer) {
    const seen = { ...pose, yaw: pose.yaw + turn + lean.x * .05, pitch: pose.pitch - lean.y * .025 }
    renderer.draw(seen, view, sharp)
    if (!story.classList.contains('live')) story.classList.add('live')
    if (!dragging && !spin && !demo && !back && placed !== turn && progress(s) < 3.05) { layTags(); busy = true }
    const away = dragging || !!spin || !!demo || !!back || placed !== turn
    tagList.classList.toggle('away', away)
    if (!demo) tags.draw(seen, view, act => {
      const [from, full, until, gone] = named[act - 1]
      return linear(s, from, full) * (1 - linear(s, until, gone))
    })
  } else {
    // Without WebGL the stills stand in for the story, in the same place.
    const { hero } = layout
    stillImage.style.transform = `translate(${view.x - hero.x}px, ${view.y - hero.y}px) scale(${view.side / hero.side})`
    const wanted = pose.settle > .5 || pose.trash3 > .4 ? 'disk-free.webp' : ''
    if (wanted !== (stillImage.dataset.now || '')) {
      stillImage.dataset.now = wanted
      if (wanted) { stillImage.srcset = ''; stillImage.src = wanted } else { stillImage.srcset = 'disk-900.webp 900w, disk-1500.webp 1500w' }
    }
  }
  speak()
  follow()
  if (!busy) last = 0
  else if (!frame) frame = requestAnimationFrame(tick)
}

// The story's own picture. It pulls the block apart as you scroll down. Once the room has been reached, scrolling back
// up leaves it empty until the last act returns, and then the cubes grow back.
function told() {
  const u = progress(s)
  if (u >= 3.6) emptied = !still.matches
  else if (emptied && (u < 3.1 || still.matches)) {
    emptied = false
    if (!demo) leave()
  }
  const pose = storyPose(s)
  if (emptied) pose.gone1 = pose.gone2 = pose.trash2 = pose.trash3 = 1
  return pose
}
const storyFree = () => FREE + total(3) * (emptied ? 1 : linear(progress(s), 3.04, 3.6))
const posed = ({ pose, tracks }, t, base) => {
  if (pose) return pose(t)
  const seen = { ...base }
  for (const key in tracks) seen[key] = sample(tracks[key], t)
  return seen
}
// The picture as it goes on from here, so that nothing stops dead when something else takes over.
function going() {
  const now = shown
  if (!demo || demo.loading) return () => now
  const { time } = demo, playing = demo
  return t => posed(playing, time + t, now)
}

// The words of each act, tied to the scroll.
const spoken = []
function speak() {
  [...texts, room, after].forEach((el, i) => {
    const [from, full, until, gone] = words[Math.min(i, 3)], late = i === 4 ? .12 : 0
    const enter = still.matches ? 1 : linear(s, from + late, full + late), leave = linear(s, until, gone)
    const shown = s < from + late || (demo && i > 2 && !demo.loading) ? 0 : enter * (1 - leave)
    const shift = Math.round(((1 - enter) ** 2 * 30 - leave ** 2 * 30) * 10) / 10
    const state = shown + ' ' + shift
    if (spoken[i] === state) return
    spoken[i] = state
    el.style.opacity = shown
    el.style.transform = `translate3d(0, ${shift}px, 0)`
  })
}

/* ---- Dock ---- */

let chosen = false
let lastFree = ''
const picked = () => Number(pick.elements.level.value)
const showFree = () => { const text = gb(free); if (text !== lastFree) freeLabel.textContent = lastFree = text }
const total = level => levels[level - 1].gone + levels[level - 1].trash
const showPick = () => { pick.querySelector('.nuke span').textContent = gb(total(picked())) }

/* The dock shows one of three things: the levels, what is running, or what to do next. */
const sampleNote = note.innerHTML
let panel = 'pick'
let focused = false   // the keyboard was in the dock when its buttons went away
function show(next, text = '', trash = false) {
  if (next !== panel) {
    focused = focused || dock.contains(document.activeElement)
    panel = next
    pick.hidden = next !== 'pick'
    bar.hidden = next !== 'run'
    result.hidden = next !== 'done'
  }
  if (next === 'run') {
    for (const line of bar.children) line.textContent = text
    fill(0)
  } else if (next === 'done') {
    note.innerText = text
    for (const name of ['undo', 'empty']) result.querySelector('.' + name).hidden = !trash
    result.querySelector('.again').hidden = trash
  }
  if (next === 'pick') note.innerHTML = sampleNote
  if (focused && next !== 'run') {
    focused = false
    dock.querySelector(next === 'pick' ? '.nuke' : trash ? '.empty' : '.again').focus({ preventScroll: true })
  }
}
const fill = amount => { bar.lastElementChild.style.clipPath = `inset(0 ${100 - amount * 100}% 0 0)` }

// The number, the words and the buttons land with the last cube.
function land() {
  demo.landed = true
  if (demo.free[0] < demo.free[1] && !still.matches) freeLabel.animate?.([{ transform: 'translateY(-6px)' }, { transform: 'none' }], { duration: 420, easing: 'cubic-bezier(.2, .9, .3, 1)' })
  if (demo.done && !demo.next) show('done', ...demo.done)
}

// Until someone picks a level, the dock follows the story. In the room there is nothing left to clear.
function follow() {
  if (demo) return
  const u = progress(s)
  const cleared = emptied || u > 3.5
  if (cleared !== (panel === 'done')) cleared ? show('done', gb(total(3)) + ' freed.') : show('pick')
  if (chosen) return
  const level = clamp(Math.round(u), 1, 3)
  if (level !== picked()) { pick.elements.level.value = level; showPick() }
}
function play(make, to, extra) {
  demo = { ...make, at: scrollY, free: [free, to], time: 0, ...extra }
  back = null
  wake()
}
// Fills the disk up again, whatever is left of it, and turns it to where every Nuke starts.
function refill(extra) {
  // Any turn from dragging becomes part of the picture, the short way round.
  const from = going(), base = shown.yaw, yaw = full.yaw + wrap(base + turn - full.yaw)
  const start = t => { const pose = from(t); return { ...pose, yaw: pose.yaw - base + yaw } }
  turn = spin = 0
  const change = travel(start(0), full)
  play({ pose: t => change.pose(start(Math.min(t, change.length)), full, Math.min(t, change.length)), length: change.length, count: [0, change.length] }, FREE, extra)
}
function start(level) {
  const { gone, trash } = levels[level - 1]
  const from = { ...shown, yaw: full.yaw + wrap(shown.yaw + turn - full.yaw) }
  turn = spin = 0
  play(nuke(level, from), FREE + gone, { level, done: [gb(gone) + ' freed.' + (trash ? '\n' + gb(trash) + ' in Trash.' : ''), trash > 0] })
}
// Undo and Empty Trash wait for a Nuke that is still running, so no cube is left halfway.
function follows(make, to, done) {
  const { level } = demo
  demo.next = () => play(make(level, shown), to, { level, done })
  demo.hurry = true
  wake()
}
// Back to the story, from any picture.
function leave() {
  back = { from: going(), change: travel(shown, storyPose(s)), free, time: 0 }
  if (demo && !demo.loading) show('pick')
  demo = null
}
pick.addEventListener('change', () => { chosen = true; showPick() })
pick.addEventListener('submit', event => {
  event.preventDefault()
  const level = picked()
  show('run', 'Nuking ' + gb(total(level)))
  if (whole(shown)) start(level)
  else refill({ next: () => start(level), level })
})
result.addEventListener('click', event => {
  const { className } = event.target
  if (className === 'again') {
    // In the room the disk stays full for another go. Anywhere else the story picks it up.
    if (progress(s) > 3.1) { refill(); show('pick') }
    else if (demo) { leave(); wake() }
  }
  if (!demo?.level) return
  const { level } = demo, { gone, trash } = levels[level - 1]
  if (className === 'empty') {
    show('run', 'Emptying ' + gb(trash))
    follows(empty, FREE + gone + trash, [gb(gone + trash) + ' freed.'])
  } else if (className === 'undo') {
    show('run', 'Putting back ' + gb(trash))
    follows(undo, FREE + gone, [gb(trash) + ' put back.'])
  }
})

/* ---- Turning the block. Vertical touches still scroll the page (touch-action: pan-y). ---- */

let grabbed = null
story.addEventListener('pointerdown', event => {
  if (event.button || !renderer || event.target.closest('a, button, .dock')) return
  grabbed = { id: event.pointerId, x: event.clientX, y: event.clientY, time: event.timeStamp }
  spin = 0
})
addEventListener('pointermove', event => {
  if (event.pointerType === 'mouse' && !still.matches) {
    lean.toX = event.clientX / innerWidth * 2 - 1
    lean.toY = event.clientY / innerHeight * 2 - 1
    if (!grabbed) wake()
  }
  if (grabbed?.id !== event.pointerId) return
  const dx = event.clientX - grabbed.x
  const dt = Math.max(1, event.timeStamp - grabbed.time) / 1000
  if (!dragging) {
    // A finger has to mean it: clearly sideways, or the page keeps the gesture.
    const across = Math.abs(dx), down = Math.abs(event.clientY - grabbed.y)
    if (across >= 8 && across >= 2 * down) {
      dragging = true
      laid = 0
      story.classList.add('held')
      grabbed.x = event.clientX
      grabbed.time = event.timeStamp
    } else if (down >= 8 && event.pointerType !== 'mouse') grabbed = null
    return
  }
  const angle = dx / Math.min(innerWidth, 900) * (!demo && progress(s) > 3.05 ? .9 : 2.8)
  turn += angle
  spin = mix(spin, clamp(angle / dt, -6, 6), .5)
  Object.assign(grabbed, { x: event.clientX, time: event.timeStamp })
  wake()
})
const drop = event => {
  if (grabbed?.id !== event.pointerId) return
  if (still.matches || event.type === 'pointercancel' || event.timeStamp - grabbed.time > 80) spin = 0
  grabbed = null
  dragging = false
  story.classList.remove('held')
  wake()
}
addEventListener('pointerup', drop)
addEventListener('pointercancel', drop)

/* ---- Start ---- */

measure()
s = scrolled()
dock.hidden = false
story.classList.add('ready')
showPick()
wake()
addEventListener('scroll', wake, { passive: true })
document.addEventListener('visibilitychange', wake)
addEventListener('pageshow', wake)
still.addEventListener('change', wake)
new ResizeObserver(() => { measure(); wake() }).observe(story)
new ResizeObserver(() => { measure(); wake() }).observe(canvas)
new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; wake() }).observe(story)
// The plates are measured in the page's own type.
document.fonts?.ready.then(() => { placed = null; laid = 0; wake() })

async function light(first) {
  let made = null
  try { made = await createRenderer(canvas, [...cubes, ...buildFrame()]) } catch {}
  // The cubes only fall in where nothing has been shown yet: at the top of a page that has just loaded.
  if (made && first === true && !still.matches && scrolled() < .05 && getComputedStyle(stillImage).opacity === '0') {
    const { tracks, length } = arrival(rest)
    made.draw({ ...rest, build: 0, glass: 0 }, place(0), sharp)
    demo = { tracks, length, at: scrollY, loading: true, time: 0 }
  }
  renderer = made
  story.classList.toggle('flat', !made)
  wake()
}
canvas.addEventListener('webglcontextlost', event => {
  event.preventDefault()
  renderer = null
  if (demo?.loading) demo = null
  story.classList.add('flat')
  story.classList.remove('live')
  wake()
})
canvas.addEventListener('webglcontextrestored', light)
light(true)
