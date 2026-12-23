// 48 worktrees, cleared in the time it really took. Each lane is a wall of 48 cubes eaten from left to right.
import { Stage, paint, turnBy, axis, random, flat, calm } from './blocks.js'
import { paint as colours } from './disk.js'

const host = document.querySelector('.race')
const lanes = [...host.querySelectorAll('.lane')].map((el, n) => ({
  el, track: el.querySelector('.track'), clock: el.querySelector('.time'), seconds: Number(el.dataset.seconds),
  colour: paint(n ? colours.bone : colours.agent), shown: ''
}))
const run = document.querySelector('.speed .run')
const CUBES = 48, AFTER = 1.1, REFILL = 1
const END = Math.max(...lanes.map(l => l.seconds)) + AFTER
const next = random(48)
const cubes = Array.from({ length: CUBES * 2 }, () => ({
  about: axis(next), kick: [3 + next() * 5, 2.5 + next() * 4.5, 1 + next() * 5], speed: 5 + next() * 9, late: next()
}))

let rows = 3
let start = null      // null at rest, else the time the run began
let time = 0

const label = (lane, seconds) => {
  const text = seconds.toFixed(1)
  if (text !== lane.shown) lane.clock.textContent = lane.shown = text
}
function go() {
  if (calm()) return
  start = performance.now()
  for (const lane of lanes) lane.el.classList.remove('done')
  scene.wake()
}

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
    time = start === null ? -1 : (performance.now() - start) / 1000
    if (time > END + REFILL) { start = null; time = -1 }
    const columns = CUBES / rows
    lanes.forEach((lane, n) => {
      const over = time >= lane.seconds
      if (start !== null) {
        label(lane, Math.min(Math.max(0, time), lane.seconds))
        lane.el.classList.toggle('done', over && time < END)
      } else { label(lane, lane.seconds); lane.el.classList.remove('done') }
      for (let i = 0; i < CUBES; i++) {
        const c = cubes[n * CUBES + i], column = i / rows | 0, high = rows - 1 - i % rows
        let x = column - (columns - 1) / 2, y = high - (rows - 1) / 2, z = 0, size = 1, turn = flat
        if (time >= 0 && time < END) {
          // Cube i has gone when its share of the time is up.
          const t = time - Math.max(0, lane.seconds * (i + 1) / CUBES - .12)
          if (t > 0) {
            const k = Math.min(1, t / .62)
            x += c.kick[0] * t * (n ? .35 : 1); y += c.kick[1] * t - 9 * t * t; z += c.kick[2] * t
            size = 1 - k * k
            turn = turnBy(c.about, t * c.speed)
          }
        } else if (time >= END) {
          const k = Math.min(1, Math.max(0, (time - END - column / columns * .4 - c.late * .1) / .5))
          size = k ? 1 - (1 - k) ** 3 * (1 - 2.2 * k) : 0
        }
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
