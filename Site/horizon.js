// The hero black hole. The camera never moves, so the light paths around the hole never change:
// trace them once into textures, then shade only the turning disk each frame at full resolution.
// The geodesic tracer and disk model are adapted from Radiant's Event Horizon (MIT, Paul Bakaus),
// https://github.com/pbakaus/radiant. See NOTICE.

const ASPECT = 2.8 // Frame of the still image, which object-fit: cover crops like the canvas
const BANDS = 6 // Spread the trace over a few frames so no single frame stalls the GPU

const vertex = `#version 300 es
in vec2 position;
void main() { gl_Position = vec4(position, 0.0, 1.0); }`

const common = `#version 300 es
precision highp float;
const float TAU = 6.28318530718;
const float ISCO = 3.0;
const float DISK_IN = 2.2;
const float DISK_OUT = 46.0;
uniform vec2 size;

// Screen position in the cover-cropped ${ASPECT}:1 frame, centred on the hole.
vec2 frame(vec2 pixel) {
  float width = max(size.x, size.y * ${ASPECT.toFixed(1)});
  return (pixel - size * vec2(0.5, 0.52)) / width;
}`

const bake = common + `
uniform vec2 target;
layout(location = 0) out vec4 near;
layout(location = 1) out vec4 far;
layout(location = 2) out vec4 light;

void main() {
  vec2 uv = frame(gl_FragCoord.xy / target * size) * 0.8;
  float tilt = 0.1, roll = -0.13, distance = 60.0;
  vec3 eye = vec3(0.0, sin(tilt), cos(tilt)) * distance;
  vec3 forward = normalize(-eye);
  vec3 right = normalize(cross(forward, vec3(0.0, 1.0, 0.0)));
  vec3 up = cross(right, forward);
  vec3 rolledRight = cos(roll) * right + sin(roll) * up;
  vec3 rolledUp = -sin(roll) * right + cos(roll) * up;

  vec3 position = eye;
  vec3 velocity = normalize(forward + uv.x * rolledRight + uv.y * rolledUp);
  vec3 momentum = cross(position, velocity);
  float gravity = -1.5 * dot(momentum, momentum);
  vec4 hits[2] = vec4[2](vec4(0.0), vec4(0.0));
  int crossings = 0;
  float closest = 1000.0;
  vec3 glow = vec3(0.0);
  float absorbed = 0.0;

  // Velocity-Verlet integration of a Schwarzschild null geodesic, in units of the horizon radius.
  for (int i = 0; i < 260; i++) {
    float r = length(position);
    float h = 0.15 * clamp(r - 0.4, 0.05, 12.0);
    vec3 a = gravity / (r * r * r * r * r) * position;
    vec3 next = position + velocity * h + 0.5 * a * h * h;
    float r1 = length(next);
    vec3 a1 = gravity / (r1 * r1 * r1 * r1 * r1) * next;
    vec3 v1 = velocity + 0.5 * (a + a1) * h;
    closest = min(closest, r1);

    if (position.y * next.y < 0.0) {
      vec3 hit = mix(position, next, position.y / (position.y - next.y));
      float radius = length(hit.xz);
      if (radius > DISK_IN * 0.5 && radius < DISK_OUT) {
        // Doppler factor of disk matter in a Keplerian orbit, seen along this ray.
        vec3 orbit = normalize(vec3(-hit.z, 0.0, hit.x));
        float doppler = max(0.15, 1.0 + 2.0 * dot(normalize(velocity), orbit) * sqrt(0.5 / max(radius, DISK_IN)));
        if (crossings < 2) hits[crossings] = vec4(hit.xz, doppler, 1.0);
        else glow += vec3(1.0, 0.62, 0.3) * 0.05 / (1.0 + radius);
        crossings++;
      }
    }
    // Diffuse haze above and below the disk, lensed along with everything else.
    float spread = length(next.xz);
    glow += vec3(1.0, 0.32, 0.06) * h * 0.011 * exp(-abs(next.y) * (1.4 / (0.4 + spread * 0.06)))
      * smoothstep(1.8, 5.0, spread) * exp(-spread * 0.06);
    if (r1 < 6.0) {
      float sphere = abs(r1 - 1.5);
      glow += vec3(0.8, 0.5, 0.25) * h * 0.0012 / (1.0 + sphere * sphere * 20.0) / max(r1 * r1, 0.2);
      glow += vec3(0.5, 0.2, 0.05) * max(exp(-(r1 - 1.0) * 3.5) * h * 0.003, 0.0);
    }
    if (r1 < 0.35) { absorbed = 1.0; break; }
    if (r1 > DISK_OUT * 1.1 && r1 > r) break;
    position = next;
    velocity = v1;
  }

  float ring = abs(closest - 1.5);
  glow += vec3(1.0, 0.5, 0.16) * exp(-ring * ring * 90.0) * 0.12;
  near = hits[0];
  far = hits[1];
  light = vec4(glow, absorbed);
}`

const shade = common + `
uniform highp sampler2D near, far;
uniform sampler2D light;
uniform float time, scale, dpr, fade;
out vec4 color;

float hash(vec2 p) {
  vec3 q = fract(vec3(p.xyx) * 0.1031);
  q += dot(q, q.yzx + 33.33);
  return fract((q.x + q.y) * q.z);
}

// Value noise that repeats every period cells along y, so it wraps around the disk without a seam.
float noise(vec2 p, float period) {
  vec2 i = floor(p), f = fract(p);
  vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  float y0 = mod(i.y, period), y1 = mod(i.y + 1.0, period);
  return mix(mix(hash(vec2(i.x, y0)), hash(vec2(i.x + 1.0, y0)), u.x),
             mix(hash(vec2(i.x, y1)), hash(vec2(i.x + 1.0, y1)), u.x), u.y);
}

// Long streaks: fine across the radius, slow around the orbit. Each octave fades to its mean
// once it is finer than a pixel, so the edge-on disk stays smooth instead of aliasing.
float streaks(vec2 p, float period) {
  vec2 footprint = fwidth(p);
  float value = 0.0, amplitude = 0.5;
  for (int i = 0; i < 4; i++) {
    float blur = smoothstep(0.35, 0.9, max(footprint.x, footprint.y * 0.5));
    value += amplitude * mix(noise(p, period), 0.5, blur);
    p = p * 2.0 + vec2(17.31, 0.0);
    footprint *= 2.0;
    period *= 2.0;
    amplitude *= 0.5;
  }
  return value;
}

// A sine wave averaged over the pixel: contrast falls off as the wave gets finer than the pixel.
float wave(float x) {
  return 0.5 + 0.5 * sin(x) * clamp(1.0 - fwidth(x) / 3.14159, 0.0, 1.0);
}

// Bilinear lookup of the traced hits. Hits are stored with a coverage weight so edges blend
// toward the hit side instead of toward the origin.
vec4 hit(highp sampler2D map, vec2 pixel) {
  vec2 p = pixel * scale - 0.5;
  ivec2 i = ivec2(floor(p));
  vec2 f = fract(p);
  ivec2 limit = textureSize(map, 0) - 1;
  vec4 a = texelFetch(map, clamp(i, ivec2(0), limit), 0);
  vec4 b = texelFetch(map, clamp(i + ivec2(1, 0), ivec2(0), limit), 0);
  vec4 c = texelFetch(map, clamp(i + ivec2(0, 1), ivec2(0), limit), 0);
  vec4 d = texelFetch(map, clamp(i + ivec2(1, 1), ivec2(0), limit), 0);
  vec4 sum = mix(mix(a * a.w, b * b.w, f.x), mix(c * c.w, d * d.w, f.x), f.y);
  return sum.w > 0.0 ? vec4(sum.xyz / sum.w, sum.w) : vec4(0.0);
}

vec3 heat(float t) {
  vec3 copper = vec3(1.0, 0.172, 0.022), amber = vec3(1.0, 0.44, 0.068);
  vec3 warm = vec3(1.0, 0.77, 0.40), pearl = vec3(1.0, 0.96, 0.85);
  vec3 c = mix(copper, amber, smoothstep(0.0, 0.35, t));
  c = mix(c, warm, smoothstep(0.35, 0.85, t));
  return mix(c, pearl, smoothstep(0.85, 1.6, t));
}

vec4 disk(vec4 h) {
  if (h.w <= 0.0) return vec4(0.0);
  float r = length(h.xy);
  float profile = pow(ISCO / r, 0.75) * pow(max(0.001, 1.0 - sqrt(ISCO / r)), 0.25) * sqrt(max(0.01, 1.0 - 1.0 / r));
  float omega = max(sqrt(0.5 / (r * r * r)), 0.035) * 1.6;
  float turn = fract((atan(h.y, h.x) - time * omega) / TAU);
  float lr = log2(r);
  float s = streaks(vec2(lr * 24.0, turn * 9.0), 9.0);
  float lanes = wave(r * 18.0 + s * 7.0);
  float clouds = 0.3 + 0.7 * streaks(vec2(lr * 6.0 + 40.0, turn * 5.0), 5.0);
  float texture = clouds * (0.45 + 0.55 * s) * (0.65 + 0.35 * lanes);
  float intensity = profile * texture * 4.6
    * smoothstep(DISK_IN * 0.7, DISK_IN * 1.2, r)
    * (0.35 + 0.65 * smoothstep(ISCO * 0.85, ISCO * 1.2, r))
    * (1.0 - smoothstep(DISK_OUT * 0.2, DISK_OUT, r));
  float d = h.z;
  vec3 c = heat(profile * pow(d, 1.3) * 0.85) * intensity * pow(d, 1.6);
  return vec4(c, clamp(intensity * 1.3, 0.0, 0.96) * h.w);
}

void main() {
  vec2 pixel = gl_FragCoord.xy;
  vec4 front = disk(hit(near, pixel));
  vec4 back = disk(hit(far, pixel)) * vec4(0.7, 0.7, 0.7, 0.8);
  vec4 lit = texture(light, pixel / size);

  vec3 c = front.rgb * front.a + back.rgb * back.a * (1.0 - front.a);
  float cover = front.a + back.a * (1.0 - front.a);

  // Stars in CSS pixels, so they look the same at every density.
  vec2 css = pixel / dpr;
  vec2 cell = floor(css / 9.0);
  vec2 star = vec2(hash(cell), hash(cell + 127.1));
  float spot = length(fract(css / 9.0) - star) * 9.0;
  float stars = pow(star.x, 40.0) * exp(-spot * spot * 1.8) * 1.1;
  c += vec3(1.0, 0.86, 0.72) * stars * (1.0 - cover) * (1.0 - lit.a);
  c += lit.rgb;

  // Filmic curve, then the hero's vertical fade, then dither away 8-bit banding.
  c *= 1.4;
  c = (c * (c + 0.0245786) - 0.000090537) / (c * (0.983729 * c + 0.4329510) + 0.238081);
  c = pow(smoothstep(0.0, 1.0, max(c, 0.0)), vec3(0.92));
  float y = 1.0 - pixel.y / size.y;
  c *= mix(1.0, min(y / 0.17, 1.0) * clamp((1.0 - y) / 0.3, 0.0, 1.0), fade);
  // Screen over the page colour, so the canvas edges meet the page exactly.
  c = 1.0 - (1.0 - c) * (1.0 - vec3(3.0, 3.0, 4.0) / 255.0);
  c += (hash(pixel + fract(time) * 61.0) - 0.5) / 255.0;
  color = vec4(c, 1.0);
}`

function program(gl, fragment) {
  const result = gl.createProgram()
  for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
    const shader = gl.createShader(type)
    gl.shaderSource(shader, source)
    gl.compileShader(shader)
    gl.attachShader(result, shader)
  }
  gl.bindAttribLocation(result, 0, 'position')
  gl.linkProgram(result)
  if (!gl.getProgramParameter(result, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(result))
  const uniforms = new Proxy({}, { get: (cache, name) => cache[name] ??= gl.getUniformLocation(result, name) })
  return { program: result, uniforms }
}

function texture(gl, width, height, format, filter) {
  const result = gl.createTexture()
  gl.bindTexture(gl.TEXTURE_2D, result)
  gl.texStorage2D(gl.TEXTURE_2D, 1, format, width, height)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
  return result
}

// Returns null when this browser cannot run it, so the page keeps the still image.
export function blackHole(canvas, { time = 0, fade = true, onReady } = {}) {
  const gl = canvas.getContext('webgl2', { alpha: false, antialias: false, depth: false, stencil: false, powerPreference: 'default' })
  if (!gl || !gl.getExtension('EXT_color_buffer_float')) return null
  const tracer = program(gl, bake)
  const painter = program(gl, shade)
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer())
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW)
  gl.enableVertexAttribArray(0)
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0)

  let width = 0, height = 0, wantWidth = 0, wantHeight = 0, density = 1
  let maps = null, framebuffer = null, band = BANDS
  let running = false, frame = 0, ready = false
  let clock = time, last = null
  const intervals = []

  function allocate() {
    if (maps) maps.forEach(map => gl.deleteTexture(map))
    const w = Math.ceil(width / 2), h = Math.ceil(height / 2)
    maps = [texture(gl, w, h, gl.RGBA32F, gl.NEAREST), texture(gl, w, h, gl.RGBA32F, gl.NEAREST), texture(gl, w, h, gl.RGBA16F, gl.LINEAR)]
    framebuffer ??= gl.createFramebuffer()
    gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer)
    maps.forEach((map, i) => gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0 + i, gl.TEXTURE_2D, map, 0))
    gl.drawBuffers([gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1, gl.COLOR_ATTACHMENT2])
    band = 0
  }

  function trace() {
    const w = Math.ceil(width / 2), h = Math.ceil(height / 2)
    const top = Math.ceil(h * band / BANDS), bottom = Math.ceil(h * (band + 1) / BANDS)
    gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer)
    gl.viewport(0, 0, w, h)
    gl.enable(gl.SCISSOR_TEST)
    gl.scissor(0, top, w, bottom - top)
    gl.useProgram(tracer.program)
    gl.uniform2f(tracer.uniforms.size, width, height)
    gl.uniform2f(tracer.uniforms.target, w, h)
    gl.drawArrays(gl.TRIANGLES, 0, 3)
    gl.disable(gl.SCISSOR_TEST)
    band++
  }

  function paint() {
    gl.bindFramebuffer(gl.FRAMEBUFFER, null)
    gl.viewport(0, 0, width, height)
    gl.useProgram(painter.program)
    maps.forEach((map, i) => {
      gl.activeTexture(gl.TEXTURE0 + i)
      gl.bindTexture(gl.TEXTURE_2D, map)
    })
    const u = painter.uniforms
    gl.uniform1i(u.near, 0)
    gl.uniform1i(u.far, 1)
    gl.uniform1i(u.light, 2)
    gl.uniform2f(u.size, width, height)
    gl.uniform1f(u.scale, 0.5)
    gl.uniform1f(u.time, clock)
    gl.uniform1f(u.dpr, width / Math.max(cssWidth, 1))
    gl.uniform1f(u.fade, fade ? 1 : 0)
    gl.drawArrays(gl.TRIANGLES, 0, 3)
  }

  // Drop to a lower density if the GPU cannot keep up with the display, then hold.
  function pace(now) {
    if (last !== null && ready) {
      intervals.push(now - last)
      if (intervals.length === 90) {
        const sorted = intervals.slice().sort((a, b) => a - b)
        const typical = sorted[45], best = sorted[4]
        intervals.length = 0
        if (typical > best * 1.35 && density > 0.55) {
          density = Math.max(0.5, density * 0.8)
          resize()
        }
      }
    }
  }

  function tick(now) {
    frame = 0
    if (!running) return
    if (!wantWidth) {
      frame = requestAnimationFrame(tick)
      return
    }
    pace(now)
    if (wantWidth !== width || wantHeight !== height) {
      // Resize inside the frame so the canvas is never shown cleared. Once visible, trace in one go.
      width = canvas.width = wantWidth
      height = canvas.height = wantHeight
      allocate()
      if (ready) while (band < BANDS) trace()
    }
    if (band < BANDS) trace()
    if (band >= BANDS) {
      if (ready) clock += Math.min(now - (last ?? now), 50) / 1000
      paint()
      if (!ready) {
        ready = true
        onReady?.()
      }
    }
    last = now
    frame = requestAnimationFrame(tick)
  }

  let cssWidth = 0, cssHeight = 0, deviceWidth = 0, deviceHeight = 0
  function resize() {
    wantWidth = Math.max(1, Math.round((deviceWidth || cssWidth * devicePixelRatio) * density))
    wantHeight = Math.max(1, Math.round((deviceHeight || cssHeight * devicePixelRatio) * density))
    if (!frame && running) frame = requestAnimationFrame(tick)
  }
  const observer = new ResizeObserver(([entry]) => {
    cssWidth = entry.contentRect.width
    cssHeight = entry.contentRect.height
    const device = entry.devicePixelContentBoxSize?.[0]
    deviceWidth = device?.inlineSize ?? 0
    deviceHeight = device?.blockSize ?? 0
    resize()
  })
  try { observer.observe(canvas, { box: 'device-pixel-content-box' }) } catch { observer.observe(canvas) }

  canvas.addEventListener('webglcontextlost', event => {
    event.preventDefault()
    ready = false
    running = false
    canvas.dispatchEvent(new Event('horizonlost'))
  })

  return {
    play() {
      if (running) return
      running = true
      last = null
      frame ||= requestAnimationFrame(tick)
    },
    pause() {
      running = false
      cancelAnimationFrame(frame)
      frame = 0
    }
  }
}
