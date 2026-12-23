// NukeDial.swift's Vortex on a 2D canvas. It draws only when the level changes.
const tau = 2 * Math.PI
const at = (angle, r) => [Math.cos(angle) * r, Math.sin(angle) * r]

export function drawVortex(canvas, power, ticks = true) {
  const ctx = canvas.getContext('2d')
  const energy = Math.min(1, Math.max(0, (power - 1) / 2))
  const turn = .29 + energy * .88
  const radius = canvas.width / 2
  ctx.setTransform(radius, 0, 0, radius, radius, radius)
  ctx.clearRect(-1, -1, 2, 2)
  const halo = ctx.createRadialGradient(0, 0, 0, 0, 0, 1)
  halo.addColorStop(.35, 'rgba(254,74,2,0)')
  halo.addColorStop(.73, `rgba(254,74,2,${.13 + energy * .12})`)
  halo.addColorStop(1, 'rgba(254,74,2,0)')
  ctx.fillStyle = halo
  ctx.fillRect(-1, -1, 2, 2)
  if (ticks) for (const major of [false, true]) {
    ctx.strokeStyle = major ? '#ffffff75' : '#ffffff36'
    ctx.lineWidth = major ? .0065 : .0045
    ctx.beginPath()
    for (let i = 0; i < 120; i++) if ((i % 10 === 0) === major) {
      ctx.moveTo(...at(tau * i / 120, major ? .959 : .977))
      ctx.lineTo(...at(tau * i / 120, .994))
    }
    ctx.stroke()
  }
  const step = tau / 156
  const width = step * (.84 + energy * .1)
  ctx.lineWidth = .0034
  ctx.strokeStyle = '#ffd0983b'
  for (let i = 0; i < 156; i++) {
    const a = i * step
    const angle = a + energy * 1.65
    const ripple = Math.cos(4 * a + power * 1.08) * (1 - energy) + Math.cos(3 * a + power * .8) * energy
    const light = (Math.cos(2 * a - .47 + energy * 1.3) + 1) / 2
    const outer = .85 + (.061 + energy * .027) * ripple + .01 * Math.sin(a * 6 + energy)
    const inner = .658 - .095 * energy + (.022 + .014 * energy) * Math.sin(3 * a + power)
    const end = angle + turn + .105 * ripple
    const begin = at(angle, inner)
    const tip = at(end, outer)
    const curve = [...at(angle + turn * .32, inner + .018), ...at(end - turn * .33, outer + .022), ...tip]
    const shade = ctx.createLinearGradient(...begin, ...tip)
    shade.addColorStop(0, `rgba(255,${97 - 56 * energy + 117 * light},${17 + 61 * light},${.64 + light * .36})`)
    shade.addColorStop(.52, `rgba(255,${66 - 54 * energy + 71 * light},${10 + 18 * light},.98)`)
    shade.addColorStop(1, `rgba(255,${79 - 51 * energy},4,${.29 + light * .69})`)
    ctx.fillStyle = shade
    ctx.beginPath()
    ctx.moveTo(...begin)
    ctx.bezierCurveTo(...curve)
    ctx.bezierCurveTo(...at(end - turn * .33 + width * 1.55, outer + .022), ...at(angle + turn * .32 + width, inner + .018), ...at(angle + width * .72, inner))
    ctx.fill()
    if (light > .72) {
      ctx.beginPath()
      ctx.moveTo(...begin)
      ctx.bezierCurveTo(...curve)
      ctx.stroke()
    }
  }
}
