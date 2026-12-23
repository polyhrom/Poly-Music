#include <flutter/runtime_effect.glsl>

// Poly Music — Chromatic Metaball Gooey Loader
// 6 graduated orbiting droplets with razor-thin electric blue/cyan & subtle amber
// chromatic dispersion fringe that smoothly fuse into a liquid arc and pinch apart.

uniform vec2 uSize;     // 0, 1: logical pixel dimensions
uniform float uTime;    // 2: animation time in seconds
uniform float uLight;   // 3: 0.0 = dark (#000000 bg -> white core), 1.0 = light (#F4F3EE bg -> obsidian core)
uniform float uColorR;  // 4: optional tint override (-1.0 = auto theme)
uniform float uColorG;  // 5
uniform float uColorB;  // 6

out vec4 fragColor;

void main() {
  vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));
  vec2 p = uv - vec2(0.5);
  // Keep circular aspect ratio
  float aspect = uSize.x / max(uSize.y, 1.0);
  if (aspect > 1.0) {
    p.x *= aspect;
  } else {
    p.y /= max(aspect, 0.001);
  }

  // Fast reject outside orbit area
  if (dot(p, p) > 0.245) {
    fragColor = vec4(0.0);
    return;
  }

  float cycle = (uTime / 4.0) * 6.283185307;
  float orbitR = 0.295;
  float rawFuse = 0.5 - 0.5 * cos(cycle);
  float fuse = rawFuse * rawFuse * (3.0 - 2.0 * rawFuse);
  float spread = 1.0 - fuse * 0.50;
  float baseSpin = 1.727876 + uTime * 1.45;

  float fCore = 0.0;
  float fRim = 0.0;
  float fWarm = 0.0;

  vec2 warmOff = vec2(0.011, -0.009);

  // 6 graduated blobs (unrolled-friendly compile-time constants)
  for (int i = 0; i < 6; i++) {
    float rBase = 0.114;
    float slot = 0.0;
    float fracIdx = 0.0;
    if (i == 1) { rBase = 0.092; slot = 1.08; fracIdx = 0.2; }
    else if (i == 2) { rBase = 0.077; slot = 2.04; fracIdx = 0.4; }
    else if (i == 3) { rBase = 0.064; slot = 2.94; fracIdx = 0.6; }
    else if (i == 4) { rBase = 0.053; slot = 3.76; fracIdx = 0.8; }
    else if (i == 5) { rBase = 0.043; slot = 4.50; fracIdx = 1.0; }

    float catchup = sin(cycle - float(i) * 0.22) * 0.14 * fracIdx;
    float ang = baseSpin - slot * spread + catchup;
    vec2 center = vec2(cos(ang), sin(ang)) * orbitR;

    float rad = rBase * (1.0 + 0.08 * fuse);
    float invR2 = 1.0 / (rad * rad);
    float radRim = rad * 1.115;
    float invRim2 = 1.0 / (radRim * radRim);

    vec2 d = p - center;
    float d2 = dot(d, d);
    fCore += exp(-d2 * invR2);
    fRim += exp(-d2 * invRim2);

    vec2 dw = d + warmOff;
    fWarm += exp(-dot(dw, dw) * invR2);
  }

  float coreMask = smoothstep(0.39, 0.47, fCore);
  float rimOuter = smoothstep(0.31, 0.44, fRim) * (1.0 - coreMask);
  float cyanRing = smoothstep(0.24, 0.39, fRim) * (1.0 - coreMask);
  float warmEdge = smoothstep(0.37, 0.50, fWarm) * (1.0 - coreMask) * (0.35 + 0.65 * fuse);

  float alpha = max(coreMask, clamp(rimOuter * 1.1 + cyanRing * 0.55 + warmEdge * 0.45, 0.0, 1.0));
  if (alpha < 0.008) {
    fragColor = vec4(0.0);
    return;
  }

  vec3 coreCol;
  vec3 rimCol;
  if (uColorR >= 0.0) {
    coreCol = vec3(uColorR, uColorG, uColorB);
    float luma = dot(coreCol, vec3(0.299, 0.587, 0.114));
    if (luma < 0.45) {
      rimCol = vec3(0.04, 0.36, 1.0) * rimOuter + vec3(0.0, 0.74, 1.0) * cyanRing + vec3(1.0, 0.45, 0.10) * warmEdge;
    } else {
      rimCol = vec3(0.12, 0.54, 1.0) * rimOuter + vec3(0.09, 0.84, 1.0) * cyanRing + vec3(1.0, 0.53, 0.18) * warmEdge;
    }
  } else if (uLight > 0.5) {
    // Obsidian black core + vivid cobalt/cyan + subtle amber fringe on Light Paper
    coreCol = vec3(0.035, 0.039, 0.055);
    rimCol = vec3(0.04, 0.36, 1.0) * rimOuter + vec3(0.0, 0.74, 1.0) * cyanRing + vec3(1.0, 0.45, 0.10) * warmEdge;
  } else {
    // Crisp white core + vivid cobalt/cyan + subtle amber fringe on Dark OLED #000000
    coreCol = vec3(0.965, 0.969, 0.980);
    rimCol = vec3(0.12, 0.54, 1.0) * rimOuter + vec3(0.09, 0.84, 1.0) * cyanRing + vec3(1.0, 0.53, 0.18) * warmEdge;
  }

  vec3 col = clamp(coreCol * coreMask + rimCol * (1.0 - coreMask), 0.0, 1.0);
  // Premultiplied alpha for Flutter FragmentShader
  fragColor = vec4(col * alpha, alpha);
}
