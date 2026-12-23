// Labels that name the cubes where they are. Each one hangs on a point in the scene by a thin line. Where the plates
// go is worked out once for a view, so that nothing overlaps; after that a frame only moves each label with its point.
import { lumps } from './disk.js'
import { project } from './cube.js'

const angles = Array.from({ length: 24 }, (_, i) => i / 24 * 2 * Math.PI)
const reaches = [26, 44, 66, 92, 124, 164, 210]

export function createTags(list, cubes) {
  const tags = [...list.children].map(item => {
    const plate = document.createElement('span')
    plate.append(...item.childNodes)
    const line = document.createElement('i'), dot = document.createElement('u')
    item.append(line, dot, plate)
    const own = item.dataset.lumps.split(' ').map(i => lumps[i])
    const members = cubes.filter(cube => own.includes(cube.lump))
    const middle = key => [0, 1, 2].map(i => members.reduce((sum, cube) => sum + cube[key][i], 0) / members.length)
    const axis = own[0].slide === 'x' ? 0 : own[0].slide === 'z' ? 2 : -1
    const at = middle('home')
    // A drawer is held at the middle of its outer end, on top.
    if (axis >= 0) { at[axis] = Math.max(...members.map(cube => cube.home[axis])) - .1; at[1] += .5 }
    return { item, plate, line, step: Number(item.dataset.step), axis, reach: own[0].reach, at, hang: middle('hang'), shown: -1 }
  })

  const point = (tag, pose, view) => {
    if (tag.step === 3) return project(tag.hang, pose, view)
    const at = [...tag.at]
    const open = Math.min(1, (tag.step === 1 ? pose.out1 : pose.out2) * 1.5)
    at[tag.axis] += tag.reach * (1 - (1 - open) ** 3)
    return project(at, pose, view)
  }

  // looks: the poses and views a step is seen in, from start to finish. keep: rectangles to stay out of.
  function arrange(step, looks, bounds, keep) {
    const drawn = cube => {
      if (step === 3) return cube.hang
      const at = [...cube.home]
      if (cube.slide && cube.level <= step) at[cube.slide === 1 ? 0 : 2] += cube.reach
      return at
    }
    const crowd = looks.map(([pose, view]) => cubes.map(cube => project(drawn(cube), pose, view)))
    // On a small screen a plate covers more cubes, so each one counts for less.
    const weight = looks[0][1].side * looks[0][0].zoom / 820 / looks.length
    const own = tags.filter(tag => tag.step === step)
    for (const tag of own) {
      tag.width = tag.plate.offsetWidth
      tag.height = tag.plate.offsetHeight
      tag.points = looks.map(look => point(tag, ...look))
      // A drawer on the far side is behind the block.
      const [{ yaw }] = looks[0]
      tag.hidden = tag.axis >= 0 && (tag.axis === 0 ? -Math.sin(yaw) : Math.cos(yaw)) < -.1
      tag.options = []
      if (tag.hidden) continue
      for (const reach of reaches) for (const angle of angles) {
        const x = Math.cos(angle), y = Math.sin(angle)
        const cx = x * (reach + tag.width / 2), cy = y * (reach + tag.height / 2)
        const box = { x: cx - tag.width / 2, y: cy - tag.height / 2 }
        // The line ends where it meets the plate.
        const t = Math.max(0, 1 - Math.min(tag.width / 2 / Math.abs(cx || 1e-6), tag.height / 2 / Math.abs(cy || 1e-6)))
        if (Math.hypot(cx, cy) * t < 14) continue
        const option = { ...box, endX: cx * t, endY: cy * t, cost: reach * .7 + Math.max(0, reach - 80) * 1.5 }
        let fits = true
        tag.points.forEach((p, i) => {
          const left = p.x + box.x, top = p.y + box.y, right = left + tag.width, bottom = top + tag.height
          if (left < bounds.left || top < bounds.top || right > bounds.right || bottom > bounds.bottom) fits = false
          if (keep.some(k => left < k.right && right > k.left && top < k.bottom && bottom > k.top)) fits = false
          if (!fits) return
          const near = crowd[i]
          for (let n = 0; n < near.length; n++) {
            const c = near[n]
            if (c.x > left - 6 && c.x < right + 6 && c.y > top - 6 && c.y < bottom + 6) option.cost += (cubes[n].level ? 3 : 1.2) * weight
          }
        })
        if (fits) tag.options.push(option)
      }
      tag.options.sort((a, b) => a.cost - b.cost)
      tag.options.length = Math.min(tag.options.length, 64)
    }
    // Try every order of the labels. Each takes the best place that is left, or the best one above or below its point.
    let best = null
    const known = new Map()
    const apart = (tag, option, other) => {
      let seen = known.get(option)
      if (!seen) known.set(option, seen = new Map())
      if (!seen.has(other.option)) seen.set(other.option, clear(tag, option, other.tag, other.option))
      return seen.get(other.option)
    }
    const settle = (left, placed, cost) => {
      if (best && cost >= best.cost) return
      if (!left.length) { best = { cost, placed }; return }
      for (const tag of left) {
        const rest = left.filter(other => other !== tag)
        const free = tag.options.filter(option => placed.every(other => apart(tag, option, other)))
        const picks = new Set([free[0], free.find(option => option.endY < 0), free.find(option => option.endY > 0)])
        for (const option of picks) if (option) settle(rest, [...placed, { tag, option }], cost + option.cost)
        if (!free.length) settle(rest, placed, cost + 1000)
      }
    }
    settle(own.filter(tag => tag.options.length), [], 0)
    for (const tag of own) {
      const { option } = best?.placed.find(found => found.tag === tag) || {}
      tag.option = option
      tag.shown = -1
      if (!option) continue
      tag.angle = Math.atan2(option.endY, option.endX)
      tag.length = Math.hypot(option.endX, option.endY) / 100
    }
  }

  // Two labels are clear of each other when neither plate, nor its line, touches the other in any of the views.
  function clear(a, optionA, b, optionB) {
    return a.points.every((p, i) => {
      const q = b.points[i], gap = 9
      const ax = p.x + optionA.x, ay = p.y + optionA.y, bx = q.x + optionB.x, by = q.y + optionB.y
      if (ax < bx + b.width + gap && ax + a.width + gap > bx && ay < by + b.height + gap && ay + a.height + gap > by) return false
      const crosses = (from, end, x, y, w, h) => [0, .2, .4, .6, .8, 1].some(t => {
        const lx = from.x + end.endX * t, ly = from.y + end.endY * t
        return lx > x - 6 && lx < x + w + 6 && ly > y - 6 && ly < y + h + 6
      })
      // Which side of one line the ends of the other lie on.
      const side = (o, e, x, y) => e.endX * (y - o.y) - e.endY * (x - o.x)
      if (side(p, optionA, q.x, q.y) * side(p, optionA, q.x + optionB.endX, q.y + optionB.endY) < 0
        && side(q, optionB, p.x, p.y) * side(q, optionB, p.x + optionA.endX, p.y + optionA.endY) < 0) return false
      return !crosses(p, optionA, bx, by, b.width, b.height) && !crosses(q, optionB, ax, ay, a.width, a.height)
    })
  }

  function draw(pose, view, amount) {
    for (const tag of tags) {
      const shown = tag.option ? amount(tag.step) : 0
      if (shown !== tag.shown) {
        tag.shown = shown
        tag.item.style.opacity = Math.min(1, shown * 2.5)
        if (shown) {
          const { x, y, endX, endY } = tag.option, grown = 1 - (1 - Math.min(1, shown * 1.4)) ** 3
          tag.line.style.transform = `rotate(${tag.angle}rad) scaleX(${tag.length * grown})`
          tag.plate.style.transform = `translate(${x - endX * (1 - grown)}px, ${y - endY * (1 - grown)}px)`
          tag.plate.style.opacity = Math.max(0, Math.min(1, shown * 2 - .5))
        }
      }
      if (!shown) continue
      const { x, y } = point(tag, pose, view)
      tag.item.style.transform = `translate3d(${x}px, ${y}px, 0)`
    }
  }
  return { arrange, draw }
}
