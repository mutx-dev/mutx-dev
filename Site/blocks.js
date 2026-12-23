// A small instanced WebGL2 renderer for the scenes below the story. Each cube is 14 numbers: where it is, how far it is
// stretched, how it is turned, its size and its paint. A scene writes them into `cubes` and calls draw. The studio
// lights match cube.js. The canvas is transparent, so the floor or wall is only the shadow that falls on it.

const STRIDE = 14
const GRID = [4, 3]

export const paint = hex => [1, 3, 5].map(i => {
  const c = parseInt(hex.slice(i, i + 2), 16) / 255
  return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4
})
const unit = v => { const l = Math.hypot(...v); return v.map(c => c / l) }
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]

// Four samples of the big softbox, eight of the white room.
const lights = [
  [-.62, 1.15, .62, .62], [-.38, 1.3, .5, .62], [-.72, 1.25, .34, .62], [-.45, 1.1, .82, .62],
  [.95, .75, .5, .34], [.35, .6, 1, .36], [-.4, .5, 1, .32], [-1, .55, .3, .26],
  [.9, .6, -.5, .24], [0, .7, -1, .2], [-.8, .7, -.7, .2], [.1, 1, .12, .5]
].map(([x, y, z, power]) => ({ dir: unit([x, y, z]), power: power * .42 }))
const rights = lights.map(({ dir }) => unit(cross([0, 1, .001], dir)))
const ups = lights.map(({ dir }, i) => cross(dir, rights[i]))

const PLACE = `#version 300 es
precision highp float;
uniform mat3 uTable;
in vec3 aPos, aNor;
in vec4 iPlace, iTurn;
in vec3 iSize, iPaint;
vec3 spin(vec3 v) { return v + 2. * cross(iTurn.xyz, cross(iTurn.xyz, v) + iTurn.w * v); }
vec3 place(float grow) {
  vec3 p = spin(aPos * iSize * grow);
  p.y *= iPlace.w;
  return uTable * (p + iPlace.xyz);
}
`
const VIEW = `
uniform vec4 uFrame;   // centre in clip space, clip units per world unit
uniform vec3 uTarget;
uniform vec3 uCamera;  // sin and cos of pitch, distance
vec4 look(vec3 p) {
  p -= uTarget;
  float y = p.y * uCamera.y - p.z * uCamera.x;
  float z = p.y * uCamera.x + p.z * uCamera.y;
  float w = 1. - z / uCamera.z;
  return vec4(p.x * uFrame.z + uFrame.x * w, y * uFrame.w + uFrame.y * w, (w - 1.) * 1.1 * w, w);
}
`
const DEPTH_VS = PLACE + `
uniform vec3 uRight, uUp, uDir, uCentre;
uniform float uReach;
void main() {
  vec3 p = place(.98) - uCentre;
  gl_Position = vec4(dot(p, uRight) / uReach, dot(p, uUp) / uReach, -dot(p, uDir) / 90., 1);
}`
const DEPTH_FS = `#version 300 es
precision mediump float;
void main() {}`
const CUBE_VS = PLACE + VIEW + `
out vec3 vPos, vNor, vPaint, vLocal;
void main() {
  vPos = place(1.);
  vec3 n = spin(aNor / iSize);
  n.y /= iPlace.w;
  vNor = uTable * n;
  vPaint = iPaint;
  vLocal = aPos;
  gl_Position = look(vPos);
}`
const LIGHT = `#version 300 es
precision highp float;
precision highp int;
uniform highp sampler2DShadow uShadow;
uniform vec3 uRights[12], uUps[12], uDirs[12], uCentre;
uniform float uPower[12];
uniform float uReach, uTile;
const vec2 GRID = vec2(4, 3);
// Average of n taps on a disc around the shadow map cell of light i.
float lit(int i, vec3 p, float radius, int n, float angle) {
  p -= uCentre;
  vec2 q = vec2(dot(p, uRights[i]), dot(p, uUps[i])) / uReach * .5 + .5;
  if (q.x < .02 || q.y < .02 || q.x > .98 || q.y > .98) return 1.;
  float z = -dot(p, uDirs[i]) / 90. * .5 + .5;
  radius = max(radius / uReach * .5, 1. / uTile);
  q = clamp(q, radius + .002, .998 - radius);
  float sum = 0.;
  for (int k = 0; k < n; k++) {
    float a = float(k) * 2.39996 + angle;
    vec2 e = sqrt((float(k) + .5) / float(n)) * radius * vec2(cos(a), sin(a));
    sum += texture(uShadow, vec3((vec2(i % 4, i / 4) + q + e) / GRID, z));
  }
  return sum / float(n);
}
float noise() { return fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715)))); }
out vec4 colour;
`
const CUBE_FS = LIGHT + `
uniform vec3 uEye, uBounce;
uniform float uOff;
in vec3 vPos, vNor, vPaint, vLocal;
float box(vec3 r, vec3 dir, vec3 side, vec3 up, vec2 size, float soft) {
  float d = dot(r, dir);
  if (d <= 0.) return 0.;
  vec2 q = abs(vec2(dot(r, side), dot(r, up)) / d);
  return smoothstep(size.x + soft, size.x - soft, q.x) * smoothstep(size.y + soft, size.y - soft, q.y);
}
void main() {
  vec3 n = normalize(vNor), v = normalize(uEye - vPos);
  vec3 from = vPos + n * uOff;
  float angle = noise() * 6.2832, light = 0., key = 0.;
  for (int i = 0; i < 12; i++) {
    float d = dot(n, uDirs[i]);
    if (d <= 0.) continue;
    float seen = lit(i, from, i < 4 ? uOff : uOff * 2., i < 4 ? 4 : 3, angle);
    light += d * uPower[i] * seen;
    if (i < 4) key += seen * .25;
  }
  light += .05 + .1 * max(-n.y, 0.) + .05 * (1. - abs(n.y));
  vec3 r = reflect(-v, normalize(n + vec3(vLocal.xy, 0) * .035));
  float fresnel = .045 + .5 * pow(1. - max(dot(n, v), 0.), 5.);
  float shine = box(r, normalize(vec3(-.5, .62, .6)), normalize(vec3(.77, 0, .64)), normalize(vec3(.4, .78, -.48)), vec2(.42, .5), .3) * 3.4 * (.25 + .75 * key)
    + box(r, normalize(vec3(.9, .32, .3)), normalize(vec3(-.32, 0, .95)), vec3(0, 1, 0), vec2(.16, .9), .16) * 1.6
    + .35 * smoothstep(-.1, .8, r.y);
  // The coloured ground throws a little of itself back.
  vec3 c = vPaint * (light + uBounce * (.55 - .45 * n.y)) + shine * fresnel;
  c = c * (1. + c * .1) / (1. + c * .18);
  c = mix(12.92 * c, 1.055 * pow(max(c, 0.), vec3(1. / 2.4)) - .055, step(.0031308, c));
  colour = vec4(c + (noise() - .5) / 255., 1);
}`
const GROUND_VS = `#version 300 es
precision highp float;
` + VIEW + `
uniform vec4 uGround;   // centre, half size. A floor lies at y = 0, a wall stands at z = 0.
uniform float uWall;
in vec2 aCorner;
out vec3 vPos;
void main() {
  vec2 p = aCorner * uGround.w;
  vPos = uGround.xyz + mix(vec3(p.x, 0, p.y), vec3(p.x, -p.y, 0), uWall);
  gl_Position = look(vPos);
}`
const GROUND_FS = LIGHT + `
uniform vec3 uShade;
uniform vec4 uGround;
uniform float uWall, uSoft, uDepth;
in vec3 vPos;
void main() {
  vec3 n = mix(vec3(0, 1, 0), vec3(0, 0, 1), uWall);
  float edge = smoothstep(uGround.w, uGround.w * .6, length(vPos - uGround.xyz));
  if (edge <= 0.) discard;
  float angle = noise() * 6.2832, light = 0., full = 0.;
  for (int i = 0; i < 12; i++) {
    float d = dot(n, uDirs[i]) * uPower[i];
    if (d <= 0.) continue;
    full += d;
    light += d * lit(i, vPos + n * .02, i < 4 ? uSoft : uSoft * 2.8, i < 4 ? 7 : 5, angle);
  }
  float shade = (1. - light / full) * uDepth * edge;
  shade = clamp(shade + (noise() - .5) / 255., 0., 1.);
  colour = vec4(uShade * shade, shade);
}`

// A cube with turned edges. `arc` is the number of steps around each edge.
function geometry(arc, bevel = .075, half = .494) {
  const inner = half - bevel
  const line = []
  for (let i = arc; i > 0; i--) line.push(-inner - bevel * Math.tan(i / arc * Math.PI / 4))
  line.push(-inner, inner)
  for (let i = 1; i <= arc; i++) line.push(inner + bevel * Math.tan(i / arc * Math.PI / 4))
  const position = [], normal = [], index = [], n = line.length
  for (let axis = 0; axis < 3; axis++) for (const side of [-1, 1]) {
    const base = position.length / 3
    for (const b of line) for (const a of line) {
      const p = [0, 0, 0]
      p[axis] = side * half; p[(axis + 1) % 3] = a; p[(axis + 2) % 3] = b
      const core = p.map(c => Math.min(inner, Math.max(-inner, c)))
      const out = unit(p.map((c, i) => c - core[i]))
      position.push(...core.map((c, i) => c + out[i] * bevel))
      normal.push(...out)
    }
    for (let y = 0; y < n - 1; y++) for (let x = 0; x < n - 1; x++) {
      const q = base + y * n + x
      index.push(...(side > 0 ? [q, q + 1, q + n + 1, q, q + n + 1, q + n] : [q, q + n + 1, q + 1, q, q + n, q + n + 1]))
    }
  }
  return { position: new Float32Array(position), normal: new Float32Array(normal), index: new Uint16Array(index) }
}

// look: { arc, tile, ground: null | { wall, size, shade, soft, depth }, bounce, off }
export async function createBlocks(canvas, count, look) {
  const gl = canvas.getContext('webgl2', { alpha: true, antialias: true, premultipliedAlpha: true })
  if (!gl) return null
  const { arc = 2, tile = 512, ground = null, bounce = [0, 0, 0], off = .05 } = look

  const names = ['aPos', 'aNor', 'iPlace', 'iTurn', 'iSize', 'iPaint', 'aCorner']
  const program = (vertex, fragment) => {
    const p = gl.createProgram()
    for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
      const shader = gl.createShader(type)
      gl.shaderSource(shader, source)
      gl.compileShader(shader)
      gl.attachShader(p, shader)
    }
    names.forEach((name, i) => gl.bindAttribLocation(p, i, name))
    gl.linkProgram(p)
    return p
  }
  const programs = { depth: program(DEPTH_VS, DEPTH_FS), cube: program(CUBE_VS, CUBE_FS) }
  if (ground) programs.ground = program(GROUND_VS, GROUND_FS)
  const parallel = gl.getExtension('KHR_parallel_shader_compile')
  if (parallel) while (!gl.isContextLost() && Object.values(programs).some(p => !gl.getProgramParameter(p, parallel.COMPLETION_STATUS_KHR))) {
    await new Promise(done => setTimeout(done, 16))
  }
  const uniforms = {}
  for (const [name, p] of Object.entries(programs)) {
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
      if (!gl.isContextLost()) console.error(name, gl.getProgramInfoLog(p), ...gl.getAttachedShaders(p).map(s => gl.getShaderInfoLog(s)))
      return null
    }
    uniforms[name] = new Proxy({}, { get: (cache, key) => cache[key] ??= gl.getUniformLocation(p, key) })
  }

  const buffer = (data, target = gl.ARRAY_BUFFER, usage = gl.STATIC_DRAW) => {
    const b = gl.createBuffer()
    gl.bindBuffer(target, b)
    gl.bufferData(target, data, usage)
    return b
  }
  const { position, normal, index } = geometry(arc)
  const vao = gl.createVertexArray()
  gl.bindVertexArray(vao)
  for (const [slot, data] of [[0, position], [1, normal]]) {
    buffer(data)
    gl.enableVertexAttribArray(slot)
    gl.vertexAttribPointer(slot, 3, gl.FLOAT, false, 0, 0)
  }
  const cubes = new Float32Array(count * STRIDE)
  const live = buffer(cubes, gl.ARRAY_BUFFER, gl.DYNAMIC_DRAW)
  const parts = [[2, 4, 0], [3, 4, 4], [4, 3, 8], [5, 3, 11]]
  for (const [slot] of parts) { gl.enableVertexAttribArray(slot); gl.vertexAttribDivisor(slot, 1) }
  const from = first => { for (const [slot, size, at] of parts) gl.vertexAttribPointer(slot, size, gl.FLOAT, false, STRIDE * 4, (first * STRIDE + at) * 4) }
  buffer(index, gl.ELEMENT_ARRAY_BUFFER)
  const plane = gl.createVertexArray()
  gl.bindVertexArray(plane)
  buffer(new Float32Array([-1, 1, 1, 1, -1, -1, 1, -1]))
  gl.enableVertexAttribArray(6)
  gl.vertexAttribPointer(6, 2, gl.FLOAT, false, 0, 0)

  const shadow = gl.createTexture()
  gl.bindTexture(gl.TEXTURE_2D, shadow)
  gl.texStorage2D(gl.TEXTURE_2D, 1, gl.DEPTH_COMPONENT24, GRID[0] * tile, GRID[1] * tile)
  for (const [key, value] of [['MIN_FILTER', 'LINEAR'], ['MAG_FILTER', 'LINEAR'], ['WRAP_S', 'CLAMP_TO_EDGE'], ['WRAP_T', 'CLAMP_TO_EDGE'],
    ['COMPARE_MODE', 'COMPARE_REF_TO_TEXTURE'], ['COMPARE_FUNC', 'LEQUAL']]) gl.texParameteri(gl.TEXTURE_2D, gl['TEXTURE_' + key], gl[value])
  const target = gl.createFramebuffer()
  gl.bindFramebuffer(gl.FRAMEBUFFER, target)
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, shadow, 0)
  gl.drawBuffers([gl.NONE])
  gl.readBuffer(gl.NONE)

  for (const name of Object.keys(programs).slice(1)) {
    const u = uniforms[name]
    gl.useProgram(programs[name])
    gl.uniform1i(u.uShadow, 0)
    gl.uniform1f(u.uTile, tile)
    gl.uniform3fv(u.uRights, rights.flat())
    gl.uniform3fv(u.uUps, ups.flat())
    gl.uniform3fv(u.uDirs, lights.flatMap(l => l.dir))
    gl.uniform1fv(u.uPower, lights.map(l => l.power))
  }
  gl.useProgram(programs.cube)
  gl.uniform3fv(uniforms.cube.uBounce, bounce)
  gl.uniform1f(uniforms.cube.uOff, off)
  if (ground) {
    gl.useProgram(programs.ground)
    gl.uniform3fv(uniforms.ground.uShade, ground.shade)
    gl.uniform1f(uniforms.ground.uWall, ground.wall ? 1 : 0)
    gl.uniform1f(uniforms.ground.uSoft, ground.soft)
    gl.uniform1f(uniforms.ground.uDepth, ground.depth)
  }
  gl.enable(gl.CULL_FACE)
  gl.enable(gl.DEPTH_TEST)

  // Write cube i. turn is a quaternion, colour is linear.
  function set(i, x, y, z, turn, sx, sy, sz, colour, stretch = 1) {
    const o = i * STRIDE
    cubes[o] = x; cubes[o + 1] = y; cubes[o + 2] = z; cubes[o + 3] = stretch
    cubes[o + 4] = turn[0]; cubes[o + 5] = turn[1]; cubes[o + 6] = turn[2]; cubes[o + 7] = turn[3]
    cubes[o + 8] = Math.max(sx, 1e-4); cubes[o + 9] = Math.max(sy, 1e-4); cubes[o + 10] = Math.max(sz, 1e-4)
    cubes[o + 11] = colour[0]; cubes[o + 12] = colour[1]; cubes[o + 13] = colour[2]
  }

  // frame: { width, height, sharp, yaw, tilt, centre, reach, distance, views }. A view: { x, y, scale, target, pitch }
  // puts a world point at x, y on the canvas, with scale CSS pixels to one cube. first and count pick its cubes.
  // back is how far behind the middle the wall stands.
  function draw({ width, height, sharp, yaw = 0, tilt = 0, centre, reach, distance = 30, back = 0, views }) {
    const w = Math.round(width * sharp), h = Math.round(height * sharp)
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h }
    gl.bindBuffer(gl.ARRAY_BUFFER, live)
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, cubes)
    const [s, c, t, k] = [Math.sin(yaw), Math.cos(yaw), Math.sin(tilt), Math.cos(tilt)]
    const table = [c, 0, -s, s * t, k, c * t, s * k, -t, c * k]
    const place = (u, middle) => {
      gl.uniformMatrix3fv(u.uTable, false, table)
      gl.uniform3fv(u.uCentre, middle)
      gl.uniform1f(u.uReach, reach)
    }
    let drawn = null
    views.forEach((view, i) => {
      const { first = 0, count: many = count, middle = centre } = view
      if (first !== drawn) {
        drawn = first
        gl.bindFramebuffer(gl.FRAMEBUFFER, target)
        gl.depthMask(true)
        gl.disable(gl.BLEND)
        gl.viewport(0, 0, GRID[0] * tile, GRID[1] * tile)
        gl.clear(gl.DEPTH_BUFFER_BIT)
        gl.useProgram(programs.depth)
        gl.bindVertexArray(vao)
        gl.bindBuffer(gl.ARRAY_BUFFER, live)
        from(first)
        place(uniforms.depth, middle)
        lights.forEach(({ dir }, l) => {
          gl.viewport(l % 4 * tile, (l >> 2) * tile, tile, tile)
          gl.uniform3fv(uniforms.depth.uRight, rights[l])
          gl.uniform3fv(uniforms.depth.uUp, ups[l])
          gl.uniform3fv(uniforms.depth.uDir, dir)
          gl.drawElementsInstanced(gl.TRIANGLES, index.length, gl.UNSIGNED_SHORT, 0, many)
        })
      }
      gl.bindFramebuffer(gl.FRAMEBUFFER, null)
      gl.viewport(0, 0, w, h)
      gl.depthMask(true)
      gl.disable(gl.BLEND)
      gl.clearColor(0, 0, 0, 0)
      gl.clear(gl.DEPTH_BUFFER_BIT | (i ? 0 : gl.COLOR_BUFFER_BIT))
      const { target: at, pitch = .34, scale } = view
      const [sin, cos] = [Math.sin(pitch), Math.cos(pitch)]
      const look = u => {
        gl.uniform4f(u.uFrame, view.x / width * 2 - 1, 1 - view.y / height * 2, scale / width * 2, scale / height * 2)
        gl.uniform3fv(u.uTarget, at)
        gl.uniform3f(u.uCamera, sin, cos, distance)
      }
      gl.useProgram(programs.cube)
      gl.bindVertexArray(vao)
      place(uniforms.cube, middle)
      look(uniforms.cube)
      gl.uniform3f(uniforms.cube.uEye, at[0], at[1] + sin * distance, at[2] + cos * distance)
      gl.drawElementsInstanced(gl.TRIANGLES, index.length, gl.UNSIGNED_SHORT, 0, many)
      if (!ground) return
      gl.useProgram(programs.ground)
      gl.bindVertexArray(plane)
      gl.uniform3fv(uniforms.ground.uCentre, middle)
      gl.uniform1f(uniforms.ground.uReach, reach)
      gl.uniform4f(uniforms.ground.uGround, 0, 0, -back, ground.size)
      look(uniforms.ground)
      gl.depthMask(false)
      gl.enable(gl.BLEND)
      gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
    })
  }
  return { set, draw }
}

/* ---- Quaternions, springs ---- */

export const flat = [0, 0, 0, 1]
export const turnBy = ([x, y, z], angle) => { const s = Math.sin(angle / 2); return [x * s, y * s, z * s, Math.cos(angle / 2)] }
export const times = (a, b) => [
  a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
  a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
  a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
  a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2]
]
export const axis = random => unit([random() - .5, random() - .5, random() - .5 + .001])
export { unit }
export function random(seed) {
  return () => {
    seed = seed + 0x6d2b79f5 | 0
    let t = Math.imul(seed ^ seed >>> 15, 1 | seed)
    t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t
    return ((t ^ t >>> 14) >>> 0) / 4294967296
  }
}
// A damped spring that can be sent somewhere else at any moment without a jump.
export class Spring {
  constructor(at, stiff = 260, damp = 22) { this.at = this.to = at; this.v = 0; this.stiff = stiff; this.damp = damp }
  step(dt) {
    for (let left = dt; left > 0; left -= 1 / 240) {
      const h = Math.min(left, 1 / 240)
      this.v += ((this.to - this.at) * this.stiff - this.v * this.damp) * h
      this.at += this.v * h
    }
    if (Math.abs(this.v) < .002 && Math.abs(this.to - this.at) < .0005) { this.at = this.to; this.v = 0; return false }
    return true
  }
  jump(to) { this.at = this.to = to; this.v = 0 }
}

/* ---- A stage: one canvas, one loop. It draws while something moves, and stops offscreen and at rest. ---- */

const still = matchMedia('(prefers-reduced-motion: reduce)')
export const calm = () => still.matches
export const stages = []

// scene: { host, count, look, layout(width, height), step(dt, blocks) -> true while moving, frame, arrive(), arriveAt }
export class Stage {
  constructor(scene) {
    this.scene = scene
    this.host = scene.host
    this.canvas = this.host.querySelector('canvas')
    this.blocks = null
    this.sharp = Math.min(devicePixelRatio || 1, 2)
    this.raf = this.last = this.slow = 0
    this.visible = this.arrived = false
    this.tick = this.tick.bind(this)
    scene.wake = () => this.wake()
    stages.push(this)
    this.start()
    this.canvas.addEventListener('webglcontextlost', event => { event.preventDefault(); this.blocks = null; this.host.classList.remove('live') })
    this.canvas.addEventListener('webglcontextrestored', () => this.start())
    document.addEventListener('visibilitychange', () => this.wake())
    new ResizeObserver(() => this.measure()).observe(this.canvas)
    new IntersectionObserver(([entry]) => { this.visible = entry.isIntersecting; this.wake() }).observe(this.canvas)
    // The scene plays once, when its middle is properly on screen.
    const seen = new IntersectionObserver(entries => {
      if (!entries.some(e => e.isIntersecting)) return
      seen.disconnect()
      this.arrived = true
      this.greet()
    }, { rootMargin: scene.arriveAt || '-30% 0px -30% 0px' })
    seen.observe(scene.arriveOn || this.canvas)
  }
  async start() {
    try { this.blocks = await createBlocks(this.canvas, this.scene.count, this.scene.look) } catch { this.blocks = null }
    if (!this.blocks) return
    this.measure()
    this.greet()
  }
  greet() {
    if (!this.arrived || this.greeted || !this.blocks) return
    this.greeted = true
    this.scene.arrive?.()
    this.wake()
  }
  measure() {
    this.width = this.canvas.offsetWidth
    this.height = this.canvas.offsetHeight
    if (!this.width || !this.blocks) return
    this.scene.layout(this.width, this.height)
    this.render(0)
    this.host.classList.add('live')
    this.wake()
  }
  render(dt) {
    const busy = this.scene.step(dt, this.blocks)
    this.blocks.draw({ width: this.width, height: this.height, sharp: this.sharp, ...this.scene.frame })
    return busy
  }
  wake() {
    if (!this.raf && this.visible && !document.hidden && this.blocks && this.width) { this.last = 0; this.raf = requestAnimationFrame(this.tick) }
  }
  tick(now) {
    this.raf = 0
    if (!this.visible || !this.blocks) return
    const gap = this.last ? now - this.last : 8
    if (gap > 24) this.slow++; else this.slow = Math.max(0, this.slow - .5)
    if (this.slow > 24 && this.sharp > 1) { this.sharp = Math.max(1, this.sharp - .5); this.slow = 0 }
    this.last = now
    if (this.render(Math.min(gap / 1000, .1))) this.raf = requestAnimationFrame(this.tick)
  }
}
