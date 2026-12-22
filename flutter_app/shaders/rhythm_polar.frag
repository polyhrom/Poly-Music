#include <flutter/runtime_effect.glsl>

// Poly Music — Liquid Thermal Polar Heatmap («Ритм недели»)
// 7-sector organic liquid polar field with continuous multi-harmonic surface waves,
// drifting internal thermal shimmer, and vivid violet -> cobalt -> aqua -> lime -> yellow contour.

uniform vec2 uSize;       // 0, 1: logical widget size
uniform float uTime;      // 2: continuous fluid time (seconds)
uniform float uLight;     // 3: 0.0 dark #000000, 1.0 light #F4F3EE
uniform float uSweep;     // 4: intro sweep angle (0..2pi)
uniform float uHover;     // 5: -1.0 none, 0..6 hovered sector
uniform float uR0;        // 6: inner radius (px)
uniform float uRMax;      // 7: outer grid radius (px)
uniform vec4 uRad03;      // 8..11: outer radii (px) for Mon..Thu (0..3)
uniform vec4 uRad46;      // 12..15: outer radii (px) for Fri..Sun (4..6) + unused w

out vec4 fragColor;

float getSectorR(int idx) {
  if (idx == 0) return uRad03.x;
  if (idx == 1) return uRad03.y;
  if (idx == 2) return uRad03.z;
  if (idx == 3) return uRad03.w;
  if (idx == 4) return uRad46.x;
  if (idx == 5) return uRad46.y;
  return uRad46.z;
}

float sampleLiquidRadius(float relAngle) {
  const float TWO_PI = 6.283185307;
  const float SECTOR = TWO_PI / 7.0;
  float f = relAngle / SECTOR;
  int idx = int(floor(f));
  if (idx < 0) idx = 0;
  if (idx > 6) idx = 6;
  float frac = fract(f);

  int prevIdx = idx == 0 ? 6 : idx - 1;
  int nextIdx = idx == 6 ? 0 : idx + 1;

  float rCurr = getSectorR(idx);
  float rPrev = getSectorR(prevIdx);
  float rNext = getSectorR(nextIdx);

  // Soft liquid corner fillet between adjacent sectors
  const float blend = 0.22;
  float r = rCurr;
  if (frac < blend) {
    float t = smoothstep(0.0, 1.0, 0.5 + (frac / blend) * 0.5);
    r = mix(rPrev, rCurr, t);
  } else if (frac > 1.0 - blend) {
    float t = smoothstep(0.0, 1.0, ((frac - (1.0 - blend)) / blend) * 0.5);
    r = mix(rCurr, rNext, t);
  }

  // Gentle organic lobe belly + continuous living liquid wave motion
  float belly = sin(frac * 3.14159265) * uRMax * 0.022;
  float fluidWave =
      sin(relAngle * 3.0 - uTime * 1.55) * uRMax * 0.022 +
      sin(relAngle * 5.0 + uTime * 1.15) * uRMax * 0.013 +
      cos(relAngle * 2.0 - uTime * 0.85) * uRMax * 0.016;

  return r + belly + fluidWave;
}

vec4 thermalColor(float sdfPx, float rimW, float glowW, float intensity, float shimmer) {
  if (sdfPx > glowW) return vec4(0.0);

  if (sdfPx > 0.0) {
    float t = 1.0 - sdfPx / glowW;
    float falloff = t * t * mix(0.72, 0.62, uLight);
    vec3 glowCol = mix(vec3(0.66, 0.376, 1.0), vec3(0.714, 0.384, 1.0), uLight);
    float a = falloff * intensity;
    return vec4(glowCol * a, a);
  }

  float u = clamp((-sdfPx / rimW) * (1.0 + shimmer * 0.14), 0.0, 1.0);

  // Vivid violet lip -> electric blue -> bright aqua-cyan -> fresh mint-lime -> pale yellow core
  vec4 s0 = uLight > 0.5 ? vec4(0.722, 0.361, 1.000, 0.84) : vec4(0.706, 0.369, 1.000, 0.86);
  vec4 s1 = uLight > 0.5 ? vec4(0.227, 0.525, 1.000, 0.94) : vec4(0.204, 0.525, 1.000, 0.95);
  vec4 s2 = uLight > 0.5 ? vec4(0.165, 0.878, 0.933, 0.94) : vec4(0.149, 0.886, 0.957, 0.96);
  vec4 s3 = uLight > 0.5 ? vec4(0.596, 0.941, 0.620, 0.90) : vec4(0.565, 0.949, 0.635, 0.92);
  vec4 s4 = uLight > 0.5 ? vec4(0.871, 0.957, 0.588, 0.90) : vec4(0.863, 0.965, 0.557, 0.92);
  vec4 s5 = uLight > 0.5 ? vec4(0.941, 0.965, 0.651, 0.92) : vec4(0.957, 0.980, 0.612, 0.95);

  vec4 c;
  if (u < 0.14) c = mix(s0, s1, u / 0.14);
  else if (u < 0.28) c = mix(s1, s2, (u - 0.14) / 0.14);
  else if (u < 0.48) c = mix(s2, s3, (u - 0.28) / 0.20);
  else if (u < 0.73) c = mix(s3, s4, (u - 0.48) / 0.25);
  else c = mix(s4, s5, (u - 0.73) / 0.27);

  float a = c.a * intensity;
  return vec4(c.rgb * a, a);
}

void main() {
  vec2 pos = FlutterFragCoord().xy;
  vec2 center = uSize * 0.5;
  vec2 d = pos - center;
  float dist = length(d);

  float rimW = uRMax * 0.165;
  float glowW = uRMax * 0.105;

  if (dist > uRMax + glowW + 12.0 || dist < uR0 - glowW - 2.0) {
    fragColor = vec4(0.0);
    return;
  }

  const float TWO_PI = 6.283185307;
  const float HALF_PI = 1.570796327;
  float ang = atan(d.y, d.x) + HALF_PI; // 0 at 12 o'clock clockwise
  if (ang < 0.0) ang += TWO_PI;
  if (ang >= TWO_PI) ang -= TWO_PI;

  float sweepFade = 1.0;
  if (uSweep < TWO_PI - 0.005) {
    const float edge = 0.28;
    if (ang > uSweep + edge) {
      fragColor = vec4(0.0);
      return;
    }
    if (ang > uSweep - edge) {
      sweepFade = smoothstep(uSweep + edge, uSweep - edge, ang);
    }
  }

  float rOut = sampleLiquidRadius(ang);
  float rIn = uR0 + sin(ang * 3.0 + uTime * 1.1) * uRMax * 0.006;
  float sdf = max(dist - rOut, rIn - dist);

  float shimmer =
      sin(ang * 2.0 - uTime * 1.3 + dist * 0.055) * 0.55 +
      cos(ang * 4.0 + uTime * 0.9 - dist * 0.038) * 0.45;

  float secIdx = floor(ang / (TWO_PI / 7.0));
  float inten = sweepFade;
  if (uHover >= 0.0) {
    inten *= abs(secIdx - uHover) < 0.5 ? 1.0 : 0.52;
  }

  fragColor = thermalColor(sdf, rimW, glowW, inten, shimmer);
}
