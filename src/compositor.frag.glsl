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
const vec3 luma = vec3(0.2126, 0.7152, 0.0722);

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

vec3 blend(vec3 a, vec3 b) {
    if (weight == 0.0) return a;
    if (mode == 1) return a + weight * b;
    if (mode == 2) return mix(a, 1.0 - (1.0 - a) * (1.0 - b), weight);
    if (mode == 3) return mix(a, a * b, weight);
    if (mode == 4) return mix(a, abs(a - b), weight);
    if (mode == 5) return mix(a, b, weight * smoothstep(0.2, 0.8, dot(b, luma)));
    if (mode == 6) {
        if (weight == 1.0) return b;
        float edge = fwidth(uv.x);
        return mix(a, b, 1.0 - smoothstep(weight - edge, weight + edge, uv.x));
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

void main() {
    vec2 sampleUV = fold(uv);
    vec3 a = texture(deckA, sampleUV).rgb;
    vec3 rgb = dual ? blend(a, texture(deckB, sampleUV).rgb) : a;
    color = vec4(grade(rgb), 1.0);
}
