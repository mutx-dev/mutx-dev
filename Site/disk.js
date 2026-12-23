// The sample disk: 994 GB, one cube per gigabyte. 812 cubes are used, 182 cells are free.
// Each lump is a bar of cubes. Coordinates are grid cells: x right, y up, z toward the front.

export const SIZE = 994
export const FREE = 182.4

// Decimal GB, the same sample numbers as the app's demo. `trash` items go to the Trash; the rest are deleted for good.
export const levels = [
  { name: 'Sweep', gone: 47.1, trash: 0 },
  { name: 'Deep', gone: 72.8, trash: 5.8 },
  { name: 'MOAB', gone: 72.8, trash: 164.9 }
]

// Paint. Kept cubes are bone or graphite; everything MUTX can take has a colour.
export const paint = {
  bone: '#dcdcd6', graphite: '#2b2d30', agent: '#ff4d00', xcode: '#1c4fe0', cache: '#ffb300',
  virtual: '#0b7a63', media: '#ff9db4', model: '#6c2bd0', app: '#8c1f2b', frame: '#1b1c1e'
}

// box: [x, y, z, width, height, depth]. slide: the face the drawer opens through.
export const lumps = [
  { name: 'Agent worktrees', level: 1, count: 16, colour: 'agent', box: [1, 4, 6, 4, 1, 4], slide: 'z', reach: 3.1 },
  { name: 'Agent worktrees', level: 1, count: 16, colour: 'agent', box: [6, 3, 1, 4, 1, 4], slide: 'x', reach: 3.1 },
  { name: 'DerivedData', level: 1, count: 10, colour: 'xcode', box: [7, 2, 5, 2, 1, 5], slide: 'z', reach: 4 },
  { name: 'Caches and logs', level: 1, count: 5, colour: 'cache', box: [5, 1, 8, 5, 1, 1], slide: 'x', reach: 3.8 },

  { name: 'Toolchains', level: 2, count: 15, colour: 'xcode', box: [1, 2, 7, 5, 1, 3], slide: 'z', reach: 2.2 },
  { name: 'Archives', level: 2, count: 2, colour: 'xcode', box: [7, 1, 9, 2, 1, 1], slide: 'z', reach: .75, trash: true },
  { name: 'Simulators and Docker', level: 2, count: 11, colour: 'virtual', box: [6, 1, 2, 4, 1, 3], slide: 'x', reach: 3.1 },
  { name: 'Screenshots', level: 2, count: 4, colour: 'media', box: [0, 1, 8, 2, 1, 2], slide: 'z', reach: 1.5, trash: true },

  { name: 'Music, movies, downloads', level: 3, count: 69, colour: 'media', box: [5, 5, 5, 5, 3, 5], trash: true },
  { name: 'VM disks', level: 3, count: 27, colour: 'virtual', box: [7, 5, 0, 3, 3, 3], trash: true },
  { name: 'Agent context folders', level: 3, count: 22, colour: 'agent', box: [0, 6, 7, 4, 2, 3], trash: true },
  { name: 'Local AI models', level: 3, count: 19, colour: 'model', box: [6, 3, 5, 4, 2, 3], trash: true },
  { name: 'Device backups', level: 3, count: 12, colour: 'app', box: [1, 8, 1, 4, 1, 3], trash: true },
  { name: 'Large apps', level: 3, count: 10, colour: 'app', box: [0, 7, 0, 5, 1, 2], trash: true }
]

function random(seed) {
  return () => {
    seed = seed + 0x6d2b79f5 | 0
    let t = Math.imul(seed ^ seed >>> 15, 1 | seed)
    t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t
    return ((t ^ t >>> 14) >>> 0) / 4294967296
  }
}

const N = 10
const key = (x, y, z) => x + N * (z + N * y)
const world = (x, y, z) => [x - 4.5, y + .5, z - 4.5]

// Every cube on the disk, plus the bars of the frame that marks its full 994 GB.
export function buildDisk() {
  const next = random(994)
  const cells = new Map()
  lumps.forEach((lump, index) => {
    const [x0, y0, z0, w, h, d] = lump.box
    const inside = []
    for (let y = y0; y < y0 + h; y++) for (let z = z0; z < z0 + d; z++) for (let x = x0; x < x0 + w; x++) inside.push([x, y, z])
    // Outermost cells first, so a lump that does not fill its box is short on the inside, where nobody can see.
    const depth = ([x, y, z]) => (z - z0) + (x0 > 4 ? x - x0 : 0) + (y - y0) * .5
    const back = lump.slide === 'x' ? ([x]) => x : z0 < 3 && !lump.slide ? ([x, y, z]) => x + y - z : depth
    inside.sort((a, b) => back(b) - back(a))
    for (const [x, y, z] of inside.slice(0, lump.count)) {
      if (cells.has(key(x, y, z))) throw new Error('Two lumps share a cell: ' + lump.name)
      cells.set(key(x, y, z), { x, y, z, lump, index })
    }
  })
  let kept = 812 - cells.size
  for (let y = 0; y < N && kept; y++) for (let z = N - 1; z >= 0 && kept; z--) for (let x = 0; x < N && kept; x++) {
    if (cells.has(key(x, y, z))) continue
    cells.set(key(x, y, z), { x, y, z, index: -1 })
    kept--
  }

  // Once everything is gone, what stays packs down: five full layers and a bit, front rows first.
  const slots = []
  for (let y = 0; y < N; y++) for (let z = N - 1; z >= 0; z--) for (let x = 0; x < N; x++) slots.push([x, y, z])
  const stay = [...cells.values()].filter(cell => !cell.lump).sort((a, b) => a.y - b.y || b.z - a.z || a.x - b.x)
  for (let layer = 0; layer * 100 < stay.length; layer++) {
    const row = stay.slice(layer * 100, layer * 100 + 100)
    const free = slots.slice(layer * 100, layer * 100 + row.length)
    for (const cell of row) {
      let best = 0, score = Infinity
      free.forEach(([x, , z], i) => {
        const d = (x - cell.x) ** 2 + (z - cell.z) ** 2
        if (d < score) { score = d; best = i }
      })
      cell.target = free.splice(best, 1)[0]
    }
  }

  const sides = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [-1, 0, 0], [0, -1, 0], [0, 0, -1]]
  const cubes = [...cells.values()].map(cell => {
    const { x, y, z, lump, index } = cell
    let packed = 0, grouped = 0
    sides.forEach(([dx, dy, dz], bit) => {
      const [a, b, c] = [x + dx, y + dy, z + dz]
      const near = a >= 0 && a < N && b >= 0 && c >= 0 && c < N && cells.get(key(a, b, c))
      if (near || b < 0) packed |= 1 << bit
      if (near && near.index === index) grouped |= 1 << bit
    })
    return {
      home: world(x, y, z),
      target: world(...(cell.target || [x, y, z])),
      size: [1, 1, 1],
      seed: [next(), next(), next(), next()],
      level: lump ? lump.level : 0,
      trash: lump?.trash ? 1 : 0,
      slide: lump?.slide === 'x' ? 1 : lump?.slide === 'z' ? 2 : 0,
      reach: lump?.reach || 0,
      delay: lump ? (index % 4) / 3 : 0,
      colour: lump ? lump.colour : y < 3 ? 'graphite' : 'bone',
      packed, grouped, lump
    }
  })
  return cubes
}

export function buildFrame() {
  const t = .09, r = 5.09, top = 9.94 + t / 2
  const bars = []
  for (const a of [-r, r]) {
    for (const b of [-r, r]) bars.push([[a, top / 2, b], [t, top, t]])
    bars.push([[a, top, 0], [t, t, 2 * r + t]], [[0, top, a], [2 * r + t, t, t]])
  }
  return bars.map(([home, size]) => ({
    home, target: home, size, seed: [.5, .5, .5, .5], level: -1, trash: 0, slide: 0, reach: 0, delay: 0,
    colour: 'frame', packed: 0, grouped: 0
  }))
}
