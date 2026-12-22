#include <flutter/runtime_effect.glsl>

// Poly Music — Lava Graphite Special Theme GPU Fragment Shader
// Renders a continuous, velvety grainy thermal lava-lamp wave ribbon
// (fiery burnt-amber -> incandescent cream core -> cool ice-teal/sapphire ->
// deep pitch-obsidian darkness below) with subtle fine film grain.

uniform vec2 uSize;        // 0, 1: logical pixel dimensions
uniform float uTime;       // 2: animation phase (seconds)
uniform float uEnergy;     // 3: 0.0 paused .. 1.0 playing
uniform float uGrain;      // 4: fine analog grain intensity (~0.045)
uniform float uCenterLeft; // 5: normalized [0..1] left edge of center pane
uniform float uCenterRight;// 6: normalized [0..1] right edge of center pane
uniform float uMode;       // 7: 0.0 = desktop cross-pane, 1.0 = mobile hero, 2.0 = mobile player halo
uniform float uTintR;      // 8: custom accent tint red [0..1]
uniform float uTintG;      // 9: custom accent tint green [0..1]
uniform float uTintB;      // 10: custom accent tint blue [0..1]
uniform float uTintStrength;// 11: 0.0 = signature ember/ice, 1.0 = custom tinted molten plasma

out vec4 fragColor;

// Fast high-frequency hash for ultra-fine film grain (zero blocky artifacts).
float hash12(vec2 p) {
  vec3 p3 = fract(vec3(p.xyx) * 0.1031);
  p3 += dot(p3, p3.yzx + 33.33);
  return fract((p3.x + p3.y) * p3.z);
}

// C2-continuous quintic 2D value noise — eliminates integer cell-boundary creases.
float vnoise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  float a = hash12(i);
  float b = hash12(i + vec2(1.0, 0.0));
  float c = hash12(i + vec2(0.0, 1.0));
  float d = hash12(i + vec2(1.0, 1.0));
  return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float fbm(vec2 p) {
  float v = 0.0;
  float amp = 0.54;
  mat2 rot = mat2(0.80, 0.60, -0.60, 0.80);
  // 3 octaves: silky lava smoothness, ~30% faster on mobile GPUs.
  for (int i = 0; i < 3; i++) {
    v += amp * vnoise(p);
    p = rot * p * 2.04 + vec2(1.7, 9.2);
    amp *= 0.48;
  }
  return v;
}

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec2 uv = frag / max(uSize, vec2(1.0));
  // uTime is already smoothly phase-integrated on the CPU so play/pause
  // transitions never jump or twitch.
  float t = uTime;

  // Exact OLED pitch-obsidian base (#020304 = 2/255, 3/255, 4/255) for seamless merge.
  vec3 obsidian = vec3(0.007843, 0.011765, 0.015686);
  vec3 col = obsidian;

  // Custom color-grade molten palette derived from uTint (e.g. crimson-black plasma).
  vec3 tint = clamp(vec3(uTintR, uTintG, uTintB), 0.0, 1.0);
  float tintLum = dot(tint, vec3(0.299, 0.587, 0.114));
  vec3 tDeep  = tint * 0.36;
  vec3 tMain  = clamp(tint * 1.14, 0.0, 1.0);
  vec3 tCore  = mix(tint, vec3(1.0, 0.96, 0.94), 0.76);
  vec3 tCool  = mix(tint * 0.56, vec3(max(tintLum, 0.25)) * vec3(0.68, 0.74, 0.86), 0.24);
  vec3 tAbyss = tint * 0.20;
  float ts = clamp(uTintStrength, 0.0, 1.0);

  vec3 cEmberDeep = mix(vec3(0.48, 0.11, 0.05), tDeep, ts);
  vec3 cFireAmber = mix(vec3(0.95, 0.39, 0.13), tMain, ts);
  vec3 cCoreCream = mix(vec3(1.00, 0.92, 0.80), tCore, ts);
  vec3 cIceTeal   = mix(vec3(0.46, 0.77, 0.88), tCool, ts);
  vec3 cSapphire  = mix(vec3(0.11, 0.25, 0.46), tAbyss, ts);

  // Smooth horizontal-flow ridge noise (low y-frequency so d = uv.y - ridge stays
  // strictly monotonic with ZERO domain-warp folds, cusps, or slit seams).
  float rNoise1 = fbm(vec2(uv.x * 1.9 + t * 0.30, uv.y * 0.32 - t * 0.14));
  float rNoise2 = fbm(vec2(uv.x * 1.3 - t * 0.20, uv.y * 0.26 + t * 0.16));
  float ridgeOrganic = ((rNoise1 * 0.62 + rNoise2 * 0.38) - 0.5) * (0.11 + 0.02 * uEnergy);

  // Rich 2D fluid marbling used purely for organic thickness & luminous flow.
  vec2 warpUv = vec2(uv.x * 2.2, uv.y * 1.8);
  float n1 = fbm(warpUv + vec2(t * 0.32, -t * 0.16));
  float n2 = fbm(warpUv * 1.35 + vec2(-t * 0.22, t * 0.20) + vec2(n1 * 0.72));
  float marble = (n2 - 0.5);

  float grainEdgeMask = 1.0;

  if (uMode < 0.5) {
    // MODE 0: Desktop continuous cross-pane lava wave (v6 exact composition).
    float x = uv.x;
    float baseRidge =
        0.265
        - 0.055 * cos((x - 0.22) * 5.6 + t * 0.55)
        + 0.072 * sin((x - 0.46) * 4.4 - t * 0.38)
        - 0.038 * cos(x * 8.2 + t * 0.72)
        + ridgeOrganic * 0.85;

    float d = uv.y - baseRidge;

    float breath = 1.0 + 0.055 * sin(t * 2.2) * uEnergy;
    float thickness =
        (0.084 + 0.014 * uEnergy) * breath
        + 0.030 * sin(x * 5.0 - t * 0.45)
        + 0.022 * (n1 - 0.5)
        + 0.014 * marble;

    float coreMask = exp(-pow(d / (thickness * 0.35), 2.0));
    float upperOffset = d + thickness * 0.58;
    float upperFire = exp(-pow(upperOffset / (thickness * 0.92), 2.0));
    float emberTail = exp(-pow((d + thickness * 1.22) / (thickness * 1.45), 2.0));
    float lowerOffset = d - thickness * 0.66;
    float iceTeal = exp(-pow(lowerOffset / (thickness * 0.88), 2.0));
    float deepSapphire = exp(-pow((d - thickness * 1.42) / (thickness * 1.60), 2.0));
    float underEmber = exp(-pow((d - thickness * 1.15) / (thickness * 0.42), 2.0)) * 0.42;

    vec3 waveCol = vec3(0.0);
    waveCol += cEmberDeep * emberTail * 0.72;
    waveCol += cFireAmber * upperFire * 0.96;
    waveCol += cCoreCream * coreMask * 0.92;
    waveCol += cIceTeal   * iceTeal * 0.84;
    waveCol += cSapphire  * deepSapphire * 0.78;
    waveCol += cFireAmber * underEmber * 0.48;

    float inLeft  = smoothstep(uCenterLeft - 0.06, uCenterLeft + 0.04, x);
    float inRight = 1.0 - smoothstep(uCenterRight - 0.04, uCenterRight + 0.06, x);
    float centerBoost = mix(0.62, 1.0, inLeft * inRight);

    float horizFade = smoothstep(0.0, 0.04, x) * (1.0 - smoothstep(0.96, 1.0, x));
    float bRaw = 1.0 - smoothstep(0.32, 0.58, uv.y);
    float bottomDarkness = bRaw * bRaw;
    float topSoft = smoothstep(0.0, 0.09, uv.y);

    float intensity = (0.72 + 0.34 * uEnergy) * centerBoost * horizFade * bottomDarkness * topSoft;
    col += waveCol * intensity;
    grainEdgeMask = topSoft * (1.0 - smoothstep(0.46, 0.66, uv.y));
  } else if (uMode < 1.5) {
    // MODE 1: Mobile Home full-bleed "Моя волна" thermal lava stage (seam-free).
    float x = uv.x;
    float ridge =
        0.43
        - 0.14 * sin(x * 4.0 + t * 0.48)
        + 0.075 * cos(x * 6.4 - t * 0.34)
        + ridgeOrganic * 0.92;
    float d = uv.y - ridge;
    float thick = 0.175 + 0.042 * sin(x * 3.6 + t * 0.38) + 0.022 * marble;

    float core = exp(-pow(d / (thick * 0.39), 2.0));
    float fire = exp(-pow((d + thick * 0.54) / (thick * 0.96), 2.0));
    float teal = exp(-pow((d - thick * 0.60) / (thick * 0.94), 2.0));
    float deep = exp(-pow((d - thick * 1.32) / (thick * 1.55), 2.0));

    // Secondary glowing plume gently drifting in lower-right of hero.
    vec2 p2 = uv - vec2(0.76 + 0.07 * sin(t * 0.38), 0.60 + 0.05 * cos(t * 0.28));
    float plume = exp(-dot(p2, p2) * 5.6);

    vec3 mFire = mix(vec3(1.00, 0.40, 0.12), tMain, ts);
    vec3 mCore = mix(vec3(1.00, 0.93, 0.82), tCore, ts);
    vec3 mTeal = mix(vec3(0.38, 0.78, 0.94), tCool, ts);
    vec3 mDeep = mix(vec3(0.08, 0.22, 0.46), tAbyss, ts);

    vec3 waveCol = vec3(0.0);
    waveCol += mFire * (fire * 1.02 + plume * 0.50);
    waveCol += mCore * core * 0.90;
    waveCol += mTeal * teal * 0.84;
    waveCol += mDeep * deep * 0.76;

    // Silky C2-squared top & bottom dissolve — hits exact #020304 before widget edges.
    float topFade = smoothstep(0.0, 0.15, uv.y);
    float bRaw = 1.0 - smoothstep(0.42, 0.93, uv.y);
    float bottomFade = bRaw * bRaw;
    col += waveCol * topFade * bottomFade * (0.88 + 0.20 * uEnergy);
    grainEdgeMask = smoothstep(0.0, 0.12, uv.y) * (1.0 - smoothstep(0.62, 0.92, uv.y));
  } else {
    // MODE 2: Mobile Player atmospheric thermal halo behind top album artwork.
    vec2 cWarm = vec2(0.42 + 0.08 * sin(t * 0.45), 0.24 + 0.04 * cos(t * 0.38));
    vec2 cCool = vec2(0.76 - 0.07 * cos(t * 0.40), 0.32 + 0.05 * sin(t * 0.35));
    float wDist = length((uv - cWarm) * vec2(1.0, 1.35)) + ridgeOrganic * 0.28;
    float cDist = length((uv - cCool) * vec2(1.1, 1.40)) - ridgeOrganic * 0.24;

    float warmHalo = exp(-wDist * wDist * 5.2);
    float coolHalo = exp(-cDist * cDist * 6.0);
    float bRaw = 1.0 - smoothstep(0.32, 0.70, uv.y);
    float bottomCut = bRaw * bRaw;

    vec3 hWarm = mix(vec3(0.84, 0.34, 0.14), tMain * 0.90, ts);
    vec3 hCool = mix(vec3(0.28, 0.52, 0.72), tCool * 0.85, ts);

    col += hWarm * warmHalo * 0.56 * bottomCut;
    col += hCool * coolHalo * 0.46 * bottomCut;
    grainEdgeMask = 1.0 - smoothstep(0.44, 0.70, uv.y);
  }

  // Soft filmic tone compression so highlights stay creamy & never clip harshly.
  col = col / (1.0 + col * 0.32);

  // Tactile fine analog film grain — lives ONLY on illuminated plasma and fades
  // to exact 0.000 on obsidian borders so zero seam line can appear at edges.
  float lum = dot(max(col - obsidian, vec3(0.0)), vec3(0.299, 0.587, 0.114));
  float g1 = hash12(frag + floor(uTime * 8.0) * 1.7) - 0.5;
  float g2 = hash12(floor(frag * 0.5) + 41.0) - 0.5;
  float grainLumMask = smoothstep(0.006, 0.16, lum);
  float grain = (g1 * 0.72 + g2 * 0.28) * uGrain * grainEdgeMask * grainLumMask * (0.65 + 1.45 * smoothstep(0.04, 0.42, lum));
  col = clamp(col + vec3(grain), 0.0, 1.0);

  fragColor = vec4(col, 1.0);
}
