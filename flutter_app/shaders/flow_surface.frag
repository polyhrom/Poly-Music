#include <flutter/runtime_effect.glsl>

// Poly Music — V3 Variable-Radius Dot -> Squircle -> Optical Bloom Halftone Plasma
// Mode 0: Organic domain-warped fluid field rendered through a true variable-radius
//         halftone dot/squircle matrix with focused incandescent optical bloom.
//         - Outer fringe (0.04..0.34): crisp tiny circles shrinking seamlessly into #000000.
//         - Mid halo (0.34..0.72): circles morph into rounded squircles (with delicate hollow
//           micro-apertures in cool thermal fringe).
//         - Focused core (>0.74): tight incandescent heart with additive optical halation bloom.
//         - Continuously morphs position, spread, intensity, AND Thermal <-> Cryo palette
//           across tabs via uCenterX, uCenterY, uSpread, uIntensity, uPaletteMix.
// Mode 1: Animated circular LED dot-matrix fluid sphere.

uniform vec2 uSize;        // 0, 1: logical pixel dimensions
uniform float uTime;       // 2: animation phase (seconds)
uniform float uEnergy;     // 3: 0.0 idle .. 1.0 playing
uniform float uMode;       // 4: 0.0 = halftone plasma, 1.0 = LED orb
uniform float uLight;      // 5: 0.0 = dark #000000, 1.0 = light #F4F3EE
uniform float uCenterX;    // 6: morphable horizontal focal center (0..1)
uniform float uCenterY;    // 7: morphable vertical focal center (0..1)
uniform float uSpread;     // 8: morphable plume scale
uniform float uIntensity;  // 9: morphable global opacity/intensity (0..1)
uniform float uPaletteMix; // 10: 0.0 = Thermal (Home/Week), 1.0 = Cryo Ice-Blue (Profile/Library)
uniform float uSafeLeft;   // 11: normalized left text-clearance boundary (0..0.85)

out vec4 fragColor;

float hash12(vec2 p) {
  vec3 p3 = fract(vec3(p.xyx) * 0.1031);
  p3 += dot(p3, p3.yzx + 33.33);
  return fract((p3.x + p3.y) * p3.z);
}

float vnoise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  return mix(
    mix(hash12(i), hash12(i + vec2(1.0, 0.0)), u.x),
    mix(hash12(i + vec2(0.0, 1.0)), hash12(i + vec2(1.0, 1.0)), u.x),
    u.y
  );
}

float fbm(vec2 p) {
  float v = 0.0;
  float a = 0.54;
  mat2 rot = mat2(0.80, 0.60, -0.60, 0.80);
  for (int i = 0; i < 4; i++) {
    v += a * vnoise(p);
    p = rot * p * 2.02 + vec2(1.7, 9.2);
    a *= 0.48;
  }
  return v;
}

// Focused vermilion core ONLY at top ~14% (>0.82); WIDE electric cyan & cobalt halo (0.05..0.55)
vec3 thermalRamp(float t) {
  vec3 c0 = vec3(0.024, 0.071, 0.337); // midnight indigo
  vec3 c1 = vec3(0.039, 0.243, 0.878); // deep royal cobalt
  vec3 c2 = vec3(0.000, 0.722, 1.000); // electric cyan
  vec3 c3 = vec3(0.463, 0.961, 0.361); // luminous aqua-lime
  vec3 c4 = vec3(1.000, 0.831, 0.039); // solar yellow
  vec3 c5 = vec3(1.000, 0.400, 0.016); // molten tangerine
  vec3 c6 = vec3(1.000, 0.110, 0.031); // focused vivid vermilion
  vec3 c7 = vec3(1.000, 0.259, 0.102); // incandescent ridge

  vec3 col = mix(c0, c1, smoothstep(0.00, 0.20, t));
  col = mix(col, c2, smoothstep(0.20, 0.44, t));
  col = mix(col, c3, smoothstep(0.44, 0.62, t));
  col = mix(col, c4, smoothstep(0.62, 0.74, t));
  col = mix(col, c5, smoothstep(0.74, 0.85, t));
  col = mix(col, c6, smoothstep(0.85, 0.95, t));
  col = mix(col, c7, smoothstep(0.95, 1.00, t));
  return col;
}

// Cryo Ice-Blue halftone fluid palette (deep sapphire -> sky blue -> incandescent ice-white)
vec3 cryoRamp(float t) {
  vec3 c0 = vec3(0.031, 0.165, 0.510);
  vec3 c1 = vec3(0.094, 0.502, 0.965);
  vec3 c2 = vec3(0.376, 0.737, 1.000);
  vec3 c3 = vec3(0.729, 0.894, 1.000);
  vec3 c4 = vec3(0.933, 0.976, 1.000);
  vec3 c5 = vec3(1.000, 1.000, 1.000);

  vec3 col = mix(c0, c1, smoothstep(0.00, 0.24, t));
  col = mix(col, c2, smoothstep(0.24, 0.52, t));
  col = mix(col, c3, smoothstep(0.52, 0.74, t));
  col = mix(col, c4, smoothstep(0.74, 0.90, t));
  col = mix(col, c5, smoothstep(0.90, 1.00, t));
  return col;
}

// Refined Swiss thermal tint for Flow Paper (#F4F3EE) light theme
vec3 paperRamp(float t) {
  vec3 c0 = vec3(0.706, 0.776, 0.910);
  vec3 c1 = vec3(0.110, 0.471, 0.922);
  vec3 c2 = vec3(0.000, 0.698, 0.855);
  vec3 c3 = vec3(0.961, 0.478, 0.094);
  vec3 c4 = vec3(0.910, 0.149, 0.071);

  vec3 col = mix(c0, c1, smoothstep(0.00, 0.35, t));
  col = mix(col, c2, smoothstep(0.35, 0.65, t));
  col = mix(col, c3, smoothstep(0.65, 0.85, t));
  col = mix(col, c4, smoothstep(0.85, 1.00, t));
  return col;
}

vec3 samplePalette(float t, float isLight, float palMix) {
  vec3 darkCol = mix(thermalRamp(t), cryoRamp(t), clamp(palMix, 0.0, 1.0));
  return mix(darkCol, paperRamp(t), clamp(isLight, 0.0, 1.0));
}

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

// Evaluates sculpted S-ribbon + metaball fluid field (0..1) with dramatic negative-space voids
// and strict 4-edge + left-text-clearance fade so dots shrink naturally to zero before text.
float evalFluid(vec2 uv, float t, float energy, float cx, float cy, float spread, float palMix, float safeLeft) {
  float sl = clamp(safeLeft, 0.02, 0.84);
  float env = smoothstep(sl, min(sl + 0.16, 0.94), uv.x)
            * (1.0 - smoothstep(0.86, 0.985, uv.x))
            * smoothstep(0.025, 0.15, uv.y)
            * (1.0 - smoothstep(0.75, 0.97, uv.y));
  if (env <= 0.001) return 0.0;

  float invS = 1.0 / max(spread, 0.42);
  // Constant phase rate in shader — playback speed is smoothly integrated into uTime
  // in Dart so Play <-> Pause NEVER causes phase-rewind jumps at large uTime!
  const float drift = 0.68;

  // Domain warp for unmistakably alive, silk-like liquid turbulence
  vec2 q = vec2(
    fbm(uv * vec2(3.1, 2.8) + vec2(1.4 - t * drift * 0.62, 0.6 + t * drift * 0.46)) - 0.5,
    fbm(uv * vec2(2.7, 3.2) + vec2(5.2 + t * drift * 0.52, -1.1 - t * drift * 0.58)) - 0.5
  );
  vec2 w = uv + q * (0.145 + 0.028 * energy);

  // Sculpted Thermal S-ribbon posture with continuous flowing wave & orbital lobes
  float spineX = cx
      + 0.075 * sin((w.y - cy) * 5.8 + t * 0.92)
      + 0.024 * cos((w.y - cy) * 9.5 - t * 0.64)
      - (w.y - cy) * 0.26;
  float distSpine = abs(w.x - spineX) * invS;
  float vBand = exp(-pow((w.y - cy) * invS / 0.31, 2.0));
  float ribbon = exp(-pow(distSpine / 0.105, 2.0)) * vBand;

  // Focused vermilion heart breathing & orbiting smoothly (compact — NEVER a static blob)
  float hx = cx + 0.036 * sin(t * 0.72) + 0.016 * cos(t * 1.18);
  float hy = cy + 0.02 + 0.036 * cos(t * 0.58);
  float hPulse = 1.0 + 0.075 * sin(t * 1.24);
  vec2 dHeart = vec2((w.x - hx) * invS / (0.10 * hPulse), (w.y - hy) * invS / (0.165 * hPulse));
  float heart = exp(-dot(dHeart, dHeart) * 1.48);

  // Secondary upper-right curving cyan/gold satellite tendril in counter-orbit
  float tx = cx + 0.10 + 0.048 * cos(t * 0.62 + 0.8);
  float ty = cy - 0.17 + 0.048 * sin(t * 0.78);
  vec2 dTop = vec2((w.x - tx) * invS / 0.11, (w.y - ty) * invS / 0.145);
  float upperTendril = exp(-dot(dTop, dTop) * 1.42) * (0.76 + 0.08 * sin(t * 0.94));

  // Compact cyan breath curving gracefully beside typography (never crossing into text)
  float lx = cx - 0.08 + 0.034 * sin(t * 0.52 + 1.6);
  float ly = cy + 0.08 + 0.042 * cos(t * 0.66 + 0.5);
  vec2 dLeft = vec2((w.x - lx) * invS / 0.11, (w.y - ly) * invS / 0.18);
  float leftBreath = exp(-dot(dLeft, dLeft) * 1.65) * 0.46;

  float thermalVal = max(max(ribbon * 0.88, heart * 1.02), max(upperTendril, leftBreath));

  // Organic Cryo metaball archipelago posture (Profile / Library / Search) — drifting & merging
  vec2 b1 = vec2((w.x - (cx - 0.02 + 0.046 * sin(t * 0.68))) * invS / 0.11,
                 (w.y - (cy - 0.06 + 0.046 * cos(t * 0.54))) * invS / 0.155);
  vec2 b2 = vec2((w.x - (cx + 0.09 + 0.044 * cos(t * 0.58 + 1.1))) * invS / 0.095,
                 (w.y - (cy - 0.14 + 0.050 * sin(t * 0.74))) * invS / 0.14);
  vec2 b3 = vec2((w.x - (cx - 0.06 + 0.036 * sin(t * 0.48 + 2.3))) * invS / 0.09,
                 (w.y - (cy + 0.10 + 0.046 * cos(t * 0.64 + 0.9))) * invS / 0.145);
  float cryoSum = exp(-dot(b1, b1) * 1.46) * 0.96
                + exp(-dot(b2, b2) * 1.46) * 0.84
                + exp(-dot(b3, b3) * 1.46) * 0.52;
  float cryoVal = smoothstep(0.16, 1.04, cryoSum);

  float field = mix(thermalVal, cryoVal, clamp(palMix, 0.0, 1.0));
  return clamp(field * env * (0.95 + 0.10 * energy), 0.0, 1.0);
}

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec2 res = max(uSize, vec2(1.0));
  vec2 uv = frag / res;
  float t = uTime;

  if (uMode < 0.5) {
    float inten = clamp(uIntensity, 0.0, 1.2);
    if (inten <= 0.004) {
      fragColor = vec4(0.0);
      return;
    }

    float smoothF = evalFluid(uv, t, uEnergy, uCenterX, uCenterY, uSpread, uPaletteMix, uSafeLeft);

    // PASS 1: Soft atmospheric phosphor under-bloom (pure black in voids!)
    vec3 outCol = vec3(0.0);
    float outAlpha = 0.0;
    if (smoothF > 0.08) {
      vec3 glowCol = samplePalette(clamp(smoothF * 1.06, 0.0, 1.0), uLight, uPaletteMix);
      float glowPow = mix(1.38, 1.55, uPaletteMix);
      float glowGain = mix(mix(0.46, 0.52, uPaletteMix), 0.22, uLight);
      float glowA = clamp(pow(smoothF, glowPow) * glowGain * inten, 0.0, 0.78);
      outCol = glowCol * glowA;
      outAlpha = glowA;
    }

    // PASS 2: Crisp variable-radius Dot -> Squircle halftone matrix
    float cellPx = mix(6.8, 8.0, uPaletteMix);
    vec2 cellId = floor(frag / cellPx);
    vec2 cellUv = (cellId + 0.5) * cellPx / res;
    vec2 local = (fract(frag / cellPx) - 0.5) * 2.0; // -1..1 inside cell
    float cellF = evalFluid(cellUv, t, uEnergy, uCenterX, uCenterY, uSpread, uPaletteMix, uSafeLeft);

    if (cellF > 0.042) {
      vec3 cellCol = samplePalette(clamp(cellF * 1.08, 0.0, 1.0), uLight, uPaletteMix);
      float n = smoothstep(0.042, 0.84, cellF);
      // Half-size grows from pinpoint dot (0.20) -> full squircle (0.93)
      float halfSide = mix(0.20, 0.93, pow(n, 0.76));
      // Corner radius morphs smoothly from pure circle (1.0*halfSide) -> tight squircle (0.40*halfSide)
      float roundR = halfSide * mix(1.0, 0.40, smoothstep(0.22, 0.68, cellF));
      float dBox = sdRoundBox(local, vec2(halfSide), roundR);
      float aa = 2.2 / cellPx;
      float shape = 1.0 - smoothstep(-aa * 0.3, aa, dBox);

      // Delicate dark inner aperture in cool-mid thermal fringe (0.16..0.44)
      float thermalFringe = (1.0 - uPaletteMix) * (1.0 - uLight);
      if (thermalFringe > 0.05 && cellF > 0.16 && cellF < 0.44) {
        float hPhase = smoothstep(0.16, 0.44, cellF);
        float holeStrength = sin(hPhase * 3.14159265) * 0.62 * thermalFringe;
        float innerHalf = halfSide * 0.44 * holeStrength;
        if (innerHalf > 0.08) {
          float dHole = sdRoundBox(local, vec2(innerHalf), innerHalf * 0.5);
          float holeMask = 1.0 - smoothstep(-aa * 0.3, aa, dHole);
          shape *= (1.0 - holeMask * holeStrength * 0.78);
        }
      }

      float cellA = smoothstep(0.04, 0.24, cellF) * mix(0.96, 0.74, uLight) * shape * inten;
      outCol = cellCol * cellA + outCol * (1.0 - cellA);
      outAlpha = cellA + outAlpha * (1.0 - cellA);
    }

    // PASS 3: Incandescent core optical halation bloom (melts ONLY hottest ridge, preserving matrix shimmer)
    float hot = smoothstep(mix(0.64, 0.58, uPaletteMix), 1.0, smoothF);
    if (hot > 0.005 && uLight < 0.5) {
      vec3 coreCol = samplePalette(clamp(0.56 + smoothF * 0.46, 0.0, 1.0), 0.0, uPaletteMix);
      float coreA = clamp(pow(hot, 1.45) * mix(0.62, 0.72, uPaletteMix) * inten, 0.0, 0.82);
      // Screen-like additive luminous lift
      outCol = clamp(outCol + coreCol * coreA * (1.0 - outCol * 0.45), 0.0, 1.0);
      outAlpha = clamp(max(outAlpha, coreA), 0.0, 1.0);
    }

    // Subtle analog phosphor grain strictly inside plasma alpha
    float g = (hash12(frag + fract(t) * 31.0) - 0.5) * mix(0.020, 0.022, uLight) * outAlpha;
    outCol = clamp(outCol + g, 0.0, 1.0);
    fragColor = vec4(outCol, clamp(outAlpha, 0.0, 1.0));
    return;
  }

  // MODE 1: Animated Circular LED Dot-Matrix Fluid Orb
  vec2 center = res * 0.5;
  float minDim = min(res.x, res.y);
  float radius = minDim * 0.43;
  float stepPx = max(4.2, minDim / 38.0);

  vec2 rel = (frag - center) / max(radius, 1.0);
  float rCont = length(rel);

  float halo = exp(-rCont * rCont * 1.05) * 0.48;
  vec3 haloCol = mix(vec3(0.08, 0.24, 0.95), vec3(0.0, 0.90, 0.98), clamp((rel.x + 0.65) * 0.7, 0.0, 1.0));
  vec3 outCol = haloCol * halo;
  float outAlpha = clamp(halo * 0.95, 0.0, 1.0);

  vec2 cellIdx = floor(frag / stepPx);
  vec2 cellCenter = (cellIdx + 0.5) * stepPx;
  vec2 d = (cellCenter - center) / max(radius, 1.0);
  float r = length(d);

  if (r <= 1.04) {
    float wave = sin(d.x * 2.8 - d.y * 1.9 + t * 1.15) * 0.38
               + cos(d.y * 2.6 + d.x * 1.4 - t * 0.82) * 0.28;
    float light = clamp(0.52 + d.x * 0.48 - d.y * 0.34 + wave * 0.44, 0.0, 1.0);
    float edgeMask = smoothstep(1.04, 0.88, r);
    float dotNorm = length(frag - cellCenter) / (stepPx * 0.44);
    float dotRadius = mix(0.32, 0.92, pow(light, 0.85)) * edgeMask;
    float dotAlpha = (1.0 - smoothstep(dotRadius - 0.14, dotRadius + 0.10, dotNorm)) * edgeMask;

    vec3 deepBlue = vec3(0.06, 0.16, 0.86);
    vec3 elecCyan = vec3(0.02, 0.86, 0.96);
    vec3 iceWhite = vec3(0.95, 0.99, 1.00);
    vec3 dotCol = mix(deepBlue, elecCyan, smoothstep(0.18, 0.62, light));
    dotCol = mix(dotCol, iceWhite, smoothstep(0.62, 0.95, light));

    float a = dotAlpha * (0.35 + 0.65 * light);
    outCol = dotCol * a + outCol * (1.0 - a);
    outAlpha = clamp(a + outAlpha * (1.0 - a), 0.0, 1.0);
  }

  fragColor = vec4(outCol, outAlpha);
}
