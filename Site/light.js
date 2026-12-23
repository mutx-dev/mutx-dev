// The running effect: Resources/Cleanup.metal, ported to GLSL. Draws only while a cleanup runs.
const shader = `#version 300 es
precision highp float;
uniform vec2 size; uniform float level, time, release, opacity;
out vec4 color;
const float tau = 6.28318530718;
const vec3 copper = vec3(1., .172, .022), amber = vec3(1., .44, .068), heat = vec3(1., .77, .40), pearl = vec3(1., .96, .85);
vec2 rotate(vec2 p, float a) { float c = cos(a), s = sin(a); return vec2(c * p.x - s * p.y, s * p.x + c * p.y); }
float spark(float distance, float width) { float d = distance / max(.0005, width); return 1. / (1. + d * d); }
float random(vec2 p) {
  vec3 h = fract(vec3(p.xyx) * vec3(.1371, .1037, .1491));
  h += dot(h, h.yzx + 31.32);
  return fract((h.x + h.y) * h.z);
}
float grain(vec2 uv) {
  vec2 cell = floor(uv), f = fract(uv);
  f = f * f * (3. - 2. * f);
  return mix(mix(random(cell), random(cell + vec2(1, 0)), f.x), mix(random(cell + vec2(0, 1)), random(cell + 1.), f.x), f.y);
}
// Streams on a polar grid. Each lane has its own mass and period.
vec3 dust(vec2 uv, float t, float twist, float burst) {
  float r = length(uv), a = atan(uv.y, uv.x) / tau + .5;
  vec3 result = vec3(0);
  for (int layer = 0; layer < 3; layer++) {
    float l = float(layer), count = 103. + 51. * l;
    float angle = fract(a + r * twist * (1. + l * .09) - t * twist * .45) * count;
    float seed = random(vec2(floor(angle) + 97. * l, 43.18));
    float target = fract(seed * 44.27 - t * (.44 + seed * 1.28) * .49) * 1.86;
    if (burst > 0.) target = (.18 + 2.51 * seed) * burst;
    float x = (fract(angle) - .5) * max(r, .24) * tau / count;
    vec2 delta = vec2(x / (.0011 + .0028 * seed), (r - target) / (.008 + .042 * seed + .083 * burst * (1. - burst)));
    float lum = max(0., 1. - dot(delta, delta));
    result += mix(copper, heat, seed) * lum * lum * (.2 + 2.6 * seed);
  }
  return result * smoothstep(.14, .37, r) * (1. - smoothstep(1.02, 1.85, r));
}
// A bright front scours a ribbon of closely spaced filaments.
vec3 sweep(vec2 p) {
  float t = time * 4.55 + 1.36 * smoothstep(0., .53, time) + release * 2.13;
  float collapse = smoothstep(0., .63, release), r = length(p), a = atan(p.y, p.x);
  float q = fract((t - a) / tau);
  float offset = r - .76 + .61 * collapse - .06 * sin(4. * a + t * .43) - .038 * sin(2. * a - t);
  vec3 c = dust(p, time, .18, 0.) * (.38 + .47 * (1. - collapse));
  for (int i = 0; i < 3; i++) {
    float k = float(i), phase = t - .32 * k, back = fract((phase - a) / tau);
    float s = offset + .080 * k - .22 * back + .058 * sin(phase + back * 9. + k * 1.8) * back;
    float span = .022 + .13 * back;
    float strand = .5 + .5 * cos(26. * s / span + sin(back * 14. - k) * 3.);
    vec3 tint = mix(heat, copper, smoothstep(.02, .65, back + k * .17));
    c += tint * spark(s, span) * (1. - back) * (1. - back) * (.5 + 2. * strand * strand);
    c += tint * spark(s, .005 + .006 * back) * (2.1 - back) * (1. - back);
  }
  float head = length(vec2(offset, min(q, 1. - q) * 2.95));
  return c + amber * .46 * spark(offset, .16) + heat * 3.2 * spark(head, .094) + pearl * 7.6 * spark(head, .024);
}
// A nested gyroscope: three axes, staggered collapses.
vec3 deep(vec2 p) {
  vec3 c = dust(p, time * .58, -.07, 0.) * .54;
  float stage = smoothstep(0., .48, time);
  for (int i = 0; i < 3; i++) {
    float k = float(i), fall = smoothstep(.112 * k, .42 + k * .112, release);
    float radius = (.57 + .21 * k) * (1. - .99 * fall);
    float pitch = .82 - (.34 + .185 * sin(time * 2.2 + k * 1.36)) * stage;
    vec2 local = rotate(p, (.65 + k * .27) * time + k * 1.25 + .63 + fall * .8), u = local * vec2(1, 1. / pitch);
    float d = (length(u) - radius) * pitch, depth = .45 + .55 * smoothstep(-.2, .34, local.y);
    float path = atan(u.y, u.x) + time * (i == 1 ? -2.71 : 2.35) + k * 3.4;
    float ribs = .5 + .5 * cos(path * 112. + d * 59.), hot = pow(max(.0001, cos(path * 2.)), 9.);
    vec3 tint = mix(k > 1. ? copper : amber, heat, hot);
    float body = smoothstep(-.076, -.040, d) * (1. - smoothstep(.019, .036, d));
    c *= 1. - .63 * body * depth;
    c += tint * (.93 * spark(d - .024, .0045) + .48 * spark(d + .05, .003) + .19 * spark(d + .078, .002) + body * (.3 + ribs * ribs * 1.24)) * (depth + hot * .88);
    c += copper * spark(d, .076) * .50 * depth + pearl * spark(d - .013, .004) * (.63 + 4.6 * hot) + tint * hot * spark(d, .063) * 2.14;
  }
  float r = length(p);
  return c + heat * 3.2 * spark(r, .04 + .011 * cos(time * 7.5) + release * .12) + amber * .45 * spark(r, .24);
}
// Light bent above and below the rim, with a brighter disk in front.
vec3 moab(vec2 p) {
  float wind = smoothstep(0., .61, time);
  vec2 x = rotate(p, .20 + .09 * wind + sin(time * 1.6) * .096) / (1. - .88 * smoothstep(0., .19, release));
  float r = length(x), eye = .584 - .205 * wind + .018 * sin(7.31 * time), d = r - eye, angle = atan(x.y, x.x);
  vec3 c = dust(x, time * 1.43, .215, 0.) * .91;
  float doppler = .58 + .42 * cos(angle - 3.5), warp = angle - time * 2.59 + log(max(r, .002)) * 6.4;
  float lane = r + smoothstep(-.41, .34, x.y) * abs(x.y) * .63 - eye;
  vec2 flow = vec2(cos(warp), sin(warp));
  float haze = grain(flow * 6.7 + lane * 9.8) + .42 * grain(flow * 3.8 + lane * 72.);
  float bands = sin(lane * 177. + haze * 4.75 + 2. * cos(5. * angle - 2. * time)), glow = (.35 + doppler) * (haze + .29);
  c += copper * glow * spark(lane - .11, .24) * (.78 + .22 * bands) + amber * glow * spark(lane - .049, .066) * (1.3 + .63 * bands) + heat * glow * spark(lane - .035, .014);
  c *= smoothstep(-.03, .009, d);
  c += copper * .58 * spark(d * (d > 0. ? 1. : 3.1), .064) + heat * (2.3 + doppler) * spark(d, .0065) + amber * spark(d - .021, .005);
  float band = x.y - .066 - .027 * cos(x.x * 2.2), jet = 1. - smoothstep(.12, 1.54, abs(x.x)), disk = abs(band) / (.72 + .55 * abs(x.x));
  float cloud = grain(vec2(disk * 45., x.x * 1.42 + time * 2.93)), filaments = .55 + .45 * cos(434. * disk + cloud * 3.7);
  float speed = jet * (.79 + .21 * cos(8. * x.x + time * 10.1));
  c += copper * speed * spark(disk, .09) * (1.25 + filaments + .62 * cloud) + amber * speed * spark(disk, .036) * (1.88 + 3.3 * filaments) + pearl * speed * spark(disk, .008) * 4.6;
  return c + heat * spark(length(x - vec2(-eye, .07)), .061) * 2.57;
}
vec3 burst(vec2 p) {
  float t = smoothstep(level > 2.5 ? .115 : .03, .87, release), spray = 1. - (1. - t) * (1. - t);
  float decay = 1. - smoothstep(.34, .98, release), r = length(p);
  float i = sin(3.14159265 * min(1., release * 2.63));
  i = i * i * i;
  vec3 c = (.13 + level * .18) * heat * i * spark(r, .161 + level * .053);
  if (level < 2.5) {
    float k = level < 1.5 ? 1.18 : .9;
    return c + dust(rotate(p, t * k), .13, level < 1.5 ? -.19 : .06, max(.0001, spray)) * (1. + k) * decay;
  }
  c += heat * 2.05 * (1. - smoothstep(.07, 1.63, abs(p.x))) * i * spark(rotate(p, .269).y, .024) + heat * 6.33 * i * spark(r, .073) + amber * .79 * i * spark(r, .43);
  float angle = atan(p.y, p.x), edge = r - 1.91 * spray;
  float shock = grain(rotate(p, .076 * release) * 12.35) + .35 * grain(p * 34.), front = edge + (shock - .66) * .095 * spray;
  float wave = decay * smoothstep(.002, .075, t);
  c += pearl * spark(front, .004 + .012 * t) * wave * 2.06 + amber * spark(front + .037, .054) * wave * shock + copper * spark(edge + .12, .11) * wave * (.46 + shock) + heat * spark(r - spray * 1.46, .004) * wave;
  c += heat * pow(grain(vec2(cos(angle), sin(angle)) * 62.), 5.) * wave * 1.47 * spark(edge + .20, .26);
  return c + dust(p, .142, .018, max(.0001, spray)) * 2.48 * decay;
}
void main() {
  vec2 at = vec2(gl_FragCoord.x, size.y - gl_FragCoord.y), p = (at - size * .5) / min(size.y * .416, size.x * .29);
  vec3 light = vec3(0);
  float fade = 1. - smoothstep(level > 2.5 ? .055 : .32, level > 2.5 ? .26 : .86, release);
  if (fade > 0.) light = (level < 1.5 ? sweep(p) : level < 2.5 ? deep(p) : moab(p)) * fade;
  if (release > 0.) light += burst(p);
  float edge = smoothstep(0., .14, min(at.x, size.x - at.x) / size.x) * smoothstep(0., .086, min(at.y, size.y - at.y) / size.y);
  vec3 rgb = clamp(1. - exp(-light), 0., 1.) * edge * opacity;
  color = vec4(rgb, max(max(rgb.r, rgb.g), rgb.b));
}`

export function createLight(canvas) {
  let gl, program, parallel, uniform
  let frame = 0
  let detail = 1
  function warm() {
    if (gl) return true
    gl = canvas.getContext('webgl2', { antialias: false, powerPreference: 'high-performance' })
    if (!gl) return false
    const mine = canvas
    canvas.addEventListener('webglcontextlost', () => { if (mine === canvas) rest() })
    program = gl.createProgram()
    const vertex = '#version 300 es\nvoid main() { vec2 v = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2); gl_Position = vec4(v * 2. - 1., 0, 1); }'
    for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, shader]]) {
      const part = gl.createShader(type)
      gl.shaderSource(part, source)
      gl.compileShader(part)
      gl.attachShader(program, part)
    }
    gl.linkProgram(program)
    parallel = gl.getExtension('KHR_parallel_shader_compile')
    return true
  }
  // Gives the context back until the window is on screen again.
  function rest() {
    if (!gl) return
    cancelAnimationFrame(frame)
    const old = canvas, held = gl
    canvas = old.cloneNode()
    gl = uniform = null
    old.replaceWith(canvas)
    held.getExtension('WEBGL_lose_context')?.loseContext()
  }

  function ready() {
    if (!warm()) return false
    if (uniform) return true
    if (parallel && !gl.getProgramParameter(program, parallel.COMPLETION_STATUS_KHR)) return false
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return false
    gl.useProgram(program)
    uniform = Object.fromEntries(['size', 'level', 'time', 'release', 'opacity'].map(n => [n, gl.getUniformLocation(program, n)]))
    draw(1, 0, 0, 0)
    return true
  }
  function fit() {
    const scale = Math.min(devicePixelRatio, 2) * detail
    const w = Math.round(canvas.clientWidth * scale)
    const h = Math.round(canvas.clientHeight * scale)
    if (canvas.width === w && canvas.height === h) return
    canvas.width = w
    canvas.height = h
    gl.viewport(0, 0, w, h)
  }
  function draw(level, time, release, opacity) {
    if (!uniform) return
    gl.uniform2f(uniform.size, canvas.width, canvas.height)
    gl.uniform1f(uniform.level, level)
    gl.uniform1f(uniform.time, time)
    gl.uniform1f(uniform.release, release)
    gl.uniform1f(uniform.opacity, opacity)
    gl.drawArrays(gl.TRIANGLES, 0, 3)
  }

  // Plays until `finish()`, then lets go over the level's own duration, as NukeMotion.swift does.
  function play(level, done) {
    cancelAnimationFrame(frame)
    fit()
    const start = performance.now()
    const length = [0, 850, 1100, 1480][level]
    let released = 0
    let last = start
    let slow = 0
    const step = now => {
      const age = Math.max(0, now - start) / 1000
      const release = released ? Math.min(1, Math.max(0, now - released) / length) : 0
      // Drop resolution, never frames, when a GPU can't keep up.
      slow = now - last > 24 ? slow + 1 : 0
      if (slow > 3 && detail > .3) { detail *= .6; slow = 0; fit() }
      last = now
      if (!document.hidden) draw(level, Math.min(age, 2.8) + Math.max(0, age - 2.8) * .3, release, Math.min(1, age / .145))
      if (release < 1) frame = requestAnimationFrame(step)
      else { draw(level, 0, 0, 0); done?.() }
    }
    frame = requestAnimationFrame(step)
    return { finish() { released = performance.now(); return length } }
  }
  return { ready, rest, play, draw: (...a) => { fit(); ready() && draw(...a) } }
}
