// One cube per gigabyte, thrown out from behind the app window. A cube's whole flight is a pure function of its
// attributes and the clock, so a frame costs one uniform and one draw call, and nothing runs once they hang still.
// Positions are CSS pixels in the section, y down, z toward the reader.
import { paint as colours } from './disk.js'
import { FINISH, paint } from './blocks.js'

const DEPTH = 1100      // eye to window plane
const NEVER = 1e6
const HANG = 4.2, LEAVE = 1.5, RETURN = 1

const vertex = `#version 300 es
precision highp float;
uniform vec2 uSize, uEye, uMiddle;
uniform float uTime, uUnit, uBlast;
in vec3 aPos, aNor;
in vec3 iFrom, iHang, iWhen;   // iWhen: launch, leave, return
in vec4 iSeed, iColour;
out vec3 vLocal, vFace, vPos;
flat out vec4 vColour;
flat out mat3 vTurn;
mat3 spin(vec3 a, float r) {
  float s = sin(r), c = cos(r), k = 1. - c;
  return mat3(a.x*a.x*k + c, a.y*a.x*k + a.z*s, a.z*a.x*k - a.y*s,
              a.x*a.y*k - a.z*s, a.y*a.y*k + c, a.z*a.y*k + a.x*s,
              a.x*a.z*k + a.y*s, a.y*a.z*k - a.x*s, a.z*a.z*k + c);
}
void main() {
  float age = uTime - iWhen.x, gone = max(0., uTime - iWhen.y) / ${LEAVE.toFixed(1)}, back = clamp((uTime - iWhen.z) * 1.4 - iSeed.y * .4, 0., 1.);
  float out_ = 1. - pow(1. - clamp(age / (.75 + .35 * iSeed.x), 0., 1.), 4.);
  float calm = exp(-1.25 * max(age, 0.));
  vec2 away = normalize(iHang.xy - uMiddle);
  vec3 p = mix(iFrom, iHang, out_);
  p.z += sin(3.14159 * out_) * 150. * iSeed.y;
  p.y += sin(age * 2.6 + iSeed.z * 6.28) * 9. * calm * out_;
  // The blast knocks what stays, and carries off what goes.
  float hit = max(uTime - uBlast, 0.);
  p.xy += away * 34. * (.5 + iSeed.x) * hit * 7. * exp(-5. * hit);
  p += vec3(away * (.55 + .5 * iSeed.y), 1. + iSeed.z) * (gone * .3 + gone * gone) * (520. + 300. * iSeed.x);
  p.z = min(p.z, 860.);
  back = back * back * (3. - 2. * back);
  p = mix(p, iFrom, back);
  float size = uUnit * step(0., age) * step(back, .999) * (1. - smoothstep(.6, 1., gone)) * smoothstep(0., .25, out_);
  mat3 turn = spin(normalize(iSeed.xyz - .5 + .001), iSeed.w * 6.28 + 5. * calm + gone * (2. + 5. * iSeed.y) + back * 2.);
  p += turn * aPos * size * vec3(1, -1, 1);
  vTurn = turn;
  vLocal = aPos; vFace = aNor; vColour = iColour;
  float w = 1. - p.z / ${DEPTH}.;
  vec2 q = uEye * w + (p.xy - uEye);
  vPos = vec3((p.xy - uEye) * vec2(1, -1), p.z);
  gl_Position = vec4((q / uSize * 2. - w) * vec2(1, -1), -p.z / 4000. * w, w);
}`
const fragment = `#version 300 es
precision highp float;
in vec3 vLocal, vFace, vPos;
flat in vec4 vColour;
flat in mat3 vTurn;
out vec4 colour;
` + FINISH + `
void main() {
  // Turn the normal over near the edges, so they catch the light like the moulded cubes elsewhere on the page.
  vec3 f = normalize(vFace);
  vec3 n = vTurn * normalize(f + sign(vLocal) * smoothstep(.43, .5, abs(vLocal)) * (1. - abs(f)) * .9);
  vec3 v = normalize(vec3(0, 0, ${DEPTH}.) - vPos);
  float key = max(0., dot(n, normalize(vec3(-.5, .78, .55)))), fill = max(0., dot(n, normalize(vec3(.8, .1, .6))));
  float light = 1.02 * key + .3 * fill + .24 + .1 * n.y;
  vec3 r = normalize(reflect(-v, n) * 1600. + vPos);
  // The pale blue wall throws a little of itself back.
  vec3 c = finish(vColour, light, .7 + .3 * key, r, max(dot(n, v), 0.)) + vColour.rgb * vec3(.1, .16, .3) * max(0., .4 - n.y);
  colour = vec4(develop(c), 1);
}`

const clamp = (x, low, high) => Math.min(high, Math.max(low, x))

function mesh() {
  const position = [], normal = []
  for (let axis = 0; axis < 3; axis++) for (const side of [-1, 1]) {
    const [u, v] = [(axis + 1) % 3, (axis + 2) % 3]
    for (const [a, b] of side > 0 ? [[-1, -1], [1, -1], [1, 1], [-1, -1], [1, 1], [-1, 1]] : [[-1, -1], [1, 1], [1, -1], [-1, -1], [-1, 1], [1, 1]]) {
      const p = [0, 0, 0], n = [0, 0, 0]
      p[axis] = side / 2; p[u] = a / 2; p[v] = b / 2; n[axis] = side
      position.push(...p); normal.push(...n)
    }
  }
  return [position, normal]
}

// boxes(): { width, height, title, window, middle } in section pixels. The context is made by warm() or the first
// launch, and given back by rest().
export function createCubes(canvas, boxes) {
  let gl, program, uniform, data
  let cubes = [], layout, unit = 30, blast = -NEVER
  let frame = 0, until = 0, detail = 1, slow = 0, last = 0
  const clock = () => performance.now() / 1000
  const instance = [['iFrom', 3], ['iHang', 3], ['iColour', 4], ['iSeed', 4], ['iWhen', 3]]

  function warm() {
    if (gl) return true
    gl = canvas.getContext('webgl2', { antialias: true, powerPreference: 'high-performance' })
    if (!gl) return false
    const mine = canvas
    canvas.addEventListener('webglcontextlost', () => { if (mine === canvas) rest() })
    program = gl.createProgram()
    for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
      const shader = gl.createShader(type)
      gl.shaderSource(shader, source)
      gl.compileShader(shader)
      gl.attachShader(program, shader)
    }
    const slots = ['aPos', 'aNor', ...instance.map(([name]) => name)]
    slots.forEach((name, i) => gl.bindAttribLocation(program, i, name))
    gl.linkProgram(program)
    return true
  }
  // Gives the context back. What still hangs in the air is drawn again by wake().
  function rest() {
    if (!gl) return
    cancelAnimationFrame(frame)
    frame = 0
    const old = canvas, held = gl
    canvas = old.cloneNode()
    gl = uniform = null
    old.replaceWith(canvas)
    held.getExtension('WEBGL_lose_context')?.loseContext()
  }

  function prepare() {
    if (!warm()) return false
    if (uniform) return true
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) { if (!gl.isContextLost()) console.error(gl.getProgramInfoLog(program)); return false }
    uniform = Object.fromEntries(['uSize', 'uEye', 'uMiddle', 'uTime', 'uUnit', 'uBlast'].map(n => [n, gl.getUniformLocation(program, n)]))
    gl.useProgram(program)
    gl.enable(gl.DEPTH_TEST)
    gl.enable(gl.CULL_FACE)
    mesh().forEach((list, slot) => {
      gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer())
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(list), gl.STATIC_DRAW)
      gl.enableVertexAttribArray(slot)
      gl.vertexAttribPointer(slot, 3, gl.FLOAT, false, 0, 0)
    })
    data = gl.createBuffer()
    gl.bindBuffer(gl.ARRAY_BUFFER, data)
    let offset = 0
    instance.forEach(([, size], i) => {
      gl.enableVertexAttribArray(i + 2)
      gl.vertexAttribPointer(i + 2, size, gl.FLOAT, false, 68, offset)
      gl.vertexAttribDivisor(i + 2, 1)
      offset += size * 4
    })
    return true
  }

  // Find a cube a place of its own beside the window: near its edge, clear of the headline, apart from the rest.
  function place(cube, others) {
    const { width, height, title, window: w } = layout
    let best = -Infinity
    for (let tries = 0, found = 0; tries < 400 && found < 14; tries++) {
      const x = Math.random() * width, y = title.top + Math.random() * (height - title.top)
      const dx = Math.max(w.left - x, x - w.right), dy = Math.max(w.top - y, y - w.bottom)
      const edge = dx > 0 && dy > 0 ? Math.hypot(dx, dy) : Math.max(dx, dy)
      if (edge < unit * .1 || x < unit * -.2 || x > width + unit * .2 || y > height - unit * .8) continue
      if (x < title.right + unit * 1.25 && x > title.left - unit * 1.25 && y < title.bottom + unit) continue
      found++
      const z = Math.random() * 230 - 90
      let room = 1e9
      for (const o of others) room = Math.min(room, Math.hypot(o.x - x, o.y - y, (o.z - z) * .8))
      const score = Math.min(room, unit * 2.2) - edge * .12
      if (score > best) { best = score; Object.assign(cube, { x, y, z }) }
    }
    // x and y are where the reader sees it. Undo the perspective to find where it hangs.
    const near = 1 - cube.z / DEPTH, eye = layout.middle
    cube.hang = [eye[0] + (cube.x - eye[0]) * near, eye[1] + (cube.y - eye[1]) * near, cube.z]
    cube.from = [clamp(cube.x, w.left + unit * 3, w.right - unit * 3), clamp(cube.y, w.top + unit * 3, w.bottom - unit * 3), -160]
  }
  function measure() {
    layout = boxes()
    unit = clamp(layout.window.width * .031, 25, 44)
    canvas.style.width = layout.width + 'px'
    canvas.style.height = layout.height + 'px'
  }
  function upload() {
    gl.bindBuffer(gl.ARRAY_BUFFER, data)
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(cubes.flatMap(c => [...c.from, ...c.hang, ...c.colour, ...c.seed, ...c.when])), gl.DYNAMIC_DRAW)
  }
  function draw(now) {
    const scale = Math.min(devicePixelRatio || 1, 2, Math.sqrt(4.2e6 / (layout.width * layout.height))) * detail
    const w = Math.round(layout.width * scale), h = Math.round(layout.height * scale)
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; gl.viewport(0, 0, w, h) }
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    gl.uniform2f(uniform.uSize, layout.width, layout.height)
    gl.uniform2f(uniform.uEye, ...layout.middle)
    gl.uniform2f(uniform.uMiddle, ...layout.middle)
    gl.uniform1f(uniform.uTime, now)
    gl.uniform1f(uniform.uUnit, unit)
    gl.uniform1f(uniform.uBlast, blast)
    gl.drawArraysInstanced(gl.TRIANGLES, 0, 36, cubes.length)
  }
  function tick() {
    frame = 0
    if (!uniform) return
    const now = clock()
    // Fewer pixels, never fewer frames.
    slow = last && now - last > .024 ? slow + 1 : 0
    if (slow > 4 && detail > .4) { detail *= .7; slow = 0 }
    last = now
    if (now < until) { draw(now); frame = requestAnimationFrame(tick); return }
    last = 0
    cubes = cubes.filter(c => c.when[1] === NEVER && c.when[2] === NEVER)
    if (cubes.length) { upload(); return draw(now) }
    rest()
  }
  function wake(seconds) {
    if (!cubes.length) return
    until = Math.max(until, clock() + seconds)
    upload()
    if (!frame) frame = requestAnimationFrame(tick)
  }
  const usable = action => (...args) => { if (prepare()) action(...args) }
  return {
    warm, rest,
    // Back on screen: draw what was left hanging.
    show() { if (cubes.length && !uniform && prepare()) wake(0) },
    // Throw `count` cubes out over `spread` seconds. `run` ties them to the cleanup that Undo or Empty Trash settles.
    launch: usable((count, colour, trash, run, spread) => {
      if (!cubes.length) measure()
      const start = clock()
      for (let i = 0; i < count; i++) {
        const cube = { run, trash, colour: paint(colours[colour]), seed: Array.from({ length: 4 }, Math.random), when: [start + spread * i / count, NEVER, NEVER] }
        place(cube, cubes)
        cubes.push(cube)
      }
      wake(HANG)
    }),
    // The shock from the dial: deleted cubes are gone for good, the rest hang on in the Trash.
    blast: usable((run, delay) => {
      blast = clock() + delay
      for (const c of cubes) if (c.run === run && !c.trash) c.when[1] = blast + c.seed[3] * .16
      wake(delay + HANG)
    }),
    settle: usable((run, empty) => {
      const now = clock()
      for (const c of cubes) if (c.run === run && c.trash) c.when[empty ? 1 : 2] = now + (empty ? c.seed[3] * .35 : 0)
      wake(empty ? LEAVE + .4 : RETURN + .3)
    }),
    clear: usable(() => {
      const now = clock()
      for (const c of cubes) c.when[2] = Math.min(c.when[2], now)
      wake(RETURN + .3)
    }),
    // The page was laid out again: find new places for what is hanging.
    resize() {
      if (!cubes.length || !prepare()) return
      measure()
      cubes.forEach((cube, i) => place(cube, cubes.slice(0, i)))
      wake(0)
    }
  }
}
