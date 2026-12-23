// 48 worktrees, cleared in the time it really took. Each lane is a wall of 48 cubes eaten from left to right.
import { Stage, paint, turnBy, axis, random, flat, calm } from './blocks.js'
import { paint as colours } from './disk.js'

const host = document.querySelector('.race')
const lanes = [...host.querySelectorAll('.lane')].map((el, n) => ({
  el, track: el.querySelector('.track'), clock: el.querySelector('.time'), seconds: Number(el.dataset.seconds),
  colour: paint(n ? colours.bone : colours.agent), shown: ''
}))
const run = document.querySelector('.speed .run')
const CUBES = 48, FILL = .7, AFTER = .7
const END = Math.max(...lanes.map(l => l.seconds)) + AFTER + FILL
// At rest each lane is a bar as long as the time it took.
for (const lane of lanes) lane.bar = Math.round(CUBES * lane.seconds / Math.max(...lanes.map(l => l.seconds)))
const next = random(48)
const cubes = Array.from({ length: CUBES * 2 }, () => ({
  about: axis(next), kick: [3 + next() * 5, 1 + next() * 3, 1 + next() * 5], speed: 5 + next() * 9, late: next(), size: 0, from: 0
}))

let rows = 3
let start = null      // null at rest, else when the clocks start

const label = (lane, seconds) => {
  const text = seconds.toFixed(1)
  if (text !== lane.shown) lane.clock.textContent = lane.shown = text
}
function go() {
  if (calm()) return
  start = performance.now() + FILL * 1000
  for (const cube of cubes) cube.from = cube.size
  scene.wake()
}
const pop = k => k <= 0 ? 0 : k >= 1 ? 1 : 1 - (1 - k) ** 3 * (1 - 2.2 * k)

const scene = {
  host,
  count: CUBES * 2,
  look: { arc: 2, tile: 512, off: .07 },
  frame: { yaw: 0, centre: [0, 0, 0], reach: 9.5, distance: 34, views: [] },
  layout() {
    const canvas = host.querySelector('canvas')
    rows = parseInt(getComputedStyle(host).getPropertyValue('--rows')) || 3
    const columns = CUBES / rows
    scene.frame.reach = columns * .5 + 2
    scene.frame.views = lanes.map(({ track }, n) => {
      const box = track.getBoundingClientRect(), base = canvas.getBoundingClientRect()
      return {
        first: n * CUBES, count: CUBES, pitch: .42, target: [0, 0, 0],
        x: box.left - base.left + box.width / 2, y: box.top - base.top + box.height / 2, scale: box.width / (columns + .35)
      }
    })
  },
  step(dt, blocks) {
    // The clock is the wall clock, so 1.8 seconds is 1.8 seconds on any machine.
    let time = start === null ? END : (performance.now() - start) / 1000
    if (time >= END) { start = null; time = END }
    const columns = CUBES / rows
    lanes.forEach((lane, n) => {
      label(lane, Math.min(Math.max(0, time), lane.seconds))
      lane.el.classList.toggle('done', time >= lane.seconds)
      for (let i = 0; i < CUBES; i++) {
        const c = cubes[n * CUBES + i], column = i / rows | 0, high = rows - 1 - i % rows
        let x = column - (columns - 1) / 2, y = high - (rows - 1) / 2, z = 0, size = 1, turn = flat
        if (time < 0) {
          // On your marks: both lanes fill up.
          size = Math.max(c.from, pop((time / FILL + 1) * 1.7 - column / columns * .6 - c.late * .1))
        } else if (time < lane.seconds + AFTER) {
          // Cube i has gone when its share of the time is up.
          const t = time - Math.max(0, lane.seconds * (i + 1) / CUBES - .12)
          if (t > 0) {
            const k = Math.min(1, t / .62)
            x += c.kick[0] * t * (n ? .35 : 1); y += c.kick[1] * t - 9 * t * t; z += c.kick[2] * t
            size = 1 - k * k
            turn = turnBy(c.about, t * c.speed)
          }
        } else size = i < lane.bar ? pop((time - lane.seconds - AFTER) / FILL * 1.7 - column / columns * .6 - c.late * .1) : 0
        c.size = size
        blocks.set(n * CUBES + i, x, y, z, turn, size, size, size, lane.colour)
      }
    })
    return start !== null
  },
  arrive: go,
  arriveOn: host,
  arriveAt: '-45% 0px -45% 0px'
}
run.hidden = calm()
run.addEventListener('click', go)
export default new Stage(scene)
