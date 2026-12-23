// What the dock plays. Each function returns { tracks, length, count }: a track is a list of [time, value, curve] for
// one field of the pose, or a function of time. count is when the free space runs, so it lands with the last cube.

const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x))
export const ease = t => t * t * t * (t * (t * 6 - 15) + 10)
const flat = t => t
const out = t => 1 - (1 - t) ** 3
const into = t => t * t * t

export function sample(track, t) {
  if (typeof track === 'function') return track(t)
  if (t <= track[0][0]) return track[0][1]
  for (let i = 1; i < track.length; i++) {
    const [[a, from], [b, to, curve = ease]] = [track[i - 1], track[i]]
    if (t < b) return from + (to - from) * curve((t - a) / (b - a))
  }
  return track.at(-1)[1]
}

const calm = {
  out1: 0, out2: 0, gone1: 0, gone2: 0, trash2: 0, trash3: 0, settle: 0, shock: 0, sweep: 0, core: 0, lift: 0,
  squeeze: 0, dim: 0, glow: 0, front: 0, jolt: 0, drop1: 0, drop2: 0, drop3: 0, undone: 0,
  lit1: 1, lit2: 1, lit3: 1, build: 1, glass: 1, aim: 0, fill1: 1, fill2: 1, fill3: 1, fill4: 1, air: 0
}
const hold = from => Object.fromEntries(Object.entries(from).map(([key, value]) => [key, [[0, value]]]))
// From wherever the picture is to a closed, calm block in the given time.
const close = (from, time) => Object.fromEntries(Object.keys(from).map(key => [key, [[0, from[key]], [time, calm[key] ?? from[key]]]]))
// A knock that shakes the camera and dies away.
const shake = (track, start, size, speed) => t => sample(track, t) + (t > start ? size * Math.exp((start - t) * 6) * Math.sin((t - start) * speed) : 0)

const front = { yaw: -.66, pitch: .34 }
// The whole disk, seen from where every Nuke starts.
export const full = { ...calm, ...front, heart: 4.5, zoom: .95 }

/* A change of scene. Cubes never fly back the way they went: those that are away, or in the air, vanish where they are
   and grow again where they belong, while the rest of the pile makes room. Works between any two pictures. */
const groups = [
  { fill: 'fill1', away: ['gone1', 'sweep', 'core'], drawer: 'out1' },
  { fill: 'fill2', away: ['gone2', 'core'], drawer: 'out2' },
  { fill: 'fill3', away: ['trash2'], drawer: 'out2' },
  { fill: 'fill4', away: ['trash3'] }
]
export function travel(from, to) {
  const moved = groups.map(({ away, fill }) => from[fill] < 1 || away.some(key => Math.abs(from[key] - to[key]) > .02))
  if (moved[1] || moved[2]) moved[1] = moved[2] = true
  const regrown = groups.filter((_, i) => moved[i])
  const swapped = new Set(regrown.flatMap(({ away, drawer }) => drawer ? [...away, drawer] : away))
  // Nothing left to see: start growing at once.
  const bare = regrown.every(({ away, fill }) => from[fill] <= 0 || away.some(key => from[key] >= .97))
  const swap = bare ? 0 : .18
  const length = swap + (regrown.length ? .62 : .5)
  const pose = (a, b, t) => {
    const mixed = ease(clamp(t / length)), pile = ease(clamp(t / (swap + .42)))
    const seen = {}
    for (const key in b) {
      if (swapped.has(key)) seen[key] = t < swap ? a[key] : b[key]
      else seen[key] = a[key] + (b[key] - a[key]) * (/^(drop|undone|settle|lift|front|jolt|glow)/.test(key) ? pile : mixed)
    }
    for (const { fill } of regrown) seen[fill] = t < swap ? a[fill] * (1 - t / swap) : clamp((t - swap) / (length - swap))
    seen.air = Math.max(a.air, a.gone1, a.gone2, a.trash2, a.trash3, a.lift) * (1 - mixed)
    return seen
  }
  return { pose, length }
}
// A Nuke needs a disk that is whole, or at most pulled apart for show.
export const whole = from => from.fill1 * from.fill2 * from.fill3 * from.fill4 === 1 && from.settle + from.sweep + from.core < .01
  && Math.max(from.gone1, from.gone2, from.trash2, from.trash3) < .55

export function nuke(level, from) {
  const blown = from.gone1 + from.trash3 > .01 || from.build < 1
  return [sweep, deep, moab][level - 1](from, blown ? .5 : 0)
}

// Sweep: the drawers slide open and a wind runs along the block.
function sweep(from, a) {
  const open = a + (from.out1 > .9 && !a ? 0 : .34)
  return {
    tracks: {
      ...close(from, a || .3),
      out1: [[0, from.out1], [a || .001, a ? 0 : from.out1], [open, 1, flat]],
      sweep: [[open - .06, 0], [open + 1.14, 1, flat]],
      drop1: [[open + .5, 0], [open + 1.3, 1, flat]],
      glass: [[0, from.glass], [a + .2, 0], [open + 1, 0], [open + 1.5, 1]],
      yaw: [[0, from.yaw], [open + 1.3, front.yaw + .06]],
      pitch: [[0, from.pitch], [open + .6, front.pitch]],
      zoom: [[0, from.zoom], [open, .93], [open + 1.4, .97]]
    },
    length: open + 1.5, count: [open + .12, open + .95]
  }
}

// Deep: the top is raised, both levels spiral into the gap and implode, and the top drops back.
function deep(from, a) {
  const open = a + (from.out2 > .9 && !a ? 0 : .3)
  const pop = open + 1.22
  return {
    tracks: {
      ...close(from, a || .3),
      out1: [[0, from.out1], [a || .001, a ? 0 : from.out1], [open, 1, flat]],
      out2: [[0, from.out2], [a || .001, a ? 0 : from.out2], [open + .05, 1, flat]],
      lift: [[open - .12, 0], [open + .3, 1, out], [pop + .06, 1], [pop + .3, 0, t => t * t], [pop + .37, .045, out], [pop + .45, 0, t => t * t]],
      core: [[open + .06, 0], [pop, 1, flat]],
      heart: [[0, 7.3]],
      trash2: [[open + .1, 0], [open + .8, .5, flat]],
      glow: [[open + .4, 0], [pop - .25, .7], [pop - .02, 3, into], [pop + .3, 0, out]],
      dim: [[open + .3, 0], [pop - .3, .35], [pop, .5], [pop + .2, 0]],
      front: [[pop - .02, 0], [pop + .75, 32, flat]],
      jolt: [[pop - .03, 0], [pop - .02, .065], [pop + .74, .065], [pop + .75, 0]],
      drop2: [[pop + .12, 0], [pop + .85, 1, flat]],
      glass: [[0, from.glass], [a + .2, 0]],
      yaw: [[0, from.yaw], [pop + .5, front.yaw - .06]],
      pitch: shake([[0, from.pitch], [open + .4, .2], [pop + .1, .2], [pop + .6, front.pitch]], pop + .3, .012, 42),
      zoom: [[0, from.zoom], [open + .3, .72], [pop, .78], [pop + .14, .72, out], [pop + .8, .79]],
      aim: [[0, from.aim], [open + .3, 2.3], [pop + .1, 2.3], [pop + .5, 0]]
    },
    length: pop + .87, count: [pop - .3, pop + .02]
  }
}

// MOAB: a breath in, the bang, slow motion, and what is gone for good leaves the picture.
function moab(from, a) {
  const bang = a + .56
  const blast = [[bang, 0], [bang + .18, .31, out], [bang + .62, .5, flat]]
  return {
    tracks: {
      ...close(from, a || .3),
      squeeze: [[a, 0], [bang - .1, 1], [bang - .02, 1.1, flat], [bang + .05, 0, flat]],
      dim: [[a, 0], [bang - .12, 1], [bang, 1], [bang + .05, -.35, flat], [bang + .5, 0]],
      glow: [[a + .1, 0], [bang - .08, .55, into], [bang + .04, 4.5, into], [bang + .3, 1.1, out], [bang + .85, 0]],
      gone1: [...blast, [bang + 1.08, 1, t => t ** 1.6]],
      gone2: [...blast, [bang + 1.08, 1, t => t ** 1.6]],
      trash2: blast, trash3: blast,
      front: [[bang, 0], [bang + .2, 11, out], [bang + .55, 15, flat], [bang + 1.1, 36, flat]],
      jolt: [[bang - .01, 0], [bang, .15], [bang + 1.09, .12, flat], [bang + 1.1, 0, flat]],
      drop3: [[bang + .72, 0], [bang + 1.55, 1, flat]],
      glass: [[0, from.glass], [bang - .02, 1], [bang + .02, 0]],
      yaw: shake([[0, from.yaw], [bang, front.yaw - .05], [bang + 1.5, front.yaw]], bang, .03, 47),
      pitch: shake([[0, from.pitch], [bang, .3], [bang + .2, .37, out], [bang + 1.4, front.pitch]], bang, .035, 38),
      zoom: [[0, from.zoom], [bang, 1.05], [bang + .16, .58, out], [bang + .7, .62, flat], [bang + 1.5, .65]],
      aim: [[0, from.aim], [bang, 0], [bang + .3, 1.6, out]]
    },
    length: bang + 1.57, count: [bang + .04, bang + 1.06]
  }
}

// Empty Trash: what hangs in the air leaves, and the rest packs into level layers.
export function empty(level, from) {
  const tracks = { ...hold(from), trash2: [[0, from.trash2], [.7, level > 1 ? 1 : 0, into]], trash3: [[0, from.trash3], [.7, level > 2 ? 1 : 0, into]] }
  if (level > 2) Object.assign(tracks, {
    settle: [[.5, from.settle], [1.5, 1, flat]],
    zoom: [[0, from.zoom], [1.5, 1]],
    aim: [[0, from.aim], [1.4, 0]],
    glass: [[.9, from.glass], [1.5, 1]]
  })
  else tracks.glass = [[.4, from.glass], [.9, 1]]
  return { tracks, length: level > 2 ? 1.55 : .9, count: [.1, .66] }
}

// Undo: the holes open again, every cube in the Trash comes home and hits its place, and the pile settles around it.
export function undo(level, from) {
  const home = .95
  const back = [home, 0, t => 1 - (1 - t) ** 1.7]
  return {
    tracks: {
      ...hold(from),
      drop2: [[0, from.drop2], [.5, 0]], drop3: [[0, from.drop3], [.5, 0]],
      out2: [[0, from.out2], [home, 0]],
      trash2: [[.12, from.trash2], back], trash3: [[.12, from.trash3], back],
      front: [[home - .06, 0], [home + .7, 32, flat]],
      jolt: [[home - .07, 0], [home - .06, .035], [home + .69, .035], [home + .7, 0]],
      undone: [[home + .02, 0], [home + .75, 1, flat]],
      zoom: [[0, from.zoom], [home, .95, t => t * t], [home + .12, .92, out], [home + .6, .95]],
      aim: [[0, from.aim], [home, 0]],
      glass: [[home, from.glass], [home + .6, 1]]
    },
    length: home + .77, count: [0, home]
  }
}

// Loading: the case rises, the cubes fall in layer by layer, and the drawers slam shut.
export const arrival = rest => ({
  tracks: {
    build: [[0, 0], [1.3, 1, flat]],
    out1: [[.95, 1], [1.4, 0, t => t * t]],
    out2: [[1, 1], [1.5, 0, t => t * t]],
    glass: [[.9, 0], [1.5, 1]],
    yaw: [[0, rest.yaw - .3], [1.55, rest.yaw, out]],
    pitch: [[0, rest.pitch + .07], [1.55, rest.pitch, out]],
    zoom: [[0, .95], [1.55, 1, out]]
  },
  length: 1.55
})
