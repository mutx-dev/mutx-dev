// The cubes that stayed on the disk fly together and build the mark.
import { Stage, Spring, paint, turnBy, times, axis, random, unit, calm } from './blocks.js'
import { paint as colours } from './disk.js'

const host = document.querySelector('.end .mark')
const bone = paint(colours.bone), graphite = paint(colours.graphite)

// The mark is drawn on its own diagonal grid: a ring 21 cells wide and 6 thick, two arms, and a heart of 5 by 5.
// On that grid mark.svg's edges fall exactly between cubes once they are stretched by STRETCH.
const STRETCH = 310 / 252
const cells = []
const cell = (p, q, heart = false, cut = 0) => {
  // p runs down to the right, q up to the right, in cells from the centre.
  cells.push({ x: (p + q) * Math.SQRT1_2, y: (q - p) * Math.SQRT1_2 * STRETCH, heart, cut })
}
for (let p = -10; p <= 10; p++) for (let q = -10; q <= 10; q++) {
  const far = Math.max(Math.abs(p), Math.abs(q))
  if (far > 4) cell(p, q)
  else if (far < 3) cell(p, q, true)
}
// The last cube of each lane is cut along its diagonal, which gives the arms their straight ends.
for (let lane = 0; lane < 6; lane++) for (let k = 0; k <= 9 - lane; k++) {
  const cut = k === 9 - lane
  cell(5 + lane, 11 + k, false, cut ? 1 : 0)
  cell(-5 - lane, -11 - k, false, cut ? -1 : 0)
}
const COUNT = cells.length

const next = random(463)
// How each kind of cube lies in the mark: on its corner, or with its cut face out to the right or left.
const lies = { 0: Math.PI / 4, 1: -Math.PI / 4, [-1]: Math.PI * 3 / 4 }
const clamp = t => Math.min(1, Math.max(0, t))
// Where they start: packed down on the disk, front on, the way the story leaves them.
const WIDE = 17, DEEP = 3
const order = cells.map((c, i) => i).sort((a, b) => cells[a].y - cells[b].y || cells[a].x - cells[b].x)
const cubes = []
order.forEach((n, slot) => {
  const { x, y, heart, cut } = cells[n]
  const high = slot / (WIDE * DEEP) | 0, inLayer = slot % (WIDE * DEEP)
  const home = [inLayer % WIDE - (WIDE - 1) / 2, high - 17.5, (inLayer / WIDE | 0) - 1]
  const away = unit([x + home[0] * .4 + (next() - .5) * 9, y * .5 + (next() - .5) * 9, 6])
  cubes.push({
    to: [x, y, heart ? .6 : 0], home, cut, colour: heart ? graphite : bone,
    bend: [x * .5 + home[0] * .5 + away[0] * 9, (y + home[1]) * .5 + away[1] * 5 + 3, 6 + next() * 7],
    about: axis(next), turns: (next() < .5 ? -1 : 1) * (2 + next() * 3.4),
    late: clamp((y + 18) / 36) * .75 + next() * .28 + (heart ? .35 : 0),
    out: unit([x + .01, y, 5 + next() * 9]), far: 3 + next() * 7, deep: heart ? 3.4 : 2.6
  })
})
const LAST = 1.4, FLY = 1.15
const END = LAST + FLY + .1

let time = calm() ? END : 0
let going = false
let burst = 9
// It comes to rest a little turned, so its sides show.
const REST = [-.36, -.12]
const yaw = new Spring(0, 40, 9), tilt = new Spring(0, 40, 9), thud = new Spring(0, 300, 12)
let struck = false
if (calm()) { yaw.jump(REST[0]); tilt.jump(REST[1]) }

const scene = {
  host,
  count: COUNT,
  look: { arc: 1, tile: 512, off: .1, bounce: [.22, .05, 0], ground: { wall: true, size: 34, shade: [.3, .045, 0], soft: 1.3, depth: .82 } },
  frame: { yaw: 0, tilt: 0, centre: [0, 0, 2], reach: 23, distance: 90, views: [] },
  layout(width, height) {
    const box = host.querySelector('.frame'), canvas = host.querySelector('canvas')
    const x = box.offsetLeft - canvas.offsetLeft + box.offsetWidth / 2, y = box.offsetTop - canvas.offsetTop + box.offsetHeight / 2
    scene.frame.views = [{ x, y, scale: Math.min(box.offsetWidth / 36, box.offsetHeight / 38.6), target: [0, 0, 0], pitch: 0 }]
  },
  step(dt, blocks) {
    let busy = false
    if (going && time < END) { time += dt; busy = true }
    if (time > LAST * .8 + FLY && !struck) { struck = true; if (going) thud.v = -5 }
    for (const s of [yaw, tilt, thud]) if (s.step(dt)) busy = true
    if (burst < 2.4) { burst += dt; busy = true }
    scene.frame.back = 1.3 + Math.abs(yaw.at) * 17 + Math.abs(tilt.at) * 12
    scene.frame.yaw = yaw.at
    scene.frame.tilt = tilt.at
    cubes.forEach((cube, i) => {
      const t = clamp((time - cube.late) / FLY)
      // Slow to leave, quick across, and home with a snap.
      const k = t * t * (3 - 2 * t), a = (1 - k) * (1 - k), b = 2 * k * (1 - k), c = k * k
      let p = cube.home.map((h, n) => h * a + cube.bend[n] * b + cube.to[n] * c)
      const seat = clamp((t - .72) / .28) ** 2
      let twist = (1 - k) * k * 4 * cube.turns, set = seat
      if (burst < 2.4) {
        // A hit: out with a bang, a moment in the air, and back into place.
        const u = burst - cube.late * .16
        const go = u <= 0 ? 0 : u < .55 ? 1 - (1 - u / .55) ** 3 : 1 - clamp((u - .55) / 1.15) ** 2 * (3 - 2 * clamp((u - .55) / 1.15))
        p = p.map((v, n) => v + cube.out[n] * cube.far * go)
        twist += cube.turns * .8 * go
        set *= 1 - clamp(go * 4)
      }
      const lie = times(turnBy(cube.about, twist), turnBy([0, 0, 1], k * lies[cube.cut]))
      blocks.set(i, p[0], p[1], p[2] + thud.at * (.6 + .4 * Math.sin(i)), lie, cube.cut ? -1 : 1, 1, 1 + (cube.deep - 1) * set, cube.colour, 1 + (STRETCH - 1) * set)
    })
    return busy
  },
  arrive() { going = true; [yaw.to, tilt.to] = REST },
  arriveOn: host.querySelector('.frame'),
  arriveAt: '-30% 0px -30% 0px'
}

// Lean toward the pointer. A sideways drag turns it on a phone, and a tap knocks it apart.
let pressed = null
const lean = event => {
  if (calm()) return
  const box = host.getBoundingClientRect()
  yaw.to = clamp((event.clientX - box.left) / box.width) * 1 - .5
  tilt.to = clamp((event.clientY - box.top) / box.height) * .5 - .25
  scene.wake()
}
const level = () => { [yaw.to, tilt.to] = REST; pressed = null; scene.wake() }
host.addEventListener('pointerdown', event => { pressed = { x: event.clientX, y: event.clientY } })
host.addEventListener('pointermove', event => {
  if (event.pointerType === 'mouse') return lean(event)
  if (!pressed || calm()) return
  yaw.to = Math.max(-.8, Math.min(.7, REST[0] + (event.clientX - pressed.x) / 160))
  scene.wake()
})
host.addEventListener('pointerleave', level)
host.addEventListener('pointercancel', level)
host.addEventListener('pointerup', event => { if (event.pointerType !== 'mouse') level() })
host.addEventListener('click', () => {
  if (calm() || time < END || burst < 1.6) return
  burst = 0
  scene.wake()
})
export default new Stage(scene)
