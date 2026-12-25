// SPDX-License-Identifier: GPL-3.0-only
#version 330 core
in vec2 uv;
out vec4 color;
uniform sampler2D deckA;
uniform sampler2D deckB;
uniform bool dual;
uniform int mode;
uniform float weight;
uniform int sectors;
uniform float aspect;
uniform float hue;
uniform float saturation;
uniform float brightness;
uniform float bloom;
uniform float uVignette;
uniform float uChromatic;
uniform int mirror;
uniform float uAudioEnergy;
uniform float uBeatClockWeight;
uniform float uBeatClockMix;
uniform float uTime;
uniform vec2 pixelSize;
const vec3 luma = vec3(0.2126, 0.7152, 0.0722);
const float tau = 6.28318530718;

vec2 mirrorUV(vec2 st) {
    if ((mirror & 1) != 0) st.x = min(st.x, 1.0 - st.x);
    if ((mirror & 2) != 0) st.y = min(st.y, 1.0 - st.y);
    return st;
}

vec2 fold(vec2 st) {
    if (sectors == 1) return st;
    vec2 p = (st - 0.5) * vec2(aspect, 1.0);
    float r = length(p);
    if (r == 0.0) return st;
    float wedge = 6.28318530718 / float(sectors);
    float theta = mod(atan(p.y, p.x), wedge);
    theta = min(theta, wedge - theta);
    return vec2(cos(theta) / aspect, sin(theta)) * r + 0.5;
}

vec3 blend(vec3 a, vec3 b, vec2 st) {
    // In silence the knob is the crossfade, including at its endpoints.
    if (mode == 8) {
        float swing = 0.5 - 0.5 * cos(tau * 1.7 * uTime);
        float audioMix = mix(weight, swing, smoothstep(0.0, 0.7, uAudioEnergy));
        return mix(a, b, mix(audioMix, uBeatClockMix, uBeatClockWeight));
    }
    if (weight == 0.0) return a;
    if (mode == 1) return a + weight * b;
    if (mode == 2) return mix(a, 1.0 - (1.0 - a) * (1.0 - b), weight);
    if (mode == 3) return mix(a, a * b, weight);
    if (mode == 4) return mix(a, abs(a - b), weight);
    if (mode == 5) return mix(a, b, weight * smoothstep(0.2, 0.8, dot(b, luma)));
    if (mode == 6) {
        if (weight == 1.0) return b;
        float edge = fwidth(uv.x);
        return mix(a, b, 1.0 - smoothstep(weight - edge, weight + edge, st.x));
    }
    if (mode == 7 || mode == 9) {
        if (weight == 1.0) return b;
        vec2 p = (st - 0.5) * vec2(aspect, 1.0);
        float r = length(p);
        float corner = 0.5 * length(vec2(aspect, 1.0));
        if (mode == 7) {
            float radius = (1.0 - weight) * corner;
            return mix(a, b, smoothstep(radius - pixelSize.y, radius + pixelSize.y, r));
        }
        float angle = r > 0.0 ? atan(p.y, p.x) : 0.0;
        float sweep = fract(angle / tau + 1.5 * r / corner - 0.35 * uTime);
        // Feather both sides of the moving band, including its wrapped seam.
        float edge = clamp(pixelSize.y / max(r, pixelSize.y), 0.001, 0.025);
        float center = weight * 0.5;
        float dist = abs(fract(sweep - center + 0.5) - 0.5);
        return mix(a, b, 1.0 - smoothstep(center - edge, center + edge, dist));
    }
    if (mode == 10) return mix(a, b, weight * (1.0 - smoothstep(0.15, 0.75, dot(a, luma))));
    if (mode == 11) {
        if (weight == 1.0) return b;
        vec2 p = (st - 0.5) * vec2(aspect, 1.0);
        float r = length(p);
        float angle = r > 0.0 ? atan(p.y, p.x) : 0.0;
        float tri = abs(fract(6.0 * angle / tau) - 0.5) * 2.0;
        float edge = clamp((12.0 / tau) * pixelSize.y / max(r, pixelSize.y), 0.002, 0.08);
        return mix(a, b, 1.0 - smoothstep(weight - edge, weight + edge, tri));
    }
    if (mode == 12) {
        if (weight == 1.0) return b;
        float amp = (0.10 + 0.05 * uAudioEnergy) * 4.0 * weight * (1.0 - weight);
        float boundary = weight + amp * sin(tau * (2.5 * st.y - 0.9 * uTime));
        float edge = max(pixelSize.x * 2.5, 0.008);
        return mix(a, b, 1.0 - smoothstep(boundary - edge, boundary + edge, st.x));
    }
    if (mode == 13) {
        if (weight == 1.0) return b;
        vec2 p = (st - 0.5) * vec2(aspect, 1.0);
        float r = length(p);
        float corner = 0.5 * length(vec2(aspect, 1.0));
        float pulse = max(uAudioEnergy, uBeatClockWeight * uBeatClockMix);
        float phase = 5.0 * (r / corner) - 0.45 * uTime - 0.65 * pulse;
        float tri = abs(fract(phase) - 0.5) * 2.0;
        float fill = clamp(weight + 0.18 * pulse * 4.0 * weight * (1.0 - weight), 0.0, 1.0);
        float edge = clamp(10.0 * pixelSize.y / corner, 0.004, 0.05);
        return mix(a, b, 1.0 - smoothstep(fill - edge, fill + edge, tri));
    }
    return mix(a, b, weight);
}

// Rotate around the neutral grey axis. The neutral grade is an identity.
vec3 grade(vec3 rgb) {
    if (hue != 0.0) {
        vec3 axis = vec3(0.57735026919);
        float angle = radians(hue);
        rgb = rgb * cos(angle) + cross(axis, rgb) * sin(angle) +
              axis * dot(axis, rgb) * (1.0 - cos(angle));
    }
    return clamp(mix(vec3(dot(rgb, luma)), rgb, saturation) * brightness, 0.0, 1.0);
}

vec3 composite(vec2 st) {
    st = mirrorUV(st);
    vec2 sampleUV = fold(st);
    vec3 a = texture(deckA, sampleUV).rgb;
    return grade(dual ? blend(a, texture(deckB, sampleUV).rgb, st) : a);
}

const vec2 taps[8] = vec2[8](
    vec2(1, 0), vec2(-1, 0), vec2(0, 1), vec2(0, -1),
    vec2(0.55, 0.55), vec2(0.55, -0.55), vec2(-0.55, 0.55), vec2(-0.55, -0.55)
);

void main() {
    vec3 rgb = composite(uv);
    if (uChromatic > 0.0) {
        float amount = uChromatic * (0.4 + 0.6 * uAudioEnergy);
        vec2 p = (uv - 0.5) * vec2(aspect, 1.0);
        float radius = length(p) / (0.5 * length(vec2(aspect, 1.0)));
        vec2 offset = (uv - 0.5) * (0.045 * amount * radius);
        rgb.r = composite(clamp(uv + offset, 0.0, 1.0)).r;
        rgb.b = composite(clamp(uv - offset, 0.0, 1.0)).b;
    }
    if (bloom > 0.0) {
        vec3 glow = vec3(0.0);
        vec2 spread = pixelSize * max(2.5, 0.018 / pixelSize.y);
        for (int i = 0; i < 8; ++i) {
            vec3 tap = composite(clamp(uv + taps[i] * spread, 0.0, 1.0));
            glow += tap * smoothstep(0.45, 0.85, dot(tap, luma));
        }
        // Screen with the eight-tap average at up to 75% strength. The cap
        // preserves headroom and keeps the slope positive for a fixed halo.
        vec3 halo = glow * (bloom * 0.75 / 8.0);
        rgb += (1.0 - rgb) * halo;
    }
    if (uVignette > 0.0) {
        vec2 p = (uv - 0.5) * vec2(aspect, 1.0);
        float radius = length(p) / (0.5 * length(vec2(aspect, 1.0)));
        rgb *= 1.0 - uVignette * smoothstep(0.30, 1.0, radius);
    }
    color = vec4(rgb, 1.0);
}
