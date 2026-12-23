// Small app, sharp tools: one handful of cubes that rebuilds itself into whatever you are reading about.
import { Stage, Spring, paint, turnBy, axis, random, calm } from './blocks.js'
import { paint as colours } from './disk.js'

const ink = { '#': paint(colours.graphite), o: paint(colours.agent), w: paint(colours.bone), b: paint(colours.xcode), y: paint(colours.cache), g: paint(colours.virtual), v: paint(colours.model), p: paint(colours.media) }

// Each picture is a grid of cubes, 13 wide.
const pictures = {
  menu: `
    #############
    .............
    .oo..ooo.ooo.
    ..o..o.o...o.
    ..o..ooo.ooo.
    ..o..o.o.o...
    .ooo.ooo.ooo.`,
  hourly: `
    ....#####....
    ..##.....##..
    .#....o....#.
    .#....o....#.
    #.....o.....#
    #.....ooo...#
    #...........#
    .#.........#.
    .#.........#.
    ..##.....##..
    ....#####....`,
  codex: `
    ############.
    #..........#.
    #bbb.bbb.y.##
    #bbb.bbb.y.##
    #bbb.bbb.y.##
    #..........#.
    ############.`,
  shell: `
    ##...........
    .##..........
    ..##.........
    ...##........
    ..##.........
    .##..........
    ##....ooooooo`,
  bollard: `
    ....#####....
    ...#######...
    ....#####....
    ....ooooo....
    ....#####....
    ....ooooo....
    ....#####....
    ....#####....
    ..#########..`,
  privacy: `
    ....#####....
    ...##...##...
    ...#.....#...
    ...#.....#...
    ..ooooooooo..
    ..oooo#oooo..
    ..oooo#oooo..
    ..ooooooooo..
    ..ooooooooo..`
}

const section = document.querySelector('.more')
const host = section.querySelector('.sculpture')
const lines = [...section.querySelectorAll('.tools li[data-shape]')]
const mark = section.querySelector('.here')

const shapes = lines.map(line => {
  const grid = pictures[line.dataset.shape].trim().split('\n').map(row => row.trim())
  const cells = []
  const wide = grid[0].length
  grid.forEach((row, y) => [...row].forEach((c, x) => { if (c !== '.') cells.push({ x: x - (wide - 1) / 2, y: (grid.length - 1) / 2 - y, colour: ink[c] }) }))
  return cells
})
const COUNT = Math.max(...shapes.map(s => s.length))
const next = random(7)
const cubes = Array.from({ length: COUNT }, () => {
  const stiff = 95 + next() * 60, damp = 15 + next() * 3
  return {
    x: new Spring(0, stiff, damp), y: new Spring(0, stiff, damp), z: new Spring(0, stiff, damp), size: new Spring(0, 200, 24), spin: new Spring(0, 60, 11),
    about: axis(next), late: 0, goal: null, colour: [...ink['#']], want: ink['#']
  }
})
const yaw = new Spring(-.5, 60, 13)
let now = -1

// Hand each place in the next shape to the nearest cube that is still free, so the picture flows into the next one.
function build(index) {
  const free = new Set(cubes)
  shapes[index].forEach(cell => {
    let best = null, score = Infinity
    for (const cube of free) {
      const d = (cube.x.to - cell.x) ** 2 + (cube.y.to - cell.y) ** 2 + (cube.size.to ? 0 : 30)
      if (d < score) { score = d; best = cube }
    }
    free.delete(best)
    best.goal = { ...cell, size: 1 }
    best.late = (cell.x + 6.5) * .016 + next() * .06
  })
  for (const cube of free) { cube.goal = { x: cube.x.to * .6, y: cube.y.to * .6, size: 0 }; cube.late = next() * .1 }
}
function send(cube) {
  const { x, y, size, colour } = cube.goal
  const far = Math.hypot(x - cube.x.at, y - cube.y.at)
  if (cube.size.to === 0 && size) { cube.x.jump(x * .5); cube.y.jump(y * .5); cube.z.jump(-3) }
  cube.x.to = x; cube.y.to = y; cube.z.to = 0; cube.size.to = size
  cube.z.v += Math.min(34, 9 + far * 5)
  cube.spin.v += Math.min(20, far * 3)
  if (colour) cube.want = colour
  cube.goal = null
}
function show(index) {
  if (index === now) return
  const first = now < 0
  now = index
  build(index)
  yaw.to = index % 2 ? .46 : -.46
  mark.style.transform = `translateY(${lines[index].offsetTop}px)`
  if (first || calm()) for (const cube of cubes) {
    const { x, y, size, colour } = cube.goal
    cube.x.jump(x); cube.y.jump(y); cube.z.jump(0); cube.size.jump(size); cube.spin.jump(0)
    if (colour) cube.colour = [...cube.want = colour]
    cube.goal = null
    yaw.jump(yaw.to)
  }
  scene.wake()
}

const scene = {
  host,
  count: COUNT,
  look: { arc: 2, tile: 512, off: .07, ground: { wall: true, size: 8.6, shade: [.07, .07, .08], soft: .9, depth: .42 } },
  frame: { yaw: 0, tilt: 0, centre: [0, 0, 0], reach: 9, distance: 30, back: 2.4, views: [] },
  layout(width, height) {
    scene.frame.views = [{ x: width / 2, y: height / 2, scale: Math.min(width / 17, height / 14.6), target: [0, 0, 0], pitch: .2 }]
  },
  step(dt, blocks) {
    let busy = yaw.step(dt)
    scene.frame.yaw = yaw.at
    cubes.forEach((cube, i) => {
      if (cube.goal) { busy = true; if ((cube.late -= dt) <= 0) send(cube) }
      for (const key of ['x', 'y', 'z', 'size', 'spin']) if (cube[key].step(dt)) busy = true
      const blend = 1 - Math.exp(-dt * 9)
      for (let k = 0; k < 4; k++) cube.colour[k] += (cube.want[k] - cube.colour[k]) * blend
      const size = Math.max(0, cube.size.at)
      blocks.set(i, cube.x.at, cube.y.at, cube.z.at, turnBy(cube.about, cube.spin.at), size, size, size, cube.colour)
    })
    return busy
  }
}

// The line nearest the reading height is the one on show. Pointing at a line, or tapping it, picks it.
let picked = 0
let reading = 0
function read() {
  reading = 0
  if (performance.now() < picked) return
  const box = host.getBoundingClientRect()
  const stacked = box.width > section.offsetWidth * .7
  // Beside the picture, the reading height moves down the screen with the scroll, so the first and last lines get a turn.
  const { top, height } = section.getBoundingClientRect()
  const through = Math.min(1, Math.max(0, -top / Math.max(height - innerHeight, innerHeight * .4)))
  const level = stacked ? box.bottom + (innerHeight - box.bottom) * .18 : innerHeight * (.28 + .5 * through)
  let best = 0, score = Infinity
  lines.forEach((line, i) => {
    const { top, height } = line.getBoundingClientRect()
    const d = Math.abs(top + height / 2 - level)
    if (d < score) { score = d; best = i }
  })
  show(best)
}
const look = () => { reading ||= requestAnimationFrame(read) }
let near = false
new IntersectionObserver(([entry]) => {
  if (entry.isIntersecting === near) return
  near = entry.isIntersecting
  if (near) { addEventListener('scroll', look, { passive: true }); look() } else removeEventListener('scroll', look)
}).observe(section)
lines.forEach((line, i) => {
  const pick = () => { picked = performance.now() + 900; show(i) }
  line.addEventListener('pointerenter', event => { if (event.pointerType === 'mouse') pick() })
  line.addEventListener('click', pick)
  line.addEventListener('focusin', pick)
})
new ResizeObserver(() => { if (now >= 0) mark.style.transform = `translateY(${lines[now].offsetTop}px)` }).observe(section)
const stage = new Stage(scene)
show(0)
export default stage
