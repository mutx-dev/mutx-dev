#include <metal_stdlib>
using namespace metal;

namespace Cleanup {
constant float tau = 6.28318530718f;
constant float3 copper = float3(1.0, 0.172, 0.022);
constant float3 amber = float3(1.0, 0.44, 0.068);
constant float3 heat = float3(1.0, 0.77, 0.40);
constant float3 pearl = float3(1.0, 0.96, 0.85);

float2 rotate(float2 p, float radians) {
    float c = cos(radians), s = sin(radians);
    return float2(c * p.x - s * p.y, s * p.x + c * p.y);
}

float spark(float distance, float width) {
    float d = distance / max(0.0005f, width);
    return 1.0 / (1.0 + d * d);
}

float random(float2 p) {
    float3 h = fract(float3(p.xyx) * float3(0.1371, 0.1037, 0.1491));
    h += dot(h, h.yzx + 31.32);
    return fract((h.x + h.y) * h.z);
}

float grain(float2 uv) {
    float2 cell = floor(uv), f = fract(uv);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(random(cell), random(cell + float2(1, 0)), f.x),
               mix(random(cell + float2(0, 1)), random(cell + 1), f.x), f.y);
}

// Project streams onto a polar grid. Each lane has its own mass and period.
float3 dust(float2 uv, float t, float twist, float burst) {
    float r = length(uv), a = atan2(uv.y, uv.x) / tau + 0.5;
    float3 result = 0.0;
    for (int layer = 0; layer < 3; layer++) {
        float count = 103.0 + 51.0 * layer;
        float angle = fract(a + r * twist * (1.0 + layer * 0.09) - t * twist * 0.45) * count;
        float lane = floor(angle);
        float seed = random(float2(lane + 97.0 * layer, 43.18));
        float velocity = 0.44 + seed * 1.28;
        float target = fract(seed * 44.27 - t * velocity * 0.49) * 1.86;
        if (burst > 0) target = (0.18 + 2.51 * seed) * burst;
        float spread = max(r, 0.24f) * tau / count;
        float x = (fract(angle) - 0.5) * spread;
        float y = r - target;
        float width = 0.0011 + 0.0028 * seed;
        float trail = 0.008 + 0.042 * seed + 0.083 * burst * (1.0 - burst);
        float2 delta = float2(x / width, y / trail);
        float luminosity = max(0.0f, 1.0 - dot(delta, delta));
        result += mix(copper, heat, seed) * luminosity * luminosity * (0.2 + 2.6 * seed);
    }
    return result * smoothstep(0.14f, 0.37f, r) * (1.0 - smoothstep(1.02f, 1.85f, r));
}

// A bright moving front scours a ribbon of closely spaced filaments.
float3 sweep(float2 p, float time, float release) {
    float t = time * 4.55 + 1.36 * smoothstep(0.0f, 0.53f, time) + release * 2.13;
    float collapse = smoothstep(0.0f, 0.63f, release);
    float r = length(p);
    float a = atan2(p.y, p.x);
    float q = fract((t - a) / tau);
    float radius = 0.76 - 0.61 * collapse;
    float sinuous = 0.06 * sin(4.0 * a + t * 0.43) + 0.038 * sin(2.0 * a - t);
    float offset = r - radius - sinuous;
    float3 color = dust(p, time, 0.18, 0.0) * (0.38 + 0.47 * (1.0 - collapse));
    for (int i = 0; i < 3; i++) {
        float k = float(i);
        float phase = t - 0.32 * k;
        float back = fract((phase - a) / tau);
        float s = offset + 0.080 * k - 0.22 * back
            + 0.058 * sin(phase + back * 9.0 + k * 1.8) * back;
        float span = 0.022 + 0.13 * back;
        float lobe = s / span;
        float strand = 0.5 + 0.5 * cos(26.0 * lobe + sin(back * 14.0 - k) * 3);
        float glint = spark(s, span) * (1.0 - back) * (1.0 - back);
        float3 tint = mix(heat, copper, smoothstep(0.02f, 0.65f, back + k * 0.17));
        color += tint * glint * (0.5 + 2.0 * strand * strand);
        color += tint * spark(s, 0.005 + 0.006 * back) * (2.1 - back) * (1.0 - back);
    }
    float head = length(float2(offset, min(q, 1.0 - q) * 2.95));
    color += amber * 0.46 * spark(offset, 0.16);
    color += heat * 3.2 * spark(head, 0.094) + pearl * 7.6 * spark(head, 0.024);
    return color;
}

// A nested gyroscope with three independently rotating axes and staggered collapses.
float3 deep(float2 p, float time, float release) {
    float3 color = dust(p, time * 0.58, -0.07, 0.0) * 0.54;
    float r = length(p);
    float stage = smoothstep(0.0f, 0.48f, time);
    for (int i = 0; i < 3; i++) {
        float k = float(i);
        float fall = smoothstep(0.01 * k + k * 0.102, 0.42 + k * 0.112, release);
        float radius = (0.57 + 0.21 * k) * (1.0 - 0.99 * fall);
        float pitch = 0.82 - (0.34 + 0.185 * sin(time * 2.2 + k * 1.36)) * stage;
        float phase = (0.65 + k * 0.27) * time + k * 1.25 + 0.63 + fall * 0.8;
        float2 local = rotate(p, phase);
        float2 u = local * float2(1, 1.0 / pitch);
        float arc = atan2(u.y, u.x);
        float d = (length(u) - radius) * pitch;
        float depth = 0.45 + 0.55 * smoothstep(-0.2f, 0.34f, local.y);
        float path = arc + time * (i == 1 ? -2.71 : 2.35) + k * 3.4;
        float ribs = 0.5 + 0.5 * cos(path * 112 + d * 59);
        float hot = powr(max(0.0f, cos(path * 2.0)), 9.0);
        float3 tint = mix(k > 1 ? copper : amber, heat, hot);
        float body = smoothstep(-0.076f, -0.040f, d) * (1.0 - smoothstep(0.019f, 0.036f, d));
        float specular = 0.93 * spark(d - 0.024, 0.0045)
            + 0.48 * spark(d + 0.05, 0.003) + 0.19 * spark(d + 0.078, 0.002);
        color *= 1.0 - 0.63 * body * depth;
        color += tint * (specular + body * (0.3 + ribs * ribs * 1.24)) * (depth + hot * 0.88);
        color += copper * spark(d, 0.076) * 0.50 * depth;
        color += pearl * spark(d - 0.013, 0.004) * (0.63 + 4.6 * hot);
        color += tint * hot * spark(d, 0.063) * 2.14;
    }
    float pulse = 0.04 + 0.011 * cos(time * 7.5) + release * 0.12;
    color += heat * 3.2 * spark(r, pulse) + amber * 0.45 * spark(r, 0.24);
    return color;
}

// Bent light above and below the rim, with a much brighter, nearer equatorial disk.
float3 moab(float2 p, float time, float release) {
    float wind = smoothstep(0.0f, 0.61f, time);
    float collapse = smoothstep(0.0f, 0.19f, release);
    float scale = 1 - 0.88 * collapse;
    float2 x = rotate(p, 0.20 + 0.09 * wind + sin(time * 1.6) * 0.096) / scale;
    float r = length(x);
    float eye = 0.584 - 0.205 * wind + 0.018 * sin(7.31 * time);
    float d = r - eye;
    float angle = atan2(x.y, x.x);
    float3 color = dust(x, time * 1.43, 0.215, 0.0) * 0.91;
    float doppler = 0.58 + 0.42 * cos(angle - 3.5);
    float warp = angle + time * (-2.59) + log(max(r, 0.002f)) * 6.4;
    float bend = r + smoothstep(-0.41f, 0.34f, x.y) * abs(x.y) * 0.63;
    float lane = bend - eye;
    float2 flow = float2(cos(warp), sin(warp));
    float haze = grain(flow * 6.7 + lane * 9.8) + 0.42 * grain(flow * 3.8 + lane * 72.0);
    float bands = sin(lane * 177 + haze * 4.75 + 2 * cos(5 * angle - 2 * time));
    float glow = (0.35 + doppler) * (haze + 0.29);
    color += copper * glow * spark(lane - 0.11, 0.24) * (0.78 + 0.22 * bands);
    color += amber * glow * spark(lane - 0.049, 0.066) * (1.3 + 0.63 * bands);
    color += heat * glow * spark(lane - 0.035, 0.014);
    color *= smoothstep(-0.03f, 0.009f, d);
    color += copper * 0.58 * spark(d * (d > 0 ? 1 : 3.1), 0.064);
    color += heat * (2.3 + doppler) * spark(d, 0.0065) + amber * spark(d - 0.021, 0.005);
    float band = x.y - 0.066 - 0.027 * cos(x.x * 2.2);
    float jet = 1.0 - smoothstep(0.12f, 1.54f, abs(x.x));
    float disk = abs(band) / (0.72 + 0.55 * abs(x.x));
    float cloud = grain(float2(disk * 45, x.x * 1.42 + time * 2.93));
    float filaments = 0.55 + 0.45 * cos(434 * disk + cloud * 3.7);
    float speed = jet * (0.79 + 0.21 * cos(8.0 * x.x + time * 10.1));
    color += copper * speed * spark(disk, 0.09) * (1.25 + filaments + 0.62 * cloud);
    color += amber * speed * spark(disk, 0.036) * (1.88 + 3.3 * filaments);
    color += pearl * speed * spark(disk, 0.008) * 4.6;
    color += heat * spark(length(x - float2(-eye, 0.07)), 0.061) * 2.57;
    return color;
}

float3 burst(float2 p, int level, float release) {
    float delay = level == 3 ? 0.115 : 0.03;
    float t = smoothstep(delay, 0.87f, release);
    float spray = 1.0 - (1.0 - t) * (1.0 - t);
    float decay = 1.0 - smoothstep(0.34f, 0.98f, release);
    float r = length(p);
    float intensity = sin(M_PI_F * min(1.0f, release * 2.63));
    intensity = intensity * intensity * intensity;
    float3 color = (0.13 + level * 0.18) * heat * intensity * spark(r, 0.161 + level * 0.053);
    if (level != 3) {
        float k = level == 1 ? 1.18 : 0.9;
        color += dust(rotate(p, t * k), 0.13, level == 1 ? -0.19 : 0.06, max(0.0001f, spray)) * (1 + k) * decay;
        return color;
    }
    float flare = (1 - smoothstep(0.07f, 1.63f, abs(p.x))) * intensity;
    float2 slant = rotate(p, 0.269);
    color += heat * 2.05 * flare * spark(slant.y, 0.024);
    color += heat * 6.33 * intensity * spark(r, 0.073);
    color += amber * 0.79 * intensity * spark(r, 0.43);
    float angle = atan2(p.y, p.x);
    float edge = r - (1.91 * spray);
    float shock = grain(rotate(p, 0.076 * release) * 12.35) + 0.35 * grain(p * 34.0);
    float front = edge + (shock - 0.66) * 0.095 * spray;
    float wave = decay * smoothstep(0.002f, 0.075f, t);
    color += pearl * spark(front, 0.004 + 0.012 * t) * wave * 2.06;
    color += amber * spark(front + 0.037, 0.054) * wave * shock;
    color += copper * spark(edge + 0.12, 0.11) * wave * (0.46 + shock);
    color += heat * spark(r - spray * 1.46, 0.004) * wave;
    float rays = powr(grain(float2(cos(angle), sin(angle)) * 62.0), 5.0);
    color += heat * rays * wave * 1.47 * spark(edge + 0.20, 0.26);
    color += dust(p, 0.142, 0.018, max(0.0001f, spray)) * 2.48 * decay;
    return color;
}
}

half4 cleanupLight(float2 position, half4 color, float2 size, float level, float time, float release) {
    float2 p = (position - size * 0.5) / min(size.y * 0.416, size.x * 0.29);
    float3 light;
    if (level < 1.5) light = Cleanup::sweep(p, time, release);
    else if (level < 2.5) light = Cleanup::deep(p, time, release);
    else light = Cleanup::moab(p, time, release);
    light *= 1.0 - smoothstep(level > 2.5 ? 0.055f : 0.32f, level > 2.5 ? 0.26f : 0.86f, release);
    if (release > 0) light += Cleanup::burst(p, int(level), release);
    float edge = smoothstep(0.0f, 0.14f, min(position.x, size.x - position.x) / size.x);
    // Keep the outside edge clear of the result text and the bottom of the window.
    edge *= smoothstep(0.0f, 0.086f, min(position.y, size.y - position.y) / size.y);
    float3 rgb = saturate(1.0 - exp(-light)) * edge;
    float alpha = max(max(rgb.r, rgb.g), rgb.b);
    return half4(half3(rgb), half(alpha)) * color.a;
}

// A single full-screen triangle covers only the small transparent dial layer.
vertex float4 cleanupVertex(uint id [[vertex_id]]) {
    float2 corner = float2((id << 1) & 2, id & 2);
    return float4(corner * 2.0 - 1.0, 0.0, 1.0);
}

fragment half4 cleanupFragment(float4 position [[position]], constant float4 *frame [[buffer(0)]]) {
    float4 area = frame[0];
    return cleanupLight(position.xy, half4(frame[1].y), area.xy, area.z, area.w, frame[1].x);
}
