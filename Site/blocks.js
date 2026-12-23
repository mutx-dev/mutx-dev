// A small instanced WebGL2 renderer for the scenes below the story. Each cube is 15 numbers: where it is, how far it is
// stretched, how it is turned, its size and its paint. A scene writes them into `cubes` and calls draw. The studio
// lights and the finish match cube.js. The canvas is transparent, so the floor or wall is only the shadow that falls on it.

import { paint as colours } from './disk.js'

const STRIDE = 15
const GRID = [4, 3]

// Linear colour, and how much of it is bare metal under the coat. Bone is ceramic, the frame is steel.
const metal = { [colours.bone]: 0, [colours.graphite]: .55 }
export const paint = hex => [...[1, 3, 5].map(i => {
  const c = parseInt(hex.slice(i, i + 2), 16) / 255
  return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4
}), metal[hex] ?? .38]
export const steel = [.46, .47, .49, 1]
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

// Two layers, as in cube.js: the coloured body, some of it metal, under a thin clear coat, in a room with a softbox
// high on the left, a strip on the right, a bright back wall and a dark floor.
export const FINISH = `
float box(vec3 r, vec3 dir, vec3 side, vec3 up, vec2 size, float soft) {
  float d = dot(r, dir);
  if (d <= 0.) return 0.;
  vec2 q = abs(vec2(dot(r, side), dot(r, up)) / d);
  return smoothstep(size.x + soft, size.x - soft, q.x) * smoothstep(size.y + soft, size.y - soft, q.y);
}
float studio(vec3 r, float rough) {
  return .1 + .34 * smoothstep(-.35 - rough, .7 + rough, r.y)
    + 2.8 * box(r, vec3(-.5012, .6215, .6014), vec3(.7683, 0, .6402), vec3(.3979, .7829, -.4775), vec2(.42, .5), .06 + rough)
    + 1.5 * box(r, vec3(.8987, .3196, .2996), vec3(-.3163, 0, .9487), vec3(-.3, .94, -.1), vec2(.13, .8), .05 + rough * .8)
    + .5 * box(r, vec3(.1, .42, -.9), vec3(1, 0, .11), vec3(0, .9, .42), vec2(1.1, .3), .2 + rough);
}
// light is what falls on the face, seen how much of the room it sees, facing how squarely it meets the eye.
vec3 finish(vec4 paint, float light, float seen, vec3 r, float facing) {
  float m = paint.a, shade = .22 + .78 * seen;
  return paint.rgb * light * (1.2 - .1 * m)
    + mix(vec3(.02), paint.rgb * paint.rgb * .6 + paint.rgb * .5, m) * studio(r, mix(.55, .3, m)) * shade * (.26 + .6 * m)
    + studio(r, .08) * (.04 + .3 * pow(1. - facing, 5.)) * shade;
}
vec3 develop(vec3 c) {
  c = (1. - exp(-1.2 * c)) * 1.12;
  return mix(12.92 * c, 1.055 * pow(max(c, 0.), vec3(1. / 2.4)) - .055, step(.0031308, c));
}
`

const PLACE = `#version 300 es
precision highp float;
uniform mat3 uTable;
in vec3 aPos, aNor;
in vec4 iPlace, iTurn;
in vec3 iSize;       // a negative width cuts the cube along its diagonal
in vec4 iPaint;
vec3 spin(vec3 v) { return v + 2. * cross(iTurn.xyz, cross(iTurn.xyz, v) + iTurn.w * v); }
vec3 place(float grow) {
  vec3 p = aPos;
  if (iSize.x < 0.) p.xy -= max(p.x + p.y, 0.) * .5;
  p = spin(p * abs(iSize) * grow);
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
uniform float uVary;
out vec3 vPos, vNor;
flat out vec4 vPaint;
void main() {
  vPos = place(1.);
  vec3 n = aNor;
  if (iSize.x < 0. && aPos.x + aPos.y > .001 && abs(aNor.z) < .5) n = vec3(.7071, .7071, 0);
  n = spin(n / abs(iSize));
  n.y /= iPlace.w;
  vNor = uTable * n;
  // No two machined parts are the same.
  vec3 seed = fract(float(gl_InstanceID) * vec3(.6180, .7549, .5698)) - .5;
  seed *= uVary;
  vPaint = vec4(iPaint.rgb * (1. + seed.x * .1), iPaint.a);
  vNor = normalize(vNor) + seed * .05;
  gl_Position = look(vPos);
}`
// The shadow test, in hardware where that works. mode is found by probe().
const HELD = mode => mode === 'hardware' ? `
uniform highp sampler2DShadow uShadow;
float held(vec2 q, float z) { return texture(uShadow, vec3(q, z)); }
` : `
uniform highp sampler2D uShadow;
float held(vec2 q, float z) { return ${mode === 'manual' ? 'step(z, texture(uShadow, q).r)' : '1.'}; }
`
const LIGHT = `#version 300 es
precision highp float;
precision highp int;
HELD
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
    sum += held((vec2(i % 4, i / 4) + q + e) / GRID, z);
  }
  return sum / float(n);
}
float noise() { return fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715)))); }
out vec4 colour;
`
const CUBE_FS = LIGHT + `
uniform vec3 uEye, uBounce;
uniform float uOff, uNear;
in vec3 vPos, vNor;
flat in vec4 vPaint;
` + FINISH + `
void main() {
  vec3 n = normalize(vNor), v = normalize(uEye - vPos);
  vec3 from = vPos + n * uOff;
  float angle = noise() * 6.2832, light = 0., open = 0.;
  for (int i = 0; i < 12; i++) {
    float d = dot(n, uDirs[i]);
    if (d <= 0.) continue;
    float p = d * uPower[i];
    open += p;
    light += p * lit(i, from, i < 4 ? uOff : uOff * 2., i < 4 ? 4 : 3, angle);
  }
  float seen = open > 0. ? light / open : 0.;
  light += .02 + .1 * max(-n.y, 0.) + .055 * (1. - abs(n.y));
  // The studio is close, so what a face reflects drifts across the scene. The coloured ground throws a little back.
  vec3 r = normalize(reflect(-v, n) * uNear + vPos);
  vec3 c = finish(vPaint, light, seen, r, max(dot(n, v), 0.)) + vPaint.rgb * uBounce * (.55 - .45 * n.y);
  colour = vec4(develop(c) + (noise() - .5) / 255., 1);
}`
// The shadow on the ground is soft, so it is worked out once per frame on a small square instead of on every pixel.
const POOL = 448
const GROUND = `#version 300 es
precision highp float;
uniform vec4 uGround;   // centre, half size. A floor lies at y = 0, a wall stands at z = 0.
uniform float uWall;
in vec2 aCorner;
vec3 ground() {
  vec2 p = aCorner * uGround.w;
  return uGround.xyz + mix(vec3(p.x, 0, p.y), vec3(p.x, -p.y, 0), uWall);
}
`
const POOL_VS = GROUND + `
out vec3 vPos;
void main() {
  vPos = ground();
  gl_Position = vec4(aCorner, 0, 1);
}`
const GROUND_VS = GROUND + VIEW + `
out vec2 vAt;
void main() {
  vAt = aCorner * .5 + .5;
  gl_Position = look(ground());
}`
const GROUND_FS = `#version 300 es
precision highp float;
uniform sampler2D uPool;
uniform vec3 uShade;
in vec2 vAt;
out vec4 colour;
void main() {
  // Sixteen texels in four reads, which smooths out the noise in the pool.
  vec2 e = vec2(1. / float(textureSize(uPool, 0).x));
  float shade = (texture(uPool, vAt + e.xx).r + texture(uPool, vAt - e.xx).r
    + texture(uPool, vAt + vec2(e.x, -e.x)).r + texture(uPool, vAt - vec2(e.x, -e.x)).r) / 4.;
  if (shade <= 0.) discard;
  float noise = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715))));
  shade = clamp(shade + (noise - .5) / 255., 0., 1.);
  colour = vec4(uShade * shade, shade);
}`
const POOL_FS = LIGHT + `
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
    light += d * lit(i, vPos + n * .02, i < 4 ? uSoft : uSoft * 2.8, i < 4 ? 16 : 10, angle);
  }
  colour = vec4((1. - light / full) * uDepth * edge);
}`

// A cube with turned edges. `arc` is the number of steps around each edge.
function geometry(arc, bevel = .06, half = .494) {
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

function depthMap(gl, width, height, mode) {
  const map = gl.createTexture()
  gl.bindTexture(gl.TEXTURE_2D, map)
  gl.texStorage2D(gl.TEXTURE_2D, 1, gl.DEPTH_COMPONENT24, width, height)
  const smooth = mode === 'hardware' ? 'LINEAR' : 'NEAREST'
  for (const [key, value] of [['MIN_FILTER', smooth], ['MAG_FILTER', smooth], ['WRAP_S', 'CLAMP_TO_EDGE'], ['WRAP_T', 'CLAMP_TO_EDGE'],
    ['COMPARE_MODE', mode === 'hardware' ? 'COMPARE_REF_TO_TEXTURE' : 'NONE'], ['COMPARE_FUNC', 'LEQUAL']]) gl.texParameteri(gl.TEXTURE_2D, gl['TEXTURE_' + key], gl[value])
  const target = gl.createFramebuffer()
  gl.bindFramebuffer(gl.FRAMEBUFFER, target)
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, map, 0)
  gl.drawBuffers([gl.NONE])
  gl.readBuffer(gl.NONE)
  return { map, target }
}
function compile(gl, names, vertex, fragment) {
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

// Some iOS environments answer every hardware shadow lookup with "in shade", which turns the scene black. Draw a plane
// halfway into a small depth map and ask for one point in front of it and one behind. The answer holds for the page.
let shadows = null
function probe(gl) {
  if (shadows) return shadows
  const vertex = '#version 300 es\nvoid main() { gl_Position = vec4(vec2(gl_VertexID & 1, gl_VertexID >> 1) * 4. - 1., 0, 1); }'
  const works = mode => {
    const { map, target } = depthMap(gl, 4, 4, mode)
    const plane = compile(gl, [], vertex, DEPTH_FS)
    const ask = compile(gl, [], vertex, `#version 300 es
precision highp float;
${HELD(mode)}
out vec4 answer;
void main() { answer = vec4(held(vec2(.5), .4), held(vec2(.5), .6), 0, 1); }`)
    const out = gl.createTexture(), picture = gl.createFramebuffer()
    gl.viewport(0, 0, 4, 4)
    gl.enable(gl.DEPTH_TEST)
    gl.clear(gl.DEPTH_BUFFER_BIT)
    gl.useProgram(plane)
    gl.drawArrays(gl.TRIANGLES, 0, 3)
    gl.disable(gl.DEPTH_TEST)
    gl.activeTexture(gl.TEXTURE1)
    gl.bindTexture(gl.TEXTURE_2D, out)
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, 1, 1)
    gl.activeTexture(gl.TEXTURE0)
    gl.bindFramebuffer(gl.FRAMEBUFFER, picture)
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, out, 0)
    gl.viewport(0, 0, 1, 1)
    gl.useProgram(ask)
    gl.drawArrays(gl.TRIANGLES, 0, 3)
    const answer = new Uint8Array(4)
    gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, answer)
    for (const p of [plane, ask]) gl.deleteProgram(p)
    for (const t of [map, out]) gl.deleteTexture(t)
    for (const f of [target, picture]) gl.deleteFramebuffer(f)
    return answer[0] > 200 && answer[1] < 50
  }
  const found = ['hardware', 'manual'].find(works) || 'none'
  if (!gl.isContextLost()) shadows = found
  return found
}

// look: { arc, tile, ground: null | { wall, size, shade, soft, depth }, bounce, off, near, vary }
export async function createBlocks(canvas, count, look) {
  const gl = canvas.getContext('webgl2', { alpha: true, antialias: true, premultipliedAlpha: true })
  if (!gl) return null
  const { arc = 2, tile = 512, ground = null, bounce = [0, 0, 0], off = .05, near = 26, vary = 1 } = look
  const mode = probe(gl)

  const names = ['aPos', 'aNor', 'iPlace', 'iTurn', 'iSize', 'iPaint', 'aCorner']
  const program = (vertex, fragment) => compile(gl, names, vertex, fragment.replace('HELD', HELD(mode)))
  const programs = { depth: program(DEPTH_VS, DEPTH_FS), cube: program(CUBE_VS, CUBE_FS) }
  if (ground) Object.assign(programs, { pool: program(POOL_VS, POOL_FS), ground: program(GROUND_VS, GROUND_FS) })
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
  const parts = [[2, 4, 0], [3, 4, 4], [4, 3, 8], [5, 4, 11]]
  for (const [slot] of parts) { gl.enableVertexAttribArray(slot); gl.vertexAttribDivisor(slot, 1) }
  const from = first => { for (const [slot, size, at] of parts) gl.vertexAttribPointer(slot, size, gl.FLOAT, false, STRIDE * 4, (first * STRIDE + at) * 4) }
  buffer(index, gl.ELEMENT_ARRAY_BUFFER)
  const plane = gl.createVertexArray()
  gl.bindVertexArray(plane)
  buffer(new Float32Array([-1, 1, 1, 1, -1, -1, 1, -1]))
  gl.enableVertexAttribArray(6)
  gl.vertexAttribPointer(6, 2, gl.FLOAT, false, 0, 0)

  let pool
  const { target } = depthMap(gl, GRID[0] * tile, GRID[1] * tile, mode)

  for (const name of ground ? ['cube', 'pool'] : ['cube']) {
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
  gl.uniform1f(uniforms.cube.uNear, near)
  gl.uniform1f(uniforms.cube.uVary, vary)
  if (ground) {
    gl.useProgram(programs.pool)
    gl.uniform1f(uniforms.pool.uWall, ground.wall ? 1 : 0)
    gl.uniform1f(uniforms.pool.uSoft, ground.soft)
    gl.uniform1f(uniforms.pool.uDepth, ground.depth)
    gl.useProgram(programs.ground)
    gl.uniform1i(uniforms.ground.uPool, 1)
    gl.uniform3fv(uniforms.ground.uShade, ground.shade)
    gl.uniform1f(uniforms.ground.uWall, ground.wall ? 1 : 0)
    gl.activeTexture(gl.TEXTURE1)
    gl.bindTexture(gl.TEXTURE_2D, gl.createTexture())
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.R8, POOL, POOL)
    for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, key, value)
    pool = gl.createFramebuffer()
    gl.bindFramebuffer(gl.FRAMEBUFFER, pool)
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, gl.getParameter(gl.TEXTURE_BINDING_2D), 0)
    gl.activeTexture(gl.TEXTURE0)
  }
  gl.enable(gl.CULL_FACE)
  gl.enable(gl.DEPTH_TEST)

  // Write cube i. turn is a quaternion, colour comes from paint(). A negative sx makes a wedge.
  function set(i, x, y, z, turn, sx, sy, sz, colour, stretch = 1) {
    const o = i * STRIDE
    cubes[o] = x; cubes[o + 1] = y; cubes[o + 2] = z; cubes[o + 3] = stretch
    cubes[o + 4] = turn[0]; cubes[o + 5] = turn[1]; cubes[o + 6] = turn[2]; cubes[o + 7] = turn[3]
    cubes[o + 8] = sx < 0 ? sx : Math.max(sx, 1e-4); cubes[o + 9] = Math.max(sy, 1e-4); cubes[o + 10] = Math.max(sz, 1e-4)
    cubes[o + 11] = colour[0]; cubes[o + 12] = colour[1]; cubes[o + 13] = colour[2]; cubes[o + 14] = colour[3]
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
        if (ground) {
          gl.bindFramebuffer(gl.FRAMEBUFFER, pool)
          gl.viewport(0, 0, POOL, POOL)
          gl.clearColor(0, 0, 0, 0)
          gl.clear(gl.COLOR_BUFFER_BIT)
          gl.useProgram(programs.pool)
          gl.bindVertexArray(plane)
          gl.uniform3fv(uniforms.pool.uCentre, middle)
          gl.uniform1f(uniforms.pool.uReach, reach)
          gl.uniform4f(uniforms.pool.uGround, 0, 0, -back, ground.size)
          gl.disable(gl.CULL_FACE)
          gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
          gl.enable(gl.CULL_FACE)
        }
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

/* ---- A stage: one canvas, one loop. It draws while something moves, and stops offscreen and at rest. More than a
   screen away it gives its WebGL context back, so a phone never holds one for every scene on the page. ---- */

const still = matchMedia('(prefers-reduced-motion: reduce)')
export const calm = () => still.matches

// scene: { host, count, look, layout(width, height), step(dt, blocks) -> true while moving, frame, arrive(), arriveOn, arriveAt }
export class Stage {
  constructor(scene) {
    this.scene = scene
    this.host = scene.host
    this.blocks = null
    this.sharp = Math.min(devicePixelRatio || 1, 2)
    this.raf = this.last = this.slow = this.turn = 0
    this.visible = this.arrived = false
    this.tick = this.tick.bind(this)
    scene.wake = () => this.wake()
    document.addEventListener('visibilitychange', () => this.wake())
    new ResizeObserver(() => this.measure()).observe(this.host)
    const section = this.host.closest('section')
    new IntersectionObserver(([entry]) => { this.visible = entry.isIntersecting; this.wake() }).observe(section)
    new IntersectionObserver(([entry]) => { entry.isIntersecting ? this.start() : this.release() }, { rootMargin: '100% 0px' }).observe(section)
    // The scene plays once, when it is properly on screen.
    if (!scene.arrive) return
    const seen = new IntersectionObserver(entries => {
      if (!entries.some(e => e.isIntersecting)) return
      seen.disconnect()
      this.arrived = true
      this.greet()
    }, { rootMargin: scene.arriveAt || '-30% 0px -30% 0px' })
    seen.observe(scene.arriveOn || this.host)
  }
  async start() {
    if (this.blocks || this.starting) return
    const turn = this.starting = ++this.turn
    const canvas = this.canvas = this.host.querySelector('canvas')
    canvas.addEventListener('webglcontextlost', event => {
      if (canvas !== this.canvas) return
      event.preventDefault()
      this.blocks = null
      this.host.classList.remove('live')
    })
    canvas.addEventListener('webglcontextrestored', () => { if (canvas === this.canvas) this.start() })
    let blocks = null
    try { blocks = await createBlocks(canvas, this.scene.count, this.scene.look) } catch (error) { console.error(error) }
    if (turn !== this.turn) return
    this.starting = 0
    if (!(this.blocks = blocks)) return
    this.measure()
    this.greet()
  }
  // The picture stands in for the canvas. A fresh canvas is ready for when the reader comes back.
  release() {
    if (!this.canvas) return
    this.turn++
    this.starting = 0
    this.blocks = null
    cancelAnimationFrame(this.raf)
    this.raf = 0
    this.host.classList.remove('live')
    const old = this.canvas
    this.canvas = null
    old.replaceWith(old.cloneNode())
    old.getContext('webgl2')?.getExtension('WEBGL_lose_context')?.loseContext()
  }
  greet() {
    if (!this.arrived || this.greeted || !this.blocks) return
    this.greeted = true
    this.scene.arrive?.()
    this.wake()
  }
  measure() {
    if (!this.blocks) return
    this.width = this.canvas.offsetWidth
    this.height = this.canvas.offsetHeight
    if (!this.width) return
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
    if (!this.visible || !this.blocks) return this.raf = 0
    const gap = this.last ? now - this.last : 8
    if (gap > 24) this.slow++; else this.slow = Math.max(0, this.slow - .5)
    if (this.slow > 24 && this.sharp > 1) { this.sharp = Math.max(1, this.sharp - .5); this.slow = 0 }
    this.last = now
    // A scene may call wake() from its own step. raf is still set then, so there is only ever one loop.
    this.raf = this.render(Math.min(gap / 1000, .1)) ? requestAnimationFrame(this.tick) : 0
  }
}
