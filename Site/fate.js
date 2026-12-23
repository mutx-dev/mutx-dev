// Every cube has a fate: one row of the disk, running off both edges. Orange vanishes and the row closes up, violet
// hops into the Trash and springs back out, graphite does not care what you throw at it.
import { Stage, Spring, paint, steel, turnBy, times, flat, axis, random, calm } from './blocks.js'
import { paint as colours } from './disk.js'

const orange = paint(colours.agent), violet = paint(colours.model), graphite = paint(colours.graphite)
const bone = paint(colours.bone)

// Three cubes with a fate in a row of plain ones. On a phone each has the screen to itself, so they stand further apart.
const TRASH = 0
let GONE = -2, STAYS = 2
let kept = []
function lineUp(apart) {
  [GONE, STAYS] = [-apart, apart]
  kept = []
  for (let x = -8; x <= 8; x++) if (![GONE, TRASH, STAYS].includes(x)) kept.push(x)
}
lineUp(2)
const SHOTS = 10, BITS = 27
const BIN = { x: .34, z: 1.42, half: .62, tall: .58, bar: .045 }
const YAW = -.26

const host = document.querySelector('.fate .shelves')
const boxes = [...host.querySelectorAll('.shelf')]
const pokes = [...host.querySelectorAll('.poke')]
const undo = document.querySelector('.fate .restore')

const next = random(27)
const bits = Array.from({ length: BITS }, (_, i) => {
  const home = [i % 3 - 1, (i / 3 | 0) % 3 - 1, (i / 9 | 0) - 1]
  return { home, way: home.map((c, k) => [c * .95 + (next() - .5) * .9, c * .16 + (next() - .5) * .2, c * .35 + .35 + next() * .35][k]), about: axis(next), speed: 4 + next() * 9, late: next() * .08 }
})
const shots = Array.from({ length: SHOTS }, () => ({ t: 9, side: 0, high: 0, about: axis(next) }))

const row = kept.map(() => new Spring(0, 300, 21))
const marked = new Spring(1, 60, 15)  // 0 is a plain cube, 1 is the next orange one
const drop = new Spring(0, 90, 15)    // 0 in the row, 1 in the Trash
const rattle = new Spring(0, 420, 13)
let there = true                      // the cube over "Gone for good"
let blast = 9                         // seconds since the orange cube went
let shot = 0
let queue = []
let wide = true

const later = (seconds, act) => { queue.push({ in: calm() ? 0 : seconds, act }); scene.wake() }
const nudge = (x, v) => { row[kept.indexOf(x)].v += v }

function vanish() {
  if (blast < 3) return
  if (calm()) return
  blast = 0
  there = false
  nudge(GONE + 1, .7)
  later(.12, () => kept.forEach((x, i) => { if (x < GONE) row[i].to = 1 }))
  // The row has closed for good. Whatever stands there now is the next to go.
  later(2.4, () => {
    kept.forEach((x, i) => { if (x < GONE) row[i].jump(0) })
    there = true
    marked.jump(0)
    marked.to = 1
  })
  scene.wake()
}
function toss(into = drop.to ? 0 : 1) {
  drop.to = into
  if (calm()) drop.jump(into)
  undo.setAttribute('aria-pressed', String(!into))
  label()
  later(.3, () => { rattle.v += into ? 5 : -3 })
  if (!into) later(.32, () => { nudge(-1, -1.6); nudge(1, 1.6) })
  place()
  scene.wake()
}
function poke() {
  if (calm()) return
  const s = shots[shot = (shot + 1) % SHOTS]
  s.t = 0
  s.side = next() - .5
  s.high = next() - .5
  later(.2, () => { nudge(STAYS - 1, -2.6); nudge(STAYS + 1, 2.6); nudge(STAYS + 2, 1.6) })
  scene.wake()
}
function label() {
  pokes[1].setAttribute('aria-label', drop.to ? 'Undo' : 'Move it to the Trash')
}

// The path in and out of the Trash: forward and up out of the row, then down into the bin.
const hop = t => ({ x: BIN.x * t, y: .5 + Math.sin(Math.min(1, Math.max(0, t)) * Math.PI) * .72 + Math.min(0, 1 - t) * .3, z: BIN.z * t })

function shape(blocks) {
  let i = 0
  const put = (...cube) => blocks.set(i++, ...cube)
  kept.forEach((x, k) => put(x + row[k].at, .5, 0, flat, 1, 1, 1, bone))
  const size = there ? 1 : 0
  put(GONE, .5, 0, flat, size, size, size, bone.map((c, k) => c + (orange[k] - c) * marked.at))
  put(STAYS, .5, 0, flat, 1, 1, 1, graphite)

  const path = hop(drop.at)
  put(TRASH + path.x, path.y + .045 * Math.min(1, Math.max(0, drop.at)), path.z, times(turnBy([0, 1, 0], drop.at * .34 + rattle.at * .3), turnBy([1, 0, 0], Math.sin(Math.min(1, Math.max(0, drop.at)) * Math.PI) * .3)), 1, 1, 1, violet)

  // The Trash is an open wire box, drawn like the frame around the disk.
  const { x: over, z, half, tall, bar } = BIN
  const lean = turnBy([0, 1, 0], .34 + rattle.at * .12)
  const c = Math.cos(.34 + rattle.at * .12), s = Math.sin(.34 + rattle.at * .12)
  const rail = (x, y, d, sx, sy, sz) => put(TRASH + over + x * c + d * s, y, z - x * s + d * c, lean, sx, sy, sz, steel)
  for (const a of [-half, half]) {
    for (const b of [-half, half]) rail(a, tall / 2, b, bar, tall, bar)
    for (const y of [bar / 2, tall]) { rail(a, y, 0, bar, bar, half * 2 + bar); rail(0, y, a, half * 2 + bar, bar, bar) }
  }

  // The burst keeps to the row, clear of the words above and below it.
  for (const bit of bits) {
    const t = Math.max(0, blast - bit.late), size = blast > 1.2 ? 0 : .335 * Math.max(0, 1 - (t / .5) ** 2)
    const go = 1 - (1 - Math.min(1, t)) ** 3
    const [x, y, zz] = bit.home.map((h, k) => h / 3 + bit.way[k] * go)
    put(GONE + x, .5 + y - t * t * .4, zz, turnBy(bit.about, t * bit.speed), size, size, size, orange)
  }
  for (const s of shots) {
    const hit = .2, t = s.t
    let x, y, zz, size = .27
    if (t < hit) {
      const k = t / hit
      x = s.side * .5 + (1 - k) * (1.6 + s.side); y = .55 + s.high * .4 + (1 - k) * .5; zz = .64 + (1 - k) * 2
      size *= Math.min(1, k * 1.6)
    } else {
      const u = t - hit
      x = s.side * .5 + u * s.side * 3.4; zz = .64 + u * (1.1 + s.high * .4)
      y = Math.max(.14, .55 + s.high * .4 + u * 2.4 - u * u * 7.5)
      size *= Math.max(0, 1 - Math.max(0, u - .22) / .3)
    }
    if (t > 1.2) size = 0
    put(STAYS + x, y, zz, turnBy(s.about, t * 13), size, size, size, orange)
  }
}

const COUNT = kept.length + 3 + 12 + BITS + SHOTS

// Where a point of the scene lands on the canvas, and how much smaller distance makes it.
function project({ x, y, scale, target, pitch }, at) {
  const { yaw, distance } = scene.frame
  const px = at[0] * Math.cos(yaw) + at[2] * Math.sin(yaw) - target[0], pz = -at[0] * Math.sin(yaw) + at[2] * Math.cos(yaw) - target[2], py = at[1] - target[1]
  const w = 1 - (py * Math.sin(pitch) + pz * Math.cos(pitch)) / distance
  return [x + px * scale / w, y - (py * Math.cos(pitch) - pz * Math.sin(pitch)) * scale / w, w]
}
// Put the touch targets over the cubes they belong to.
let spots = []
function place() {
  scene.frame.views.forEach((view, v) => {
    const mine = wide ? [0, 1, 2] : [v]
    for (const n of mine) {
      const inBin = n === 1 && drop.to
      const at = [[GONE, .5, 0], [TRASH + (inBin ? BIN.x : 0), .5, inBin ? BIN.z : 0], [STAYS, .5, 0]][n]
      const [x, y, w] = project(view, at), side = view.scale * 1.16 / w
      spots[n] = [x - side / 2, y - side / 2 - view.scale * .06, side]
    }
  })
  spots.forEach(([left, top, side], n) => {
    Object.assign(pokes[n].style, { left: left + 'px', top: top + 'px', width: side + 'px', height: side * 1.04 + 'px' })
  })
}

const scene = {
  host,
  count: COUNT,
  look: { arc: 4, tile: 640, off: .05, bounce: [.16, .05, .07], vary: 0, ground: { wall: false, size: 13, shade: [.26, .02, .09], soft: .16, depth: .72 } },
  frame: { yaw: YAW, centre: [0, .6, .5], reach: 6.4, distance: 17, views: [] },
  layout(width, height) {
    const canvas = host.querySelector('canvas')
    const spot = box => [box.offsetLeft - canvas.offsetLeft, box.offsetTop - canvas.offsetTop, box.offsetWidth, box.offsetHeight]
    wide = getComputedStyle(boxes[1]).position === 'absolute'
    lineUp(wide ? 2 : 4)
    scene.frame.reach = wide ? 6.6 : 7.4
    if (wide) {
      // Each cube stands over the left edge of its own words.
      const [left, top, w, h] = spot(boxes[1])
      const view = { x: 0, y: top + h * .52, scale: 1, target: [0, .36, .42], pitch: .36 }
      scene.frame.views = [view]
      const edges = [GONE, TRASH, STAYS].map(x => project(view, [x - .5, .5, .5])[0])
      const column = boxes[1].closest('article').offsetLeft - boxes[0].closest('article').offsetLeft
      view.scale = Math.min(2 * column / (edges[2] - edges[0]), h / 2.28)
      const words = boxes[0].closest('article').offsetLeft - canvas.offsetLeft
      view.x = words - edges[0] * view.scale + Math.max(0, column - (edges[2] - edges[0]) * view.scale / 2)
    } else {
      scene.frame.views = boxes.map((box, n) => {
        const [left, top, w, h] = spot(box), x = [GONE, TRASH, STAYS][n]
        const deep = n === 1 ? .6 : .1
        return { x: left + w / 2, y: top + h * (n === 1 ? .56 : .48), scale: Math.min(w / 2.5, h / (n === 1 ? 2.3 : 1.75)), target: [x * Math.cos(YAW) + deep * Math.sin(YAW), n === 1 ? .42 : .46, -x * Math.sin(YAW) + deep], pitch: .36 }
      })
    }
    place()
  },
  step(dt, blocks) {
    let busy = false
    for (const item of [...queue]) if ((item.in -= dt) <= 0) { queue.splice(queue.indexOf(item), 1); item.act() }
    if (queue.length) busy = true
    for (const spring of [...row, marked, drop, rattle]) if (spring.step(dt)) busy = true
    if (blast < 3) { blast += dt; busy = true }
    for (const s of shots) if (s.t < 2) { s.t += dt; busy = true }
    shape(blocks)
    return busy
  }
}

pokes[0].addEventListener('click', vanish)
pokes[1].addEventListener('click', () => toss())
undo.addEventListener('click', () => {
  if (drop.to) return toss(0)
  // Nothing to undo yet: put it in the Trash first.
  toss(1)
  later(.75, () => toss(0))
})
pokes[2].addEventListener('click', poke)
const stage = new Stage(scene)

// Each cube shows what it does once, when it comes into view. The Trash keeps its cube, so there is something to undo.
if (calm()) toss(1)
else {
  const first = [vanish, () => toss(1), () => { for (const t of [0, .35, .6]) later(t, poke) }]
  const seen = new IntersectionObserver(entries => {
    for (const { isIntersecting, target } of entries) {
      if (!isIntersecting) continue
      seen.unobserve(target)
      const n = boxes.indexOf(target)
      later(wide ? n * .95 : .15, first[n])
    }
  }, { rootMargin: '-28% 0px -28% 0px' })
  for (const box of boxes) seen.observe(box)
}
label()
export default stage
