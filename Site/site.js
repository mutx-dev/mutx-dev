import { buildDisk, buildFrame, levels, FREE } from './disk.js'
import { createRenderer, rest } from './cube.js'
import { nuke, empty, undo, reset, arrival, sample, ease } from './nuke.js'
import { createTags } from './tags.js'

const find = selector => document.querySelector(selector)
const still = matchMedia('(prefers-reduced-motion: reduce)')
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x))
const mix = (a, b, t) => a + (b - a) * t
// 0 before a, 1 after b, smooth between.
const ramp = (x, a, b) => ease(clamp((x - a) / (b - a)))
const linear = (x, a, b) => clamp((x - a) / (b - a))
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
const message = result.querySelector('p')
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
  const a = ramp(s, 0, .66), b = ramp(s, 3.05, 3.75)
  const at = key => mix(mix(hero[key], spot[key], a), room[key], b)
  return { width: layout.width, height: layout.height, x: at('x'), y: at('y'), side: at('side') }
}

// One act each time, so that no frame has to wait for all three.
let laid = 0
function layTags() {
  const wide = layout.width >= 900
  const box = el => ({ left: el.offsetLeft - 10, top: el.offsetTop - 10, right: el.offsetLeft + el.offsetWidth + 10, bottom: el.offsetTop + el.offsetHeight + 10 })
  const keep = texts.map(text => {
    const area = box(text)
    // On a wide screen only the words themselves are in the way, not the whole column.
    if (wide) area.right = text.offsetLeft + Math.max(...[...text.querySelectorAll('b, p')].map(el => el.offsetWidth)) + 24
    return area
  })
  const base = layout.screen - (wide ? 124 : 106)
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
let demo = null       // { tracks, length, count, start, free: [from, to], at }
let back = null       // { from, start } while returning to the story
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
  const dt = last ? Math.min(.05, (now - last) / 1000) : 1 / 120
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

  let pose = storyPose(s)
  if (demo) {
    if (Math.abs(scrollY - demo.at) > layout.screen * (demo.loading ? .12 : .3)) release(now)
    else {
      demo.start ??= now
      const t = still.matches ? demo.length : Math.max(0, now - demo.start) / 1000
      for (const key in demo.tracks) pose[key] = sample(demo.tracks[key], t)
      if (demo.count) {
        const landed = linear(t, ...demo.count)
        free = mix(...demo.free, landed * (1.6 - .6 * landed))
        showFree()
        if (landed === 1 && !demo.landed) land()
      }
      if (t < demo.length) busy = true
      else if (demo.loading) demo = null
      else if (demo.over) release(now)
    }
  }
  if (!demo) {
    free = FREE + total(3) * linear(progress(s), 3.04, 3.6)
    showFree()
  }
  if (back) {
    const t = still.matches ? 1 : (now - back.start) / 650
    if (t >= 1) back = null
    else { pose = Object.fromEntries(Object.keys(pose).map(key => [key, mix(back.from[key], pose[key], ease(clamp(t)))])); busy = true }
  }
  shown = pose

  const view = place(s)
  if (renderer) {
    const facing = demo && !demo.loading ? 1 : 1 - ramp(progress(s), 3.05, 3.7)
    const seen = { ...pose, yaw: pose.yaw + turn * facing + lean.x * .05, pitch: pose.pitch - lean.y * .025 }
    renderer.draw(seen, view, sharp)
    if (!story.classList.contains('live')) story.classList.add('live')
    if (!dragging && !spin && !demo && !back && placed !== turn) { layTags(); busy = true }
    const away = dragging || !!spin || !!demo || !!back || placed !== turn
    tagList.classList.toggle('away', away)
    if (!demo) tags.draw(seen, view, act => {
      const [from, full, until, gone] = named[act - 1]
      return linear(s, from, full) * (1 - linear(s, until, gone))
    })
  } else {
    // Without WebGL the stills stand in for the story.
    const wanted = pose.settle > .5 || pose.trash3 > .4 ? 'disk-free.webp' : ''
    if (wanted !== (stillImage.dataset.now || '')) {
      stillImage.dataset.now = wanted
      if (wanted) { stillImage.srcset = ''; stillImage.src = wanted } else { stillImage.srcset = 'disk-900.webp 900w, disk-1500.webp 1500w' }
    }
  }
  speak()
  follow()
  if (busy) frame = requestAnimationFrame(tick)
  else last = 0
}

// The words of each act, tied to the scroll.
const spoken = []
function speak() {
  [...texts, room, after].forEach((el, i) => {
    const [from, full, until, gone] = words[Math.min(i, 3)], late = i === 4 ? .12 : 0
    const enter = still.matches ? 1 : linear(s, from + late, full + late), leave = linear(s, until, gone)
    const shown = s < from + late || (demo && i > 2 && demo.level) ? 0 : enter * (1 - leave)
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

// The number lands with the last cube.
function land() {
  demo.landed = true
  if (demo.free[0] < demo.free[1] && !still.matches) freeLabel.animate?.([{ transform: 'translateY(-6px)' }, { transform: 'none' }], { duration: 420, easing: 'cubic-bezier(.2, .9, .3, 1)' })
}

// Until someone picks a level, the dock follows the story.
function follow() {
  if (chosen || demo) return
  const level = clamp(Math.round(progress(s)), 1, 3)
  if (level !== picked()) { pick.elements.level.value = level; showPick() }
}
function say(text, ...buttons) {
  pick.hidden = true
  result.hidden = false
  message.textContent = text
  for (const name of ['undo', 'empty', 'again']) result.querySelector('.' + name).hidden = !buttons.includes(name)
}
function play(make, level, to) {
  demo = { ...make, level, at: scrollY, free: [free, to] }
  back = null
  wake()
}
function release(now) {
  back = { from: shown, start: now }
  if (!demo.loading) {
    pick.hidden = false
    result.hidden = true
  }
  demo = null
}
pick.addEventListener('change', () => { chosen = true; showPick() })
pick.addEventListener('submit', event => {
  event.preventDefault()
  const level = picked(), { gone, trash } = levels[level - 1]
  free = FREE
  play(nuke(level, shown), level, FREE + gone)
  say(gb(gone) + ' freed.' + (trash ? ' ' + gb(trash) + ' in Trash.' : ''), ...(trash ? ['undo', 'empty'] : ['again']))
  result.querySelector(trash ? '.empty' : '.again').focus({ preventScroll: true })
})
result.addEventListener('click', event => {
  if (!demo || event.target.localName !== 'button') return
  const { level } = demo, { gone, trash } = levels[level - 1]
  if (event.target.className === 'empty') {
    play(empty(level, shown), level, FREE + gone + trash)
    say(gb(gone + trash) + ' freed.', 'again')
  } else if (event.target.className === 'undo') {
    play(undo(level, shown), level, FREE + gone)
    say(gb(trash) + ' put back.', 'again')
  } else {
    play({ ...reset(shown), over: true }, level, FREE)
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
  if (event.pointerType === 'mouse' && !still.matches) {
    lean.toX = event.clientX / innerWidth * 2 - 1
    lean.toY = event.clientY / innerHeight * 2 - 1
    if (!grabbed) wake()
  }
  if (grabbed?.id !== event.pointerId) return
  const dx = event.clientX - grabbed.x
  const dt = Math.max(1, event.timeStamp - grabbed.time) / 1000
  if (!dragging && Math.abs(dx) < 4) return
  if (!dragging) story.classList.add('held')
  dragging = true
  laid = 0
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

async function start(first) {
  let made = null
  try { made = await createRenderer(canvas, [...cubes, ...buildFrame()]) } catch {}
  // The cubes only fall in where nothing has been shown yet: at the top of a page that has just loaded.
  if (made && first === true && !still.matches && scrolled() < .05 && getComputedStyle(stillImage).opacity === '0') {
    const { tracks, length } = arrival(rest)
    made.draw({ ...rest, build: 0, glass: 0 }, place(0), sharp)
    demo = { tracks, length, at: scrollY, loading: true }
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
canvas.addEventListener('webglcontextrestored', start)
start(true)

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
