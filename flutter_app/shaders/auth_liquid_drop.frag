#include <flutter/runtime_effect.glsl>

// Poly Music — Flow Matrix / Flow Paper Halftone Plasma + 3D Raymarched Transparent Liquid Bubble
// - Background: genuine Flow Surface variable-radius Dot -> Squircle halftone plasma
//   positioned cleanly in the mid/lower band so the top header stays 100% readable.
// - Curtain (uProgress = 0.0): frosted Flow Matrix / Paper membrane with bottom cyan-cobalt beacon.
// - Bubble (uProgress -> 1.0): genuine 3D raymarched, organically wobbling TRANSPARENT
//   water/glass bubble whose 3D surface waves physically Snell-refract (with RGB dispersion)
//   the live Flow Matrix halftone plasma behind it, topped with bent liquid specular glints
//   and a delicate iridescent Fresnel contour.

uniform vec2 uSize;        // 0, 1: logical viewport size (px)
uniform float uTime;       // 2: continuous time (seconds)
uniform float uProgress;   // 3: 0.0 = full curtain, 1.0 = settled 3D transparent bubble
uniform float uDrag;       // 4: live pre-release swipe drag fraction (0..1)
uniform vec2 uCenter;      // 5, 6: bubble center in px
uniform float uRadius;     // 7: current bubble radius in px
uniform float uBlueGlow;   // 8: bottom swipe beacon strength (0..1)
uniform float uLight;      // 9: 0.0 = Flow Matrix (#000000), 1.0 = Flow Paper (#F4F3EE)
uniform float uImpulse;    // 10: damped capillary ripple excitement (from implosion / tap)

out vec4 fragColor;

float hash12(vec2 p) {
  vec3 p3 = fract(vec3(p.xyx) * 0.1031);
  p3 += dot(p3, p3.yzx + 33.33);
  return fract((p3.x + p3.y) * p3.z);
}

float hash13(vec3 p3) {
  p3 = fract(p3 * 0.1031);
  p3 += dot(p3, p3.zyx + 31.32);
  return fract((p3.x + p3.y) * p3.z);
}

float vnoise2(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  return mix(
    mix(hash12(i), hash12(i + vec2(1.0, 0.0)), u.x),
    mix(hash12(i + vec2(0.0, 1.0)), hash12(i + vec2(1.0, 1.0)), u.x),
    u.y
  );
}

float fbm2(vec2 p) {
  float v = 0.0;
  float a = 0.54;
  mat2 rot = mat2(0.80, 0.60, -0.60, 0.80);
  for (int i = 0; i < 4; i++) {
    v += a * vnoise2(p);
    p = rot * p * 2.02 + vec2(1.7, 9.2);
    a *= 0.48;
  }
  return v;
}

float noise3(vec3 p) {
  vec3 i = floor(p);
  vec3 f = fract(p);
  f = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(
      mix(hash13(i + vec3(0,0,0)), hash13(i + vec3(1,0,0)), f.x),
      mix(hash13(i + vec3(0,1,0)), hash13(i + vec3(1,1,0)), f.x),
      f.y
    ),
    mix(
      mix(hash13(i + vec3(0,0,1)), hash13(i + vec3(1,0,1)), f.x),
      mix(hash13(i + vec3(0,1,1)), hash13(i + vec3(1,1,1)), f.x),
      f.y
    ),
    f.z
  );
}

vec3 thermalRamp(float t) {
  vec3 c0 = vec3(0.024, 0.071, 0.337);
  vec3 c1 = vec3(0.039, 0.243, 0.878);
  vec3 c2 = vec3(0.000, 0.722, 1.000);
  vec3 c3 = vec3(0.463, 0.961, 0.361);
  vec3 c4 = vec3(1.000, 0.831, 0.039);
  vec3 c5 = vec3(1.000, 0.400, 0.016);
  vec3 c6 = vec3(1.000, 0.110, 0.031);
  vec3 c7 = vec3(1.000, 0.259, 0.102);
  vec3 col = mix(c0, c1, smoothstep(0.00, 0.20, t));
  col = mix(col, c2, smoothstep(0.20, 0.44, t));
  col = mix(col, c3, smoothstep(0.44, 0.62, t));
  col = mix(col, c4, smoothstep(0.62, 0.74, t));
  col = mix(col, c5, smoothstep(0.74, 0.85, t));
  col = mix(col, c6, smoothstep(0.85, 0.95, t));
  col = mix(col, c7, smoothstep(0.95, 1.00, t));
  return col;
}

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

vec3 samplePalette(float t, float isLight) {
  return mix(thermalRamp(t), paperRamp(t), isLight);
}

vec3 thinFilm(float phase) {
  return 0.52 + 0.48 * cos(6.2831853 * (phase + vec3(0.00, 0.31, 0.65)));
}

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

// Flow Matrix / Paper fluid field — sculpted cleanly behind the center bubble & clear of top header!
float evalFluid(vec2 uv, float t) {
  float cx = 0.52;
  float cy = 0.54;
  float invS = 1.0 / 0.96;
  float env = smoothstep(0.03, 0.16, uv.x)
            * (1.0 - smoothstep(0.84, 0.97, uv.x))
            * smoothstep(0.28, 0.42, uv.y)
            * (1.0 - smoothstep(0.74, 0.90, uv.y));
  if (env <= 0.001) return 0.0;

  const float drift = 0.68;
  vec2 q = vec2(
    fbm2(uv * vec2(3.1, 2.8) + vec2(1.4 - t * drift * 0.62, 0.6 + t * drift * 0.46)) - 0.5,
    fbm2(uv * vec2(2.7, 3.2) + vec2(5.2 + t * drift * 0.52, -1.1 - t * drift * 0.58)) - 0.5
  );
  vec2 w = uv + q * 0.16;

  float spineX = cx + 0.085 * sin((w.y - cy) * 6.0 + t * 0.92)
               + 0.025 * cos((w.y - cy) * 9.5 - t * 0.64)
               - (w.y - cy) * 0.22;
  float ribbon = exp(-pow(abs(w.x - spineX) * invS / 0.13, 2.0))
               * exp(-pow((w.y - cy) * invS / 0.26, 2.0));

  float hx = cx + 0.055 * sin(t * 0.72) + 0.020 * cos(t * 1.18);
  float hy = cy + 0.01 + 0.040 * cos(t * 0.58);
  float hPulse = 1.0 + 0.075 * sin(t * 1.24);
  vec2 dHeart = vec2((w.x - hx) * invS / (0.13 * hPulse), (w.y - hy) * invS / (0.15 * hPulse));
  float heart = exp(-dot(dHeart, dHeart) * 1.42);

  float lx = cx - 0.15 + 0.044 * sin(t * 0.52 + 1.6);
  float ly = cy + 0.04 + 0.042 * cos(t * 0.66 + 0.5);
  vec2 dLeft = vec2((w.x - lx) * invS / 0.14, (w.y - ly) * invS / 0.16);
  float leftBreath = exp(-dot(dLeft, dLeft) * 1.50) * 0.68;

  float field = max(max(ribbon * 0.92, heart * 1.02), leftBreath);
  return clamp(field * env * 1.05, 0.0, 1.0);
}

// Evaluates the full crisp Flow Matrix / Flow Paper halftone dot-matrix stage at any UV
vec3 evalFlowHalftone(vec2 uvSample, vec2 safeSize, float t, float isLight) {
  vec2 fragS = uvSample * safeSize;
  vec3 bgBase = mix(vec3(0.0), vec3(0.957, 0.953, 0.933), isLight);
  float smoothF = evalFluid(uvSample, t);

  vec3 outCol = bgBase;
  if (smoothF > 0.08) {
    vec3 glowCol = samplePalette(clamp(smoothF * 1.06, 0.0, 1.0), isLight);
    float glowA = clamp(pow(smoothF, 1.38) * mix(0.46, 0.22, isLight), 0.0, 0.78);
    outCol = mix(outCol, glowCol, glowA);
  }

  float cellPx = max(5.6, safeSize.x / 54.0);
  vec2 cellId = floor(fragS / cellPx);
  vec2 cellUv = (cellId + 0.5) * cellPx / safeSize;
  vec2 local = (fract(fragS / cellPx) - 0.5) * 2.0;
  float cellF = evalFluid(cellUv, t);

  if (cellF > 0.042) {
    vec3 cellCol = samplePalette(clamp(cellF * 1.08, 0.0, 1.0), isLight);
    float n = smoothstep(0.042, 0.84, cellF);
    float halfSide = mix(0.20, 0.93, pow(n, 0.76));
    float roundR = halfSide * mix(1.0, 0.40, smoothstep(0.22, 0.68, cellF));
    float dBox = sdRoundBox(local, vec2(halfSide), roundR);
    float aa = 2.2 / cellPx;
    float shape = 1.0 - smoothstep(-aa * 0.3, aa, dBox);

    if (isLight < 0.5 && cellF > 0.16 && cellF < 0.44) {
      float hPhase = smoothstep(0.16, 0.44, cellF);
      float holeStrength = sin(hPhase * 3.14159265) * 0.62;
      float innerHalf = halfSide * 0.44 * holeStrength;
      if (innerHalf > 0.08) {
        float dHole = sdRoundBox(local, vec2(innerHalf), innerHalf * 0.5);
        float holeMask = 1.0 - smoothstep(-aa * 0.3, aa, dHole);
        shape *= (1.0 - holeMask * holeStrength * 0.78);
      }
    }
    float cellA = smoothstep(0.04, 0.24, cellF) * mix(0.96, 0.74, isLight) * shape;
    outCol = mix(outCol, cellCol, cellA);
  }

  float hot = smoothstep(0.64, 1.0, smoothF);
  if (hot > 0.005 && isLight < 0.5) {
    vec3 coreCol = samplePalette(clamp(0.56 + smoothF * 0.46, 0.0, 1.0), 0.0);
    float coreA = clamp(pow(hot, 1.45) * 0.62, 0.0, 0.82);
    outCol = clamp(outCol + coreCol * coreA * (1.0 - outCol * 0.45), 0.0, 1.0);
  }
  return outCol;
}

// Organic 3D liquid bubble SDF: breathing transparent sphere with living capillary waves
float mapBubble(vec3 p, float t, float wobbleAmp) {
  float r = length(p);
  vec3 dir = p / max(r, 0.0001);

  float h1 = sin(dir.x * 3.1 + t * 1.45) * cos(dir.y * 2.9 - t * 1.15) * sin(dir.z * 2.7 + t * 0.90);
  float h2 = cos(dir.x * 4.7 - dir.y * 3.8 + t * 1.90) * 0.52;
  float ripple = sin(dir.y * 7.5 - t * 5.2) * uImpulse * 0.060;
  float turb = (noise3(dir * 2.4 + vec3(t * 0.55, -t * 0.42, t * 0.35)) - 0.5) * 0.11;

  float disp = (h1 * 0.068 + h2 * 0.036 + turb + ripple) * wobbleAmp;
  return r - (1.0 + disp);
}

vec3 calcNormal(vec3 p, float t, float wobbleAmp) {
  const float e = 0.0035;
  vec2 k = vec2(1.0, -1.0);
  return normalize(
    k.xyy * mapBubble(p + k.xyy * e, t, wobbleAmp) +
    k.yyx * mapBubble(p + k.yyx * e, t, wobbleAmp) +
    k.yxy * mapBubble(p + k.yxy * e, t, wobbleAmp) +
    k.xxx * mapBubble(p + k.xxx * e, t, wobbleAmp)
  );
}

void main() {
  vec2 safeSize = max(uSize, vec2(1.0));
  vec2 frag = FlutterFragCoord().xy;
  vec2 uv = frag / safeSize;

  vec2 p2 = (frag - uCenter) / max(uRadius, 1.0);
  float r2 = length(p2);

  // Evaluate the live Flow Matrix / Paper halftone plasma background
  vec3 bg = evalFlowHalftone(uv, safeSize, uTime, uLight);

  // Fast reject outside the 3D wobbling sphere bounding box
  if (r2 > 1.24) {
    float g = (hash12(frag + fract(uTime) * 19.0) - 0.5) * 0.012;
    fragColor = vec4(clamp(bg + g, 0.0, 1.0), 1.0);
    return;
  }

  float wobbleAmp = smoothstep(0.18, 0.85, uProgress) * (0.90 + uImpulse * 0.90);
  vec3 ro = vec3(p2 * 1.06, 3.1);
  vec3 rd = normalize(vec3(p2 * 0.18, -1.0));

  float tHit = 0.0;
  float minD = 99.0;
  bool hit = false;
  for (int i = 0; i < 26; i++) {
    vec3 pos = ro + rd * tHit;
    float d = mapBubble(pos, uTime, wobbleAmp);
    minD = min(minD, d);
    if (d < 0.0022) {
      hit = true;
      break;
    }
    tHit += d * 0.82;
    if (tHit > 5.2) break;
  }

  float edgeMask = hit ? 1.0 : (1.0 - smoothstep(0.0, 0.022, minD));
  if (edgeMask <= 0.001) {
    float g = (hash12(frag + fract(uTime) * 19.0) - 0.5) * 0.012;
    fragColor = vec4(clamp(bg + g, 0.0, 1.0), 1.0);
    return;
  }

  vec3 hitPos = ro + rd * tHit;
  vec3 N = calcNormal(hitPos, uTime, wobbleAmp);
  vec3 V = -rd;
  float ndotv = clamp(dot(N, V), 0.0, 1.0);
  float fresnel = pow(1.0 - ndotv, 3.0);
  float sharpFresnel = pow(1.0 - ndotv, 5.5);

  // TRUE 3D SNELL REFRACTION WITH CAUCHY RGB DISPERSION INTO THE LIVE HALFTONE PLASMA
  float orbLit = smoothstep(0.06, 0.45, uProgress);
  vec2 radScale = vec2(uRadius) / safeSize;

  vec3 refR = refract(rd, N, 1.0 / 1.31);
  vec3 refG = refract(rd, N, 1.0 / 1.36);
  vec3 refB = refract(rd, N, 1.0 / 1.41);

  float bendGain = mix(0.12, 0.92, orbLit);
  vec2 uvR = clamp(uv + refR.xy * radScale * bendGain, 0.001, 0.999);
  vec2 uvG = clamp(uv + refG.xy * radScale * bendGain, 0.001, 0.999);
  vec2 uvB = clamp(uv + refB.xy * radScale * bendGain, 0.001, 0.999);

  vec3 refracted = vec3(
    evalFlowHalftone(uvR, safeSize, uTime, uLight).r,
    evalFlowHalftone(uvG, safeSize, uTime, uLight).g,
    evalFlowHalftone(uvB, safeSize, uTime, uLight).b
  );

  vec3 bubbleCol = refracted * mix(1.0, 1.12 - fresnel * 0.28, orbLit);

  // Resting frosted curtain veil before swipe
  float curtainMix = 1.0 - smoothstep(0.04, 0.48, uProgress);
  if (curtainMix > 0.001) {
    vec3 veilBase = mix(vec3(0.012, 0.014, 0.022), vec3(0.955, 0.951, 0.933), uLight);
    float topGlow = exp(-pow((uv.x - 0.5) * 1.9, 2.0) - pow((uv.y - 0.16) * 2.5, 2.0));
    vec3 curtainCol = veilBase + mix(vec3(0.03, 0.22, 0.48) * 0.34, vec3(-0.04, -0.02, 0.02) * 0.4, uLight) * topGlow;

    float pulseBeat = 0.93 + 0.07 * sin(uTime * 2.4);
    vec2 beaconUv = vec2((uv.x - 0.5) * 2.25, (uv.y - (0.93 - uDrag * 0.12)) * 4.8);
    float beacon = exp(-dot(beaconUv, beaconUv));
    float beaconCore = exp(-dot(beaconUv * 2.0, beaconUv * 2.0));
    vec3 beaconCol = vec3(0.04, 0.26, 0.92) * beacon * 0.95 + vec3(0.05, 0.82, 1.00) * beaconCore * 0.72;
    curtainCol += beaconCol * pulseBeat * uBlueGlow * (1.0 - uLight * 0.55);

    bubbleCol = mix(bubbleCol, curtainCol, curtainMix * 0.96);
  }

  vec3 L1 = normalize(vec3(-0.58, -0.72, 0.85));
  vec3 L2 = normalize(vec3( 0.65,  0.58, 0.48));
  vec3 H1 = normalize(L1 + V);
  vec3 H2 = normalize(L2 + V);

  float specBroad = pow(max(dot(N, H1), 0.0), 32.0);
  float specCrisp = pow(max(dot(N, H1), 0.0), 210.0);
  float specBounce = pow(max(dot(N, H2), 0.0), 22.0);

  vec3 irid = thinFilm((1.0 - ndotv) * 1.55 + noise3(hitPos * 2.2 + vec3(uTime * 0.35, -uTime * 0.25, 0.0)) * 0.85);

  bubbleCol += mix(vec3(0.85, 0.94, 1.00), irid, 0.62) * fresnel * mix(0.74, 0.42, uLight) * orbLit;
  bubbleCol += vec3(0.96, 0.98, 1.00) * sharpFresnel * mix(0.72, 0.45, uLight) * orbLit;
  bubbleCol += vec3(0.95, 0.98, 1.00) * specBroad * mix(0.36, 0.55, uLight) * orbLit;
  bubbleCol += vec3(1.00, 1.00, 1.00) * specCrisp * 0.96 * orbLit;
  bubbleCol += mix(vec3(0.45, 0.88, 1.00), irid, 0.55) * specBounce * mix(0.38, 0.25, uLight) * orbLit;

  vec3 finalCol = mix(bg, clamp(bubbleCol, 0.0, 1.0), edgeMask);
  float g = (hash12(frag + fract(uTime) * 19.0) - 0.5) * 0.012;
  fragColor = vec4(clamp(finalCol + g, 0.0, 1.0), 1.0);
}
