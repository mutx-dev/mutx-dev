// Instanced WebGL2 renderer for the disk. Every cube's position is worked out on the GPU from its attributes and
// one small pose, so a frame costs the CPU a few uniforms and draw calls. The canvas is transparent: the floor is
// only its shadow, and the page shows through.
import { paint } from './disk.js'

// Everything that can move. Each frame is a pure function of this object. A field left out keeps its value here.
export const rest = {
  out1: 0, out2: 0,                       // drawers open, by level
  gone1: 0, gone2: 0, trash2: 0, trash3: 0, // 0 in place, .5 hanging in the air, 1 off the disk
  lit1: 1, lit2: 1, lit3: 1,              // colour, or plain bone when out of focus
  shock: 0, settle: 0,
  yaw: -.62, pitch: .36, zoom: 1,
  build: 1,                               // the disk filling up, layer by layer
  sweep: 0,                               // Sweep: a wind along x takes level 1
  core: 0, lift: 0,                       // Deep: levels 1 and 2 spiral into the heart while the top is raised
  squeeze: 0, dim: 0, glow: 0,            // MOAB: the block tightens, the lights go down, the seams burn
  front: 0, jolt: 0, heart: 4.5,          // a shock front: its radius, its strength, the height it starts from
  drop1: 0, drop2: 0, drop3: 0, undone: 0, // what stays falls into the holes, after each level or after Undo
  fill1: 1, fill2: 1, fill3: 1, fill4: 1, // cubes growing in: Sweep's, Deep's, Deep's trash, MOAB's trash
  air: 0,                                 // cubes may be outside the case even if no field above says so
  glass: 1, aim: 0
}

const TILES = [4, 3]
const TILE = 512
const POOL = 256

const linear = hex => [1, 3, 5].map(i => {
  const c = parseInt(hex.slice(i, i + 2), 16) / 255
  return c <= .04045 ? c / 12.92 : ((c + .055) / 1.055) ** 2.4
})
const unit = v => { const l = Math.hypot(...v); return v.map(c => c / l) }
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]

// How much of each colour is bare metal under the coat. Bone is ceramic.
const metal = { bone: 0, graphite: .55 }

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
uniform float uYaw, uSettle, uShock, uBuild;
uniform vec2 uOut;
uniform vec3 uGone, uTrash;
uniform vec4 uAct;    // sweep, core, lift, squeeze
uniform vec3 uFront;  // radius, strength, height of the heart
uniform vec4 uDrop, uFill;
in vec3 iHome, iTarget, iSize, iHang;
in vec4 iSeed;
in vec4 iKind;   // level, trash, slide axis, reach
in vec4 iLook;   // colour index, packed mask, grouped mask, delay
in vec4 iDrop;   // how far the cube falls after Sweep, Deep, MOAB and Undo

float ease(float t) { t = clamp(t, 0., 1.); return t * t * (3. - 2. * t); }
float slideOut() {
  float lv = iKind.x;
  if (lv < .5 || lv > 2.5) return 0.;
  float o = lv < 1.5 ? uOut.x : uOut.y;
  float t = clamp(o * 1.5 - iLook.w * .5, 0., 1.);
  return 1. - pow(1. - t, 3.);
}
// A fall with one small bounce.
float land(float t) {
  t = clamp(t, 0., 1.);
  if (t < .68) { t /= .68; return t * t; }
  t = (t - .68) / .32;
  return 1. - .3 * t * (1. - t);
}
mat3 spin(vec3 a, float r) {
  float s = sin(r), c = cos(r), k = 1. - c;
  return mat3(a.x*a.x*k + c, a.y*a.x*k + a.z*s, a.z*a.x*k - a.y*s,
              a.x*a.y*k - a.z*s, a.y*a.y*k + c, a.z*a.y*k + a.x*s,
              a.x*a.z*k + a.y*s, a.y*a.z*k - a.x*s, a.z*a.z*k + c);
}
float windFront() { return uAct.x * 31. - 7.5; }

// World position of a corner. free is 0 for a packed cube and 1 for one in the air. wave holds the distances behind
// the shock front and the wind.
vec3 place(vec3 corner, out mat3 turn, out float free, out vec2 wave) {
  int lv = int(floor(iKind.x + .5));
  vec3 p = iHome;
  vec3 axis = iKind.z < .5 ? vec3(0) : iKind.z < 1.5 ? vec3(1, 0, 0) : vec3(0, 0, 1);
  vec3 heart = vec3(0, uFront.z, 0);
  vec3 size = vec3(1);
  float bevel = min(iSize.x, min(iSize.y, iSize.z));
  bool fixed_ = lv < 0;
  if (fixed_) bevel *= 5.;
  corner = sign(corner) * (iSize * .5 - (.5 - abs(corner)) * bevel);
  turn = mat3(1.);
  free = 0.;

  if (fixed_) {
    // The case grows out of the floor before the cubes land in it.
    float g = 1. - pow(1. - clamp(uBuild * 3.2, 0., 1.), 4.);
    p.y *= g;
    if (iSize.y > 1.) size.y = max(g, .001);
  } else {
    float late = iHome.y * .037 + iSeed.y * .1;
    vec4 d = uDrop * 1.47 - late;
    p.y -= iDrop.x * land(d.x) + iDrop.y * land(d.y) + iDrop.z * land(d.z) + iDrop.w * land(d.w);
    if (iHome.y > 5.) p.y += uAct.z * (4.9 + (iHome.y - 5.) * .12);
  }

  if (lv > 0) {
    float open = slideOut();
    p += axis * iKind.w * open;
    bool trash = iKind.y > .5;
    float g = trash ? uTrash[lv - 1] : uGone[lv - 1];
    if (g > 0.) {
      // Out: the nearer the heart, the sooner. Hang. Then away.
      float a = clamp(g * 2.5 - distance(p, heart) * .035, 0., 1.);
      float b = clamp((g * 2. - 1.) * 1.3 - iSeed.x * .3, 0., 1.);
      float burst = 1. - pow(1. - a, 2.8);
      vec3 way = normalize(iHang - vec3(0, 3, 0)) + (iSeed.xyz - .5) * .5;
      p = mix(p, iHang, burst) + (way + vec3(0, .45, 0)) * b * b * 24.;
      turn = spin(normalize(iSeed.xyz - .5 + .001), burst * (iSeed.w * 2.6 + .4) + b * b * 5.);
      size *= 1. - smoothstep(.35, 1., b);
      free = burst;
    }
    if (!trash && lv == 1 && uAct.x > 0.) {
      // The wind runs along the face, so it never carries a cube through the block.
      float t = clamp((windFront() - p.x - iSeed.x * 1.6) / 12., 0., 1.);
      float go = t * t;
      p += axis * 1.6 * ease(t * 3.) + vec3(26. * go, (iSeed.y * 5. + 1.) * t * t + sin(t * 3.14) * .8, (iSeed.z - .35) * 5. * go);
      turn = spin(normalize(vec3(iSeed.z - .5, iSeed.w - .5, -1.6)), go * (7. + 5. * iSeed.w));
      size *= vec3(1. - smoothstep(.45, 1., t));
      free = max(free, ease(t * 6.));
    }
    if (!trash && lv < 3 && uAct.y > 0.) {
      // Up over the edge, into orbit, and then all at once into one point.
      float t = clamp(uAct.y * 1.75 - iSeed.x * .3 - iLook.w * .15, 0., 1.);
      float fall = smoothstep(.76, .97, uAct.y);
      fall *= fall;
      float angle = atan(p.z, p.x) + 1.4 * t + 3.2 * uAct.y * uAct.y + 5. * fall;
      float ring = (mix(length(p.xz), .7 + 2.5 * iSeed.y, ease(t)) + sin(t * 3.14159) * 1.1) * (1. - fall);
      p = vec3(cos(angle) * ring, mix(p.y, uFront.z + (iSeed.w - .5) * 2.3 * (1. - fall), ease(t * 1.5)), sin(angle) * ring);
      turn = spin(normalize(vec3(iSeed.z - .5, 1.2, iSeed.w - .5)), -angle * ease(t * 3.) + t * 5. * iSeed.w);
      size *= mix(1., .62, ease(t)) * (1. - .75 * fall) * step(uAct.y, .97);
      free = max(free, ease(t * 6.));
    }
    // Refilling: a cube grows wherever it is and settles the last bit down.
    float f = lv == 1 ? uFill.x : !trash ? uFill.y : lv == 2 ? uFill.z : uFill.w;
    if (f < 1.) {
      float t = clamp(f * 1.7 - iHome.y * .04 - iSeed.x * .25, 0., 1.), left = 1. - t;
      size *= 1. - left * left;
      p.y += left * left * .8;
      free = max(free, left);
    }
  } else if (lv == 0) {
    float t = clamp(uSettle * 1.47 - iHome.y * .037 - iSeed.x * .1, 0., 1.);
    float slide = ease(t * 1.5);
    p = vec3(mix(p.x, iTarget.x, slide), mix(p.y, iTarget.y, land(t)), mix(p.z, iTarget.z, slide));
    p.y += sin(slide * 3.14159) * .3 * step(.01, distance(iHome.xz, iTarget.xz));
    p *= 1. + uShock * (.75 + .5 * iSeed.y);
    free = clamp(uShock * 6., 0., 1.);
  }

  // The wind lifts each column as it passes under the block.
  wave = vec2(uFront.x - distance(p, heart), windFront() - p.x);
  if (free < .01 && uAct.x > 0. && uAct.x < 1. && !fixed_) p.y += .42 * exp(-wave.y * wave.y * .22);
  // The shock front knocks everything outward. It rings, then comes to rest.
  if (uFront.y > 0. && wave.x > 0.) {
    float knock = uFront.y * exp(-wave.x * .17) * sin(wave.x * .42);
    if (fixed_) knock *= .3;
    p += (p - heart) * knock * (fixed_ ? 1. : .6 + .8 * iSeed.y);
    if (!fixed_) { turn = spin(normalize(iSeed.xyz - .5 + .001), knock * 1.6) * turn; p.y = max(p.y, .5); }
    free = max(free, clamp(abs(knock) * 9., 0., 1.));
  }
  // Loading: each cube falls in, bottom layers first, back to front.
  if (uBuild < 1. && !fixed_) {
    float t = clamp((uBuild - iHome.y * .052 - (p.x + p.z + 12.) * .008 - iSeed.x * .05) / .3, 0., 1.);
    float fall = t < .78 ? 1. - t * t / .6084 : 0.;
    float bounce = t < .78 ? 0. : (t - .78) * (1. - t) * 82.6;
    p.y += fall * 8. + bounce * .13;
    turn = spin(normalize(vec3(iSeed.x - .5, .3, iSeed.y - .5)), fall * .5) * turn;
    size *= smoothstep(0., .2, t);
    free = max(free, clamp(fall * 8., 0., 1.));
  }
  float tight = 1. - uAct.w * .07;
  float s = sin(uYaw), c = cos(uYaw);
  mat3 table = mat3(c, 0, -s, 0, 1, 0, s, 0, c);
  turn = table * turn;
  return table * p * tight + turn * (corner * size * tight);
}
`
const DEPTH_VS = SHARED + `
uniform vec3 uRight, uUp, uDir;
uniform float uReach;
in vec3 aPos;
void main() {
  mat3 turn; float free; vec2 wave;
  // MOAB's trash hangs right over the pile, where its shadows would only smudge the white cubes. It casts none.
  float over = step(2.5, iKind.x) * smoothstep(.05, .4, uTrash.z);
  vec3 p = place(aPos * .97 * (1. - over), turn, free, wave) - vec3(0, 4, 0);
  gl_Position = vec4(dot(p, uRight) / uReach, dot(p, uUp) / uReach, -dot(p, uDir) / 60., 1);
}`
const DEPTH_FS = `#version 300 es
precision mediump float;
void main() {}`

const AIM = 4.6
const VIEW = `
uniform vec4 uFrame;    // where the picture's square sits in clip space: centre, half size
uniform vec4 uCamera;   // sin and cos of pitch, distance, focal length
uniform float uAim;
vec4 look(vec3 p) {
  p.y -= uAim;
  float y = p.y * uCamera.y - p.z * uCamera.x;
  float z = p.y * uCamera.x + p.z * uCamera.y;
  float w = uCamera.z - z;
  return vec4(p.x * uCamera.w * uFrame.z + uFrame.x * w, y * uCamera.w * uFrame.w + uFrame.y * w, (w - uCamera.z) / 45. * w, w);
}
`
const CUBE_VS = SHARED + VIEW + `
uniform vec4 uPaint[16];
uniform vec3 uLit;
in vec3 aPos, aNor;
out vec3 vPos, vNor, vLocal, vFace;
out vec2 vWave;
flat out vec4 vPaint;
flat out vec4 vMin;
flat out vec3 vMax;
out float vFree;
vec3 bits(float mask, int from) {
  int m = int(mask + .5) >> from;
  return vec3(m & 1, m >> 1 & 1, m >> 2 & 1);
}
void main() {
  mat3 turn; float free;
  vPos = place(aPos, turn, free, vWave);
  vNor = turn * aNor;
  vLocal = aPos;
  vFace = aNor;
  vFree = free;
  float open = step(.02, slideOut());
  vMax = mix(bits(iLook.y, 0), bits(iLook.z, 0), open);
  vMin = vec4(mix(bits(iLook.y, 3), bits(iLook.z, 3), open), iSeed.x);
  int lv = int(floor(iKind.x + .5));
  vPaint = uPaint[int(iLook.x + .5)];
  if (lv < 0) vPaint = vec4(.46, .47, .49, 1.);
  // Out of focus, a cube takes the neutral of the layer it sits in.
  if (lv > 0) vPaint = mix(uPaint[iHome.y < 3. ? 1 : 0], vPaint, uLit[lv - 1]);
  if (lv >= 0) {
    // No two machined parts are the same: a little lighter or darker, and never perfectly true.
    vPaint.rgb *= 1. + (iSeed.z - .5) * .1;
    vNor += (iSeed.xyw - .5) * .05;
  }
  gl_Position = look(vPos);
}`
// Three ways to ask whether a point is lit: the hardware's comparison, the same thing by hand from a plain depth
// texture, and, if a driver manages neither, no shadows at all. The first two look alike.
const lookups = {
  hardware: `
uniform highp sampler2DShadow uShadow;
float clear_(vec3 p) { return texture(uShadow, p); }
`,
  manual: `
uniform highp sampler2D uShadow;
float clear_(vec3 p) {
  vec2 at = p.xy * vec2(${TILES[0] * TILE}, ${TILES[1] * TILE}) - .5, f = fract(at);
  ivec2 i = ivec2(floor(at));
  const ivec2 e = ivec2(1, 0);
  vec4 s = step(p.z, vec4(texelFetch(uShadow, i, 0).r, texelFetch(uShadow, i + e, 0).r, texelFetch(uShadow, i + e.yx, 0).r, texelFetch(uShadow, i + e.xx, 0).r));
  return mix(mix(s.x, s.y, f.x), mix(s.z, s.w, f.x), f.y);
}
`,
  none: `
float clear_(vec3 p) { return 1.; }
`
}
const LIGHT = `
uniform vec3 uRights[12], uUps[12], uDirs[12];
uniform float uPower[12];
uniform float uReach;
const vec2 GRID = vec2(4, 3);
const vec3 FIRE = vec3(1., .19, .015);
float dither() { return fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715)))) - .5; }
`
// What the finish reflects: a softbox high on the left, a strip on the right, a bright back wall and a dark floor.
const STUDIO = `
float box(vec3 r, vec3 dir, vec3 side, vec3 up, vec2 half_, float soft) {
  float d = dot(r, dir);
  if (d <= 0.) return 0.;
  vec2 q = abs(vec2(dot(r, side), dot(r, up)) / d);
  return smoothstep(half_.x + soft, half_.x - soft, q.x) * smoothstep(half_.y + soft, half_.y - soft, q.y);
}
float studio(vec3 r, float rough) {
  return .1 + .34 * smoothstep(-.35 - rough, .7 + rough, r.y)
    + 2.8 * box(r, vec3(-.5012, .6215, .6014), vec3(.7683, 0, .6402), vec3(.3979, .7829, -.4775), vec2(.42, .5), .06 + rough)
    + 1.5 * box(r, vec3(.8987, .3196, .2996), vec3(-.3163, 0, .9487), vec3(-.3, .94, -.1), vec2(.13, .8), .05 + rough * .8)
    + .5 * box(r, vec3(.1, .42, -.9), vec3(1, 0, .11), vec3(0, .9, .42), vec2(1.1, .3), .2 + rough);
}
`
const cubeShade = lookup => `#version 300 es
precision highp float;
precision highp int;
uniform vec4 uCamera;
uniform vec4 uLamp;    // dim, glow, shock light, wind light
uniform float uHeart;
in vec3 vPos, vNor, vLocal, vFace;
in vec2 vWave;
flat in vec4 vPaint;
flat in vec4 vMin;
flat in vec3 vMax;
in float vFree;
out vec4 colour;
` + lookup + LIGHT + STUDIO + `
float lit(int i, vec3 p) {
  p.y -= 4.;
  vec2 q = vec2(dot(p, uRights[i]), dot(p, uUps[i])) / uReach * .5 + .5;
  if (q.x < .01 || q.y < .01 || q.x > .99 || q.y > .99) return 1.;
  float z = -dot(p, uDirs[i]) / 60. * .5 + .5;
  vec2 t = (vec2(i % 4, i / 4) + q) / GRID;
  // Two taps on a circle, turned for each light, so that twelve lights blend. Cubes in the air cast softer shadows
  // than packed ones, and get two more taps from the softbox.
  float a = float(i) * 2.4, size = .5 / uReach;
  vec2 e = vec2(cos(a), sin(a)) * (.06 + .022 * (uReach - 11.5) + (i < 4 ? 0. : .05)) * size / GRID;
  float sum = .5 * (clear_(vec3(t + e, z)) + clear_(vec3(t - e, z)));
  if (i > 3 || uReach < 12.) return sum;
  e = vec2(-e.y * GRID.y / GRID.x, e.x * GRID.x / GRID.y) * 1.7;
  return .5 * sum + .25 * (clear_(vec3(t + e, z)) + clear_(vec3(t - e, z)));
}
void main() {
  vec3 n = normalize(vNor);
  vec3 eye = vec3(0, 4.6 + uCamera.x * uCamera.z, uCamera.y * uCamera.z);
  vec3 v = normalize(eye - vPos);

  // Lights and their shadows. Start a little off the surface so a face never shades itself.
  vec3 from = vPos + n * .09;
  float light = 0., open = 0.;
  for (int i = 0; i < 12; i++) {
    float d = dot(n, uDirs[i]);
    if (d <= 0.) continue;
    float p = d * uPower[i];
    open += p;
    light += p * lit(i, from);
  }
  float seen = open > 0. ? light / open : 0.;
  // Bounce from the floor, which the block itself shades close to the ground.
  float low = smoothstep(-.6, 3.2, vPos.y);
  light = light * mix(.72, 1.04, low) + .02 + .1 * max(-n.y, 0.) + .055 * (1. - abs(n.y)) * low;

  // The seam between two touching cubes is dark. Exposed edges stay clean and catch the light.
  vec3 f = normalize(vFace);
  vec3 near_ = mix(vMin.xyz, vMax, step(0., vLocal)) * (1. - vFree);
  vec3 edge = smoothstep(.425, .498, abs(vLocal)) * near_ * (1. - f * f * .9);
  float seam = (1. - .8 * edge.x) * (1. - .8 * edge.y) * (1. - .8 * edge.z);
  light *= seam;
  float power = 1. - .72 * uLamp.x;

  // Two layers: the coloured body, half of it metal, and a thin clear coat. The studio is close, so what a face
  // reflects drifts across the block.
  float m = vPaint.a;
  vec3 r = normalize(reflect(-v, n) * 26. + vPos - vec3(0, 5, 0));
  float shade = (.22 + .78 * seen) * seam * power;
  float graze = pow(1. - max(dot(n, v), 0.), 5.);
  vec3 body = vPaint.rgb * light * power * (1.2 - .1 * m)
    + mix(vec3(.02), vPaint.rgb * vPaint.rgb * .6 + vPaint.rgb * .5, m) * studio(r, mix(.55, .3, m)) * shade * (.26 + .6 * m);
  float coat = studio(r, .05 + .07 * vMin.w) * (.04 + .3 * graze) * shade;
  vec3 c = body + coat;

  // The heart of the block: unshaded light on every face that turns toward it, and through the seams.
  if (uLamp.y > 0.) {
    vec3 to = vec3(0, uHeart, 0) - vPos;
    float far = dot(to, to);
    c += FIRE * uLamp.y * (max(dot(n, to) / sqrt(far + .1), 0.) * (vPaint.rgb * .8 + .12) * 26. / (far + 3.)
      + max(edge.x, max(edge.y, edge.z)) * 9. * exp(-far * .035));
  }
  // The shock front and the wind are bands of light.
  vec2 band = exp(-vWave * vWave * vec2(.55, .5)) * uLamp.zw;
  c += (FIRE * 3. + .7) * band.x * (vPaint.rgb + .15) + band.y * (vPaint.rgb * .7 + .05);

  c = (1. - exp(-1.2 * c)) * 1.12;
  c = mix(12.92 * c, 1.055 * pow(max(c, 0.), vec3(1. / 2.4)) - .055, step(.0031308, c));
  colour = vec4(c + dither() / 255., 1);
}`

// The floor's shade is worked out once per frame on a small square seen from above, then stretched over the picture.
const HALF = 15
const POOL_VS = `#version 300 es
in vec2 aFloor;
void main() { gl_Position = vec4(aFloor / ${HALF}., 0, 1); }`
const poolShade = lookup => `#version 300 es
precision highp float;
precision highp int;
out vec4 shade;
` + lookup + LIGHT + `
float soft(int i, vec3 p, float radius) {
  p.y -= 4.;
  vec2 q = vec2(dot(p, uRights[i]), dot(p, uUps[i])) / uReach * .5 + .5;
  if (q.x < .02 || q.y < .02 || q.x > .98 || q.y > .98) return 1.;
  float z = -dot(p, uDirs[i]) / 60. * .5 + .5;
  vec2 t = (vec2(i % 4, i / 4) + q) / GRID;
  radius *= .5 / uReach;
  float sum = 0.;
  for (int k = 0; k < 9; k++) {
    float a = float(k) * 2.39996 + float(i);
    sum += clear_(vec3(t + sqrt((float(k) + .5) / 9.) * radius * vec2(cos(a), sin(a)) / GRID, z));
  }
  return sum / 9.;
}
void main() {
  vec2 q = (gl_FragCoord.xy / ${POOL}. * 2. - 1.) * ${HALF}.;
  float light = 0., full = 0.;
  for (int i = 0; i < 12; i++) {
    float d = uDirs[i].y * uPower[i];
    full += d;
    light += d * soft(i, vec3(q.x, .02, q.y), i < 4 ? .34 : .8);
  }
  shade = vec4(1. - light / full + dither() / 255.);
}`
const FLOOR_VS = `#version 300 es
precision highp float;
` + VIEW + `
in vec2 aFloor;
out vec3 vPos;
void main() { vPos = vec3(aFloor.x, 0, aFloor.y); gl_Position = look(vPos); }`
const FLOOR_FS = `#version 300 es
precision highp float;
uniform sampler2D uPool;
uniform vec4 uLamp;
uniform vec2 uRing;   // shock front: radius on the floor, wind
in vec3 vPos;
out vec4 colour;
const vec3 FIRE = vec3(1., .3, .06);
float dither() { return fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715)))) - .5; }
void main() {
  vec2 q = vPos.xz / ${HALF * 2}. + .5;
  const vec2 e = vec2(.55, .2) / ${POOL}.;
  float shade = .25 * (texture(uPool, q + e).r + texture(uPool, q - e).r + texture(uPool, q + vec2(-e.y, e.x)).r + texture(uPool, q + vec2(e.y, -e.x)).r);
  float d = length(vPos.xz), edge = smoothstep(14.5, 7.5, d);
  shade = shade * (.7 + .3 * shade) * .98 * edge;
  shade = 1. - (1. - shade) * (1. - .26 * uLamp.x * edge);
  shade = clamp(shade + dither() / 255., 0., 1.);
  float x = d - uRing.x;
  vec3 fire = FIRE * edge * (uLamp.y * 5. / (d * d * .5 + 9.) + uLamp.z * .5 * exp(-x * x * .5));
  colour = vec4(vec3(.05, .052, .06) * shade + fire, shade);
}`

// Four panes of glass. They only add light: a slanted reflection of the softbox, brighter near the edges.
const GLASS_VS = `#version 300 es
precision highp float;
uniform float uYaw, uTight;
uniform vec3 uGlass;   // strength, height, spare
` + VIEW + `
in vec2 aFloor;
flat out vec3 vNor;
out vec3 vPos;
out vec2 vAt;
void main() {
  float turn = uYaw + float(gl_InstanceID) * 1.5707963;
  vec2 at = aFloor / ${HALF}.;
  vec3 p = vec3(at.x * 5.04, (at.y * .5 + .5) * 9.9 * uGlass.y, 5.1);
  float s = sin(turn), c = cos(turn);
  mat3 table = mat3(c, 0, -s, 0, 1, 0, s, 0, c);
  vPos = table * p * uTight;
  vNor = table * vec3(0, 0, 1);
  vAt = vec2(at.x, p.y / 9.9);
  gl_Position = look(vPos);
}`
const GLASS_FS = `#version 300 es
precision highp float;
uniform vec4 uCamera;
uniform vec3 uGlass;
flat in vec3 vNor;
in vec3 vPos;
in vec2 vAt;
out vec4 colour;
` + STUDIO + `
void main() {
  vec3 eye = vec3(0, 4.6 + uCamera.x * uCamera.z, uCamera.y * uCamera.z);
  vec3 v = normalize(eye - vPos);
  vec3 n = vNor;
  float facing = dot(n, v);
  if (facing < 0.) { n = -n; facing = -facing; }
  vec3 r = normalize(reflect(-v, n) * 11. + vPos - vec3(0, 5, 0));
  float slant = vAt.x * .55 + vAt.y + n.x * .9;
  float sheen = smoothstep(.62, .66, slant) * smoothstep(1.02, .98, slant) + .6 * smoothstep(1.09, 1.12, slant) * smoothstep(1.24, 1.21, slant);
  vec2 rim = smoothstep(.93, 1., vec2(abs(vAt.x), abs(vAt.y * 2. - 1.)));
  float bright = (.035 + .4 * pow(1. - facing, 4.)) * studio(r, .1) + sheen * .055 * smoothstep(.1, 1., vAt.y) + max(rim.x, rim.y) * .05;
  if (dot(vNor, v) < 0.) bright *= .5;
  colour = vec4(vec3(.96, .99, 1.) * bright, .02) * uGlass.x;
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

// Draws a depth of .5 over half the map and asks the shader about it. Some drivers (the iOS Simulator is one) answer
// every comparison with "in shadow", which would paint the whole disk black.
function shadowLookup(gl, program, target) {
  const spot = gl.createRenderbuffer(), pixel = gl.createFramebuffer(), corners = gl.createBuffer(), vao = gl.createVertexArray()
  gl.bindRenderbuffer(gl.RENDERBUFFER, spot)
  gl.renderbufferStorage(gl.RENDERBUFFER, gl.RGBA8, 1, 1)
  gl.bindFramebuffer(gl.FRAMEBUFFER, pixel)
  gl.framebufferRenderbuffer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.RENDERBUFFER, spot)
  gl.bindVertexArray(vao)
  gl.bindBuffer(gl.ARRAY_BUFFER, corners)
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 0, -1, -1, 1, 0, 1]), gl.STATIC_DRAW)
  gl.enableVertexAttribArray(8)
  gl.vertexAttribPointer(8, 2, gl.FLOAT, false, 0, 0)

  const vertex = at => `#version 300 es
in vec2 aFloor;
void main() { gl_Position = vec4(${at}, 0, 1); }`
  const half = program(vertex('aFloor'), DEPTH_FS)
  gl.bindFramebuffer(gl.FRAMEBUFFER, target)
  gl.viewport(0, 0, TILES[0] * TILE, TILES[1] * TILE)
  gl.enable(gl.DEPTH_TEST)
  gl.clear(gl.DEPTH_BUFFER_BIT)
  gl.useProgram(half)
  gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
  gl.disable(gl.DEPTH_TEST)
  gl.bindFramebuffer(gl.FRAMEBUFFER, pixel)
  gl.viewport(0, 0, 1, 1)

  const found = ['hardware', 'manual'].find(name => {
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_MODE, name === 'hardware' ? gl.COMPARE_REF_TO_TEXTURE : gl.NONE)
    const filter = name === 'hardware' ? gl.LINEAR : gl.NEAREST
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter)
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter)
    const ask = program(vertex('vec2(aFloor.x * 2. + 1., aFloor.y)'), `#version 300 es
precision highp float;
out vec4 colour;
` + lookups[name] + `
void main() { colour = vec4(clear_(vec3(.25, .3, .4)), clear_(vec3(.25, .3, .6)), clear_(vec3(.75, .3, .6)), clear_(vec3(.5, .3, .6))); }`)
    gl.useProgram(ask)
    gl.uniform1i(gl.getUniformLocation(ask, 'uShadow'), 0)
    gl.clearColor(0, 0, 0, 0)
    gl.clear(gl.COLOR_BUFFER_BIT)
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
    gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, answer)
    const [front, behind, open, edge] = answer
    gl.deleteProgram(ask)
    return front > 200 && behind < 55 && open > 200 && edge > 55 && edge < 200
  }) || 'none'
  gl.deleteProgram(half)
  gl.deleteBuffer(corners)
  gl.deleteVertexArray(vao)
  gl.deleteFramebuffer(pixel)
  gl.deleteRenderbuffer(spot)
  return found
}
const answer = new Uint8Array(4)

// Resolves to a renderer, or null when WebGL2 is missing.
export async function createRenderer(canvas, instances, solidShape = geometry) {
  const gl = canvas.getContext('webgl2', { alpha: true, antialias: true, premultipliedAlpha: true, powerPreference: 'high-performance' })
  if (!gl) return null

  const names = ['aPos', 'aNor', 'iHome', 'iTarget', 'iSize', 'iSeed', 'iKind', 'iLook', 'aFloor', 'iHang', 'iDrop']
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
  const shadow = gl.createTexture()
  gl.bindTexture(gl.TEXTURE_2D, shadow)
  gl.texStorage2D(gl.TEXTURE_2D, 1, gl.DEPTH_COMPONENT24, TILES[0] * TILE, TILES[1] * TILE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_FUNC, gl.LEQUAL)
  const target = gl.createFramebuffer()
  gl.bindFramebuffer(gl.FRAMEBUFFER, target)
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, shadow, 0)
  gl.drawBuffers([gl.NONE])
  gl.readBuffer(gl.NONE)
  const lookup = shadowLookup(gl, program, target)

  const programs = {
    depth: program(DEPTH_VS, DEPTH_FS), cube: program(CUBE_VS, cubeShade(lookups[lookup])), pool: program(POOL_VS, poolShade(lookups[lookup])),
    floor: program(FLOOR_VS, FLOOR_FS), glass: program(GLASS_VS, GLASS_FS)
  }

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
    attribute(9, 3, pack(c => c.hang || swell(c)), true)
    attribute(10, 4, pack(c => c.drop || [0, 0, 0, 0]), true)
    buffer(index, gl.ELEMENT_ARRAY_BUFFER)
    return { vao, count: index.length }
  }
  const cube = shape(.494, .06)
  const floor = gl.createVertexArray()
  gl.bindVertexArray(floor)
  attribute(8, 2, new Float32Array([-HALF, HALF, HALF, HALF, -HALF, -HALF, HALF, -HALF]))

  const pool = gl.createTexture()
  gl.activeTexture(gl.TEXTURE1)
  gl.bindTexture(gl.TEXTURE_2D, pool)
  gl.texStorage2D(gl.TEXTURE_2D, 1, gl.R8, POOL, POOL)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
  const above = gl.createFramebuffer()
  gl.bindFramebuffer(gl.FRAMEBUFFER, above)
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, pool, 0)
  gl.activeTexture(gl.TEXTURE0)

  const rights = lights.map(({ dir }) => unit(cross([0, 1, .001], dir)))
  const ups = lights.map(({ dir }, i) => cross(dir, rights[i]))
  for (const name of ['cube', 'pool']) {
    const u = uniforms[name]
    gl.useProgram(programs[name])
    gl.uniform1i(u.uShadow, 0)
    gl.uniform3fv(u.uRights, rights.flat())
    gl.uniform3fv(u.uUps, ups.flat())
    gl.uniform3fv(u.uDirs, lights.flatMap(l => l.dir))
    gl.uniform1fv(u.uPower, lights.map(l => l.power))
  }
  gl.useProgram(programs.floor)
  gl.uniform1i(uniforms.floor.uPool, 1)
  gl.useProgram(programs.cube)
  gl.uniform4fv(uniforms.cube.uPaint, colours.flatMap(name => [...linear(paint[name]), metal[name] ?? .38]))
  gl.enable(gl.CULL_FACE)

  const move = (u, pose, reach) => {
    gl.uniform1f(u.uYaw, pose.yaw)
    gl.uniform1f(u.uSettle, pose.settle)
    gl.uniform1f(u.uShock, pose.shock)
    gl.uniform1f(u.uBuild, pose.build)
    gl.uniform2f(u.uOut, pose.out1, pose.out2)
    gl.uniform3f(u.uGone, pose.gone1, pose.gone2, 0)
    gl.uniform3f(u.uTrash, 0, pose.trash2, pose.trash3)
    gl.uniform4f(u.uAct, pose.sweep, pose.core, pose.lift, pose.squeeze)
    gl.uniform3f(u.uFront, pose.front, pose.jolt, pose.heart)
    gl.uniform4f(u.uDrop, pose.drop1, pose.drop2, pose.drop3, pose.undone)
    gl.uniform4f(u.uFill, pose.fill1, pose.fill2, pose.fill3, pose.fill4)
    gl.uniform1f(u.uReach, reach)
  }
  const aimed = (u, camera, frame, pose) => {
    gl.uniform4fv(u.uCamera, camera)
    gl.uniform4fv(u.uFrame, frame)
    gl.uniform1f(u.uAim, AIM + pose.aim)
  }

  // The block as each light sees it.
  function cast(pose, reach) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, target)
    gl.viewport(0, 0, TILES[0] * TILE, TILES[1] * TILE)
    gl.clear(gl.DEPTH_BUFFER_BIT)
    gl.enable(gl.POLYGON_OFFSET_FILL)
    gl.polygonOffset(2.5, 6)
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
    gl.disable(gl.POLYGON_OFFSET_FILL)
  }

  // view: the canvas in CSS pixels, and the centre and side of the square the picture is framed in.
  function draw(asked, view, scale) {
    const pose = { ...rest, ...asked }
    const width = Math.round(view.width * scale), height = Math.round(view.height * scale)
    if (canvas.width !== width || canvas.height !== height) { canvas.width = width; canvas.height = height }
    const wide = Math.max(pose.air, pose.gone1, pose.gone2, pose.trash2, pose.trash3, pose.lift, Math.min(pose.sweep, 1 - pose.sweep), Math.min(1, 6 - pose.build * 6))
    const reach = 11.5 + 5.5 * Math.min(1, wide * 5)

    gl.enable(gl.DEPTH_TEST)
    gl.depthMask(true)
    gl.disable(gl.BLEND)
    if (lookup !== 'none') cast(pose, reach)

    gl.bindFramebuffer(gl.FRAMEBUFFER, above)
    gl.viewport(0, 0, POOL, POOL)
    gl.disable(gl.DEPTH_TEST)
    gl.disable(gl.CULL_FACE)
    gl.useProgram(programs.pool)
    gl.uniform1f(uniforms.pool.uReach, reach)
    gl.bindVertexArray(floor)
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)
    gl.enable(gl.DEPTH_TEST)
    gl.enable(gl.CULL_FACE)

    gl.bindFramebuffer(gl.FRAMEBUFFER, null)
    gl.viewport(0, 0, width, height)
    gl.clearColor(0, 0, 0, 0)
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    const camera = [Math.sin(pose.pitch), Math.cos(pose.pitch), 70, 70 / 10.5 * pose.zoom]
    const frame = [view.x / view.width * 2 - 1, 1 - view.y / view.height * 2, view.side / view.width, view.side / view.height]
    // The front is brightest where it starts and dies as it grows. The wind fades in and out at the sides.
    const lamp = [pose.dim, pose.glow, Math.min(1, Math.max(0, pose.jolt - .04) * 12) * Math.exp(-pose.front * .09), Math.min(1, 12 * pose.sweep * Math.max(0, .75 - pose.sweep))]

    gl.useProgram(programs.cube)
    move(uniforms.cube, pose, reach)
    aimed(uniforms.cube, camera, frame, pose)
    gl.uniform3f(uniforms.cube.uLit, pose.lit1, pose.lit2, pose.lit3)
    gl.uniform4fv(uniforms.cube.uLamp, lamp)
    gl.uniform1f(uniforms.cube.uHeart, pose.heart)
    gl.bindVertexArray(cube.vao)
    gl.drawElementsInstanced(gl.TRIANGLES, cube.count, gl.UNSIGNED_SHORT, 0, instances.length)

    gl.bindVertexArray(floor)
    gl.depthMask(false)
    gl.enable(gl.BLEND)
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
    gl.useProgram(programs.floor)
    aimed(uniforms.floor, camera, frame, pose)
    gl.uniform4fv(uniforms.floor.uLamp, lamp)
    gl.uniform2f(uniforms.floor.uRing, pose.front, 0)
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4)

    if (solid < instances.length && pose.glass > 0) {
      gl.disable(gl.CULL_FACE)
      gl.useProgram(programs.glass)
      aimed(uniforms.glass, camera, frame, pose)
      gl.uniform1f(uniforms.glass.uYaw, pose.yaw)
      gl.uniform1f(uniforms.glass.uTight, 1 - pose.squeeze * .07)
      gl.uniform3f(uniforms.glass.uGlass, pose.glass, 1 - (1 - Math.min(1, pose.build * 3.2)) ** 4, 0)
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, 4)
      gl.enable(gl.CULL_FACE)
    }
  }
  return { draw, gl }
}

// Where a point on the turntable lands on the page, in the same CSS pixels as view.
export function project([x, y, z], pose, view) {
  const s = Math.sin(pose.yaw), c = Math.cos(pose.yaw)
  const across = c * x + s * z, toward = c * z - s * x, up = y - AIM - (pose.aim || 0)
  const depth = 70 - up * Math.sin(pose.pitch) - toward * Math.cos(pose.pitch)
  const scale = 70 / 10.5 * pose.zoom / depth * view.side / 2
  return { x: view.x + across * scale, y: view.y - (up * Math.cos(pose.pitch) - toward * Math.sin(pose.pitch)) * scale }
}

// Where a cube hangs when the disk does not say: the block swells, so neighbours drift apart.
function swell({ home: [x, y, z], seed, level, slide }) {
  const wide = level === 3 ? 1.95 : 1.55
  return [x * wide + (seed[0] - .5) * .8 + (slide === 1 ? .3 : 0), y * 1.55 + (seed[1] - .5) * .6, z * wide + (seed[2] - .5) * .8 + (slide === 2 ? .3 : 0)]
}
