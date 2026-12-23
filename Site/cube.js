// Instanced WebGL2 renderer for the disk. Every cube's position is worked out on the GPU from its attributes and
// one small pose, so a frame costs the CPU a few uniforms and draw calls. The canvas is transparent: the floor is
// only its shadow, and the page shows through.
import { paint } from './disk.js'

// Everything that can move. Each frame is a pure function of this object.
export const rest = {
  out1: 0, out2: 0,                       // drawers open, by level
  gone1: 0, gone2: 0, trash2: 0, trash3: 0, // 0 in place, .5 hanging in the air, 1 off the disk
  lit1: 1, lit2: 1, lit3: 1,              // colour, or plain bone when out of focus
  shock: 0, settle: 0,
  yaw: -.62, pitch: .36, zoom: 1
}

const TILES = [4, 3]
const TILE = 512

const linear = hex => [1, 3, 5].map(i => {
  const c = parseInt(hex.slice(i, i + 2), 16) / 255
  return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4
})
const unit = v => { const l = Math.hypot(...v); return v.map(c => c / l) }
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]

// Studio lights: a large softbox high on the left (four samples) and a white room (eight samples).
// Each has its own shadow map, so soft shadows and occlusion follow the cubes wherever they fly.
const lights = [
  [-.62, 1.15, .62, .62], [-.38, 1.3, .5, .62], [-.72, 1.25, .34, .62], [-.45, 1.1, .82, .62],
  [.95, .75, .5, .34], [.35, .6, 1, .36], [-.4, .5, 1, .32], [-1, .55, .3, .26],
  [.9, .6, -.5, .24], [0, .7, -1, .2], [-.8, .7, -.7, .2], [.1, 1, .12, .5]
].map(([x, y, z, power]) => ({ dir: unit([x, y, z]), power: power * .42 }))

const SHARED = `#version 300 es
precision highp float;
precision highp int;
uniform float uYaw, uSettle, uShock;
uniform vec2 uOut;
uniform vec3 uGone, uTrash;
in vec3 iHome, iTarget, iSize;
in vec4 iSeed;
in vec4 iKind;   // level, trash, slide axis, reach
in vec4 iLook;   // colour index, packed mask, grouped mask, delay

float ease(float t) { t = clamp(t, 0., 1.); return t * t * (3. - 2. * t); }
float slideOut() {
  float lv = iKind.x;
  if (lv < .5 || lv > 2.5) return 0.;
  float o = lv < 1.5 ? uOut.x : uOut.y;
  float t = clamp(o * 1.5 - iLook.w * .5, 0., 1.);
  return 1. - pow(1. - t, 3.);
}
mat3 spin(vec3 a, float r) {
  float s = sin(r), c = cos(r), k = 1. - c;
  return mat3(a.x*a.x*k + c, a.y*a.x*k + a.z*s, a.z*a.x*k - a.y*s,
              a.x*a.y*k - a.z*s, a.y*a.y*k + c, a.z*a.y*k + a.x*s,
              a.x*a.z*k + a.y*s, a.y*a.z*k - a.x*s, a.z*a.z*k + c);
}
// World position of a corner. free is 0 for a packed cube and 1 for one in the air.
vec3 place(vec3 corner, out mat3 turn, out float free) {
  int lv = int(iKind.x + .5);
  vec3 p = iHome;
  vec3 axis = iKind.z < .5 ? vec3(0) : iKind.z < 1.5 ? vec3(1, 0, 0) : vec3(0, 0, 1);
  float size = 1.;
  turn = mat3(1.);
  free = 0.;
  if (iKind.x > .5) {
    p += axis * iKind.w * slideOut();
    float g = iKind.y > .5 ? uTrash[lv - 1] : uGone[lv - 1];
    if (g > 0.) {
      float a = clamp(g * 2.5 - iSeed.w * .25, 0., 1.);
      float b = clamp((g * 2. - 1.) * 1.35 - iSeed.x * .35, 0., 1.);
      float burst = 1. - pow(1. - a, 4.);
      // Hang: the lattice swells, so neighbours drift apart instead of through one another. Then away.
      vec3 way = normalize(p - vec3(0, 3, 0)) + (iSeed.xyz - .5) * .5;
      float wide = lv == 3 ? 1.95 : 1.55;
      vec3 hang = p * vec3(wide, 1.55, wide) + (iSeed.xyz - .5) * vec3(.8, .6, .8) + axis * .3;
      p = mix(p, hang, burst) + (way + vec3(0, .5, 0)) * b * b * 24.;
      turn = spin(normalize(iSeed.xyz - .5 + .001), burst * (iSeed.w * 3.2 + .5) + b * b * 5.);
      size = 1. - smoothstep(.35, 1., b);
      free = burst;
    }
  } else if (iKind.x > -.5) {
    float t = ease(uSettle * 1.45 - iSeed.x * .45);
    p = mix(p, iTarget, t);
    p.y += sin(t * 3.14159) * .35 * step(.01, distance(iHome, iTarget));
    vec3 c = vec3(0, 0, 0);
    p = c + (p - c) * (1. + uShock * (.75 + .5 * iSeed.y));
    free = clamp(uShock * 6., 0., 1.);
  }
  float s = sin(uYaw), c = cos(uYaw);
  mat3 table = mat3(c, 0, -s, 0, 1, 0, s, 0, c);
  turn = table * turn;
  return table * p + turn * (corner * iSize * size);
}
`
const DEPTH_VS = SHARED + `
uniform vec3 uRight, uUp, uDir;
uniform float uReach;
in vec3 aPos;
void main() {
  mat3 turn; float free;
  vec3 p = place(aPos * .97, turn, free) - vec3(0, 4, 0);
  gl_Position = vec4(dot(p, uRight) / uReach, dot(p, uUp) / uReach, -dot(p, uDir) / 60., 1);
}`
const DEPTH_FS = `#version 300 es
precision mediump float;
void main() {}`

const VIEW = `
uniform vec4 uFrame;    // where the picture's square sits in clip space: centre, half size
uniform vec4 uCamera;   // sin and cos of pitch, distance, focal length
const float AIM = 4.6;
vec4 look(vec3 p) {
  p.y -= AIM;
  float y = p.y * uCamera.y - p.z * uCamera.x;
  float z = p.y * uCamera.x + p.z * uCamera.y;
  float w = uCamera.z - z;
  return vec4(p.x * uCamera.w * uFrame.z + uFrame.x * w, y * uCamera.w * uFrame.w + uFrame.y * w, (w - uCamera.z) / 45. * w, w);
}
`
const CUBE_VS = SHARED + VIEW + `
uniform vec3 uPaint[16];
uniform vec3 uLit;
in vec3 aPos, aNor;
out vec3 vPos, vNor, vLocal, vFace, vPaint;
flat out vec3 vMin, vMax;
out float vFree;
vec3 bits(float mask, int from) {
  int m = int(mask + .5) >> from;
  return vec3(m & 1, m >> 1 & 1, m >> 2 & 1);
}
void main() {
  mat3 turn; float free;
  vPos = place(aPos, turn, free);
  vNor = turn * aNor;
  vLocal = aPos;
  vFace = aNor;
  vFree = free;
  float open = step(.02, slideOut());
  vMax = mix(bits(iLook.y, 0), bits(iLook.z, 0), open);
  vMin = mix(bits(iLook.y, 3), bits(iLook.z, 3), open);
  int lv = int(iKind.x + .5);
  vec3 colour = uPaint[int(iLook.x + .5)];
  // Out of focus, a cube takes the neutral of the layer it sits in.
  if (iKind.x > .5) colour = mix(uPaint[iHome.y < 3. ? 1 : 0], colour, uLit[lv - 1]);
  vPaint = colour * (1. + (iSeed.z - .5) * .07);
  gl_Position = look(vPos);
}`
const LIGHT = `
uniform highp sampler2DShadow uShadow;
uniform vec3 uRights[12], uUps[12], uDirs[12];
uniform float uPower[12];
uniform float uReach;
const vec2 GRID = vec2(4, 3);
float lit(int i, vec3 p) {
  p.y -= 4.;
  vec2 q = vec2(dot(p, uRights[i]), dot(p, uUps[i])) / uReach * .5 + .5;
  if (q.x < .01 || q.y < .01 || q.x > .99 || q.y > .99) return 1.;
  float z = -dot(p, uDirs[i]) / 60. * .5 + .5;
  vec2 cell = vec2(i % 4, i / 4);
  vec2 t = (cell + q) / GRID;
  vec2 e = (i < 4 ? 1.1 : 2.2) / (GRID * ${TILE}.);
  return .25 * (texture(uShadow, vec3(t + e * vec2(-.4, -1), z)) + texture(uShadow, vec3(t + e * vec2(1, -.4), z))
    + texture(uShadow, vec3(t + e * vec2(.4, 1), z)) + texture(uShadow, vec3(t + e * vec2(-1, .4), z)));
}
float dither() { return fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715)))) - .5; }
`
const CUBE_FS = `#version 300 es
precision highp float;
precision highp int;
uniform vec4 uCamera;
in vec3 vPos, vNor, vLocal, vFace, vPaint;
flat in vec3 vMin, vMax;
in float vFree;
out vec4 colour;
` + LIGHT + `
// A softbox seen in the satin finish.
float box(vec3 r, vec3 dir, vec3 side, vec3 up, vec2 half_, float soft) {
  float d = dot(r, dir);
  if (d <= 0.) return 0.;
  vec2 q = abs(vec2(dot(r, side), dot(r, up)) / d);
  return smoothstep(half_.x + soft, half_.x - soft, q.x) * smoothstep(half_.y + soft, half_.y - soft, q.y);
}
void main() {
  vec3 n = normalize(vNor);
  vec3 eye = vec3(0, 4.6 + uCamera.x * uCamera.z, uCamera.y * uCamera.z);
  vec3 v = normalize(eye - vPos);

  // Lights and their shadows. Start a little off the surface so a face never shades itself.
  vec3 from = vPos + n * .07;
  float light = 0., key = 0.;
  for (int i = 0; i < 12; i++) {
    float d = dot(n, uDirs[i]);
    if (d <= 0.) continue;
    float seen = lit(i, from);
    light += d * uPower[i] * seen;
    if (i < 4) key += seen * .25;
  }
  light += .05 + .1 * max(-n.y, 0.) + .05 * (1. - abs(n.y));

  // The seam between two touching cubes is dark. Exposed edges stay clean and catch the light.
  vec3 f = normalize(vFace);
  vec3 near_ = mix(vMin, vMax, step(0., vLocal)) * (1. - vFree);
  vec3 edge = smoothstep(.41, .497, abs(vLocal)) * near_ * (1. - f * f * .9);
  light *= (1. - .72 * edge.x) * (1. - .72 * edge.y) * (1. - .72 * edge.z);

  vec3 r = reflect(-v, normalize(n + vec3(vLocal.xy, 0) * .035));
  float fresnel = .045 + .5 * pow(1. - max(dot(n, v), 0.), 5.);
  float shine = box(r, normalize(vec3(-.5, .62, .6)), normalize(vec3(.77, 0, .64)), normalize(vec3(.4, .78, -.48)), vec2(.42, .5), .3) * 3.4 * (.25 + .75 * key)
    + box(r, normalize(vec3(.9, .32, .3)), normalize(vec3(-.32, 0, .95)), vec3(0, 1, 0), vec2(.16, .9), .16) * 1.6
    + .35 * smoothstep(-.1, .8, r.y);
  float seam = (1. - edge.x) * (1. - edge.y) * (1. - edge.z);

  vec3 c = vPaint * light + shine * fresnel * seam;
  c = c * (1. + c * .1) / (1. + c * .18);
  c = mix(12.92 * c, 1.055 * pow(max(c, 0.), vec3(1. / 2.4)) - .055, step(.0031308, c));
  colour = vec4(c + dither() / 255., 1);
}`
const FLOOR_VS = `#version 300 es
precision highp float;
` + VIEW + `
in vec2 aFloor;
out vec3 vPos;
void main() { vPos = vec3(aFloor.x, 0, aFloor.y); gl_Position = look(vPos); }`
const FLOOR_FS = `#version 300 es
precision highp float;
precision highp int;
in vec3 vPos;
out vec4 colour;
` + LIGHT + `
// The floor is one flat plane, so it can afford a wide, turned kernel that melts the lights into one another.
float soft(int i, vec3 p, float angle) {
  p.y -= 4.;
  vec2 q = vec2(dot(p, uRights[i]), dot(p, uUps[i])) / uReach * .5 + .5;
  if (q.x < .02 || q.y < .02 || q.x > .98 || q.y > .98) return 1.;
  float z = -dot(p, uDirs[i]) / 60. * .5 + .5;
  vec2 t = (vec2(i % 4, i / 4) + q) / GRID;
  float radius = (i < 4 ? .3 : .85) / uReach * .5;
  float sum = 0.;
  for (int k = 0; k < 10; k++) {
    float a = float(k) * 2.39996 + angle;
    sum += texture(uShadow, vec3(t + sqrt((float(k) + .5) / 10.) * radius * vec2(cos(a), sin(a)) / GRID, z));
  }
  return sum * .1;
}
void main() {
  float angle = (dither() + .5) * 6.2832;
  float light = 0., full = 0.;
  for (int i = 0; i < 12; i++) {
    float d = uDirs[i].y * uPower[i];
    full += d;
    light += d * soft(i, vPos + vec3(0, .02, 0), angle);
  }
  float shade = 1. - light / full;
  shade *= .86 * smoothstep(17., 9., length(vPos.xz));
  shade = clamp(shade + dither() / 255., 0., 1.);
  colour = vec4(vec3(.075, .075, .085) * shade, shade);
}`

// A cube with rounded edges: six faces, twelve bevels, eight corners. Normals are the faces' own, so the bevels
// shade as if they were turned on a lathe.
function geometry(half, bevel) {
  const position = [], normal = [], index = []
  const inner = half - bevel
  const at = {}
  for (let axis = 0; axis < 3; axis++) for (const side of [-1, 1]) {
    const [u, v] = [(axis + 1) % 3, (axis + 2) % 3]
    const base = position.length / 3
    for (const [a, b] of [[-1, -1], [1, -1], [1, 1], [-1, 1]]) {
      const p = [0, 0, 0], n = [0, 0, 0], sign = [0, 0, 0]
      p[axis] = side * half; p[u] = a * inner; p[v] = b * inner
      n[axis] = side
      sign[axis] = side; sign[u] = a; sign[v] = b
      at[axis + ':' + sign] = position.length / 3
      position.push(...p); normal.push(...n)
    }
    index.push(...(side > 0 ? [0, 1, 2, 0, 2, 3] : [0, 2, 1, 0, 3, 2]).map(i => base + i))
  }
  // Wind each extra triangle so that it faces out.
  const face = (a, b, c) => {
    const [p, q, r] = [a, b, c].map(i => position.slice(i * 3, i * 3 + 3))
    const n = cross(q.map((x, i) => x - p[i]), r.map((x, i) => x - p[i]))
    const out = n[0] * (p[0] + q[0] + r[0]) + n[1] * (p[1] + q[1] + r[1]) + n[2] * (p[2] + q[2] + r[2])
    index.push(...(out > 0 ? [a, b, c] : [a, c, b]))
  }
  for (let axis = 0; axis < 3; axis++) {
    const [u, v] = [(axis + 1) % 3, (axis + 2) % 3]
    for (const a of [-1, 1]) for (const b of [-1, 1]) {
      const s = along => { const k = [0, 0, 0]; k[axis] = along; k[u] = a; k[v] = b; return k }
      const [p, q, r, t] = [at[u + ':' + s(-1)], at[u + ':' + s(1)], at[v + ':' + s(1)], at[v + ':' + s(-1)]]
      face(p, q, r); face(p, r, t)
    }
  }
  for (const x of [-1, 1]) for (const y of [-1, 1]) for (const z of [-1, 1]) {
    const s = [x, y, z]
    face(at['0:' + s], at['1:' + s], at['2:' + s])
  }
  return { position: new Float32Array(position), normal: new Float32Array(normal), index: new Uint16Array(index) }
}

// Resolves to a renderer, or null when WebGL2 is missing.
export async function createRenderer(canvas, instances, solidShape = geometry) {
  const gl = canvas.getContext('webgl2', { alpha: true, antialias: true, premultipliedAlpha: true, powerPreference: 'high-performance' })
  if (!gl) return null

  const names = ['aPos', 'aNor', 'iHome', 'iTarget', 'iSize', 'iSeed', 'iKind', 'iLook', 'aFloor']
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
  const programs = { depth: program(DEPTH_VS, DEPTH_FS), cube: program(CUBE_VS, CUBE_FS), floor: program(FLOOR_VS, FLOOR_FS) }

  // Let the driver compile off the main thread where it can.
  const parallel = gl.getExtension('KHR_parallel_shader_compile')
  if (parallel) while (!gl.isContextLost() && Object.values(programs).some(p => !gl.getProgramParameter(p, parallel.COMPLETION_STATUS_KHR))) {
    await new Promise(done => setTimeout(done, 16))
  }
  const uniforms = {}
  for (const [name, p] of Object.entries(programs)) {
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
      console.error(name, gl.getProgramInfoLog(p), ...gl.getAttachedShaders(p).map(s => gl.getShaderInfoLog(s)))
      return null
    }
    uniforms[name] = new Proxy({}, { get: (cache, key) => cache[key] ??= gl.getUniformLocation(p, key) })
  }

  const buffer = (data, target = gl.ARRAY_BUFFER) => {
    const b = gl.createBuffer()
    gl.bindBuffer(target, b)
    gl.bufferData(target, data, gl.STATIC_DRAW)
  }
  const attribute = (slot, size, data, each) => {
    buffer(data)
    gl.enableVertexAttribArray(slot)
    gl.vertexAttribPointer(slot, size, gl.FLOAT, false, 0, 0)
    gl.vertexAttribDivisor(slot, each ? 1 : 0)
  }
  // The frame is drawn but casts no shadow. Its bars come last.
  const solid = instances.filter(c => c.level >= 0).length
  const colours = Object.keys(paint)
  const pack = read => new Float32Array(instances.flatMap(read))
  const shape = (half, bevel) => {
    const { position, normal, index } = solidShape(half, bevel)
    const vao = gl.createVertexArray()
    gl.bindVertexArray(vao)
    attribute(0, 3, position)
    attribute(1, 3, normal)
    attribute(2, 3, pack(c => c.home), true)
    attribute(3, 3, pack(c => c.target), true)
    attribute(4, 3, pack(c => c.size), true)
    attribute(5, 4, pack(c => c.seed), true)
    attribute(6, 4, pack(c => [c.level, c.trash, c.slide, c.reach]), true)
    attribute(7, 4, pack(c => [colours.indexOf(c.colour), c.packed, c.grouped, c.delay]), true)
    buffer(index, gl.ELEMENT_ARRAY_BUFFER)
    return { vao, count: index.length }
  }
  const cube = shape(.492, .065)
  const floor = gl.createVertexArray()
  gl.bindVertexArray(floor)
  attribute(8, 2, new Float32Array([-17, 17, 17, 17, -17, -17, 17, -17]))

  const shadow = gl.createTexture()
  gl.bindTexture(gl.TEXTURE_2D, shadow)
  gl.texStorage2D(gl.TEXTURE_2D, 1, gl.DEPTH_COMPONENT24, TILES[0] * TILE, TILES[1] * TILE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_MODE, gl.COMPARE_REF_TO_TEXTURE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_FUNC, gl.LEQUAL)
  const target = gl.createFramebuffer()
  gl.bindFramebuffer(gl.FRAMEBUFFER, target)
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, shadow, 0)
  gl.drawBuffers([gl.NONE])
  gl.readBuffer(gl.NONE)

  const rights = lights.map(({ dir }) => unit(cross([0, 1, .001], dir)))
  const ups = lights.map(({ dir }, i) => cross(dir, rights[i]))
  for (const name of ['cube', 'floor']) {
    const u = uniforms[name]
    gl.useProgram(programs[name])
    gl.uniform1i(u.uShadow, 0)
    gl.uniform3fv(u.uRights, rights.flat())
    gl.uniform3fv(u.uUps, ups.flat())
    gl.uniform3fv(u.uDirs, lights.flatMap(l => l.dir))
    gl.uniform1fv(u.uPower, lights.map(l => l.power))
  }
  gl.useProgram(programs.cube)
  gl.uniform3fv(uniforms.cube.uPaint, Object.values(paint).flatMap(linear))
  gl.enable(gl.CULL_FACE)

  const move = (u, pose, reach) => {
    gl.uniform1f(u.uYaw, pose.yaw)
    gl.uniform1f(u.uSettle, pose.settle)
    gl.uniform1f(u.uShock, pose.shock)
    gl.uniform2f(u.uOut, pose.out1, pose.out2)
    gl.uniform3f(u.uGone, pose.gone1, pose.gone2, 0)
    gl.uniform3f(u.uTrash, 0, pose.trash2, pose.trash3)
    gl.uniform1f(u.uReach, reach)
  }

  // view: the canvas in CSS pixels, and the centre and side of the square the picture is framed in.
  function draw(pose, view, scale) {
    const width = Math.round(view.width * scale), height = Math.round(view.height * scale)
    if (canvas.width !== width || canvas.height !== height) { canvas.width = width; canvas.height = height }
    const wide = Math.max(pose.gone1, pose.gone2, pose.trash2, pose.trash3)
    const reach = 11.5 + 7 * Math.min(1, wide * 5)

    gl.bindFramebuffer(gl.FRAMEBUFFER, target)
    gl.enable(gl.DEPTH_TEST)
    gl.depthMask(true)
    gl.disable(gl.BLEND)
    gl.viewport(0, 0, TILES[0] * TILE, TILES[1] * TILE)
    gl.clear(gl.DEPTH_BUFFER_BIT)
    gl.useProgram(programs.depth)
    gl.bindVertexArray(cube.vao)
    move(uniforms.depth, pose, reach)
    lights.forEach(({ dir }, i) => {
      gl.viewport(i % 4 * TILE, (i / 4 | 0) * TILE, TILE, TILE)
      gl.uniform3fv(uniforms.depth.uRight, rights[i])
      gl.uniform3fv(uniforms.depth.uUp, ups[i])
      gl.uniform3fv(uniforms.depth.uDir, dir)
      gl.drawElementsInstanced(gl.TRIANGLES, cube.count, gl.UNSIGNED_SHORT, 0, solid)
    })

    gl.bindFramebuffer(gl.FRAMEBUFFER, null)
    gl.viewport(0, 0, width, height)
    gl.clearColor(0, 0, 0, 0)
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    const camera = [Math.sin(pose.pitch), Math.cos(pose.pitch), 70, 70 / 10.5 * pose.zoom]
    const frame = [view.x / view.width * 2 - 1, 1 - view.y / view.height * 2, view.side / view.width, view.side / view.height]

    gl.useProgram(programs.cube)
    move(uniforms.cube, pose, reach)
    gl.uniform3f(uniforms.cube.uLit, pose.lit1, pose.lit2, pose.lit3)
    gl.uniform4fv(uniforms.cube.uCamera, camera)
    gl.uniform4fv(uniforms.cube.uFrame, frame)
    gl.drawElementsInstanced(gl.TRIANGLES, cube.count, gl.UNSIGNED_SHORT, 0, instances.length)

    gl.useProgram(programs.floor)
    gl.bindVertexArray(floor)
    gl.uniform1f(uniforms.floor.uReach, reach)
    gl.uniform4fv(uniforms.floor.uCamera, camera)
    gl.uniform4fv(uniforms.floor.uFrame, frame)
    gl.depthMask(false)
    gl.enable(gl.BLEND)
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
  }
  return { draw, gl }
}
