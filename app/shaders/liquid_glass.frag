#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 u_size;
uniform float u_radius_norm;
uniform float u_refract;
uniform float u_aberration;
uniform float u_is_dark;
uniform float u_tint_alpha;

uniform sampler2D u_texture;

out vec4 frag_color;

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec2 toTexUv(vec2 p) {
  vec2 c = clamp(p, vec2(0.0015), vec2(0.9985));
#ifdef IMPELLER_TARGET_OPENGLES
  c.y = 1.0 - c.y;
#endif
  return c;
}

void main() {
  vec2 size = max(u_size, vec2(1.0));
  vec2 frag = FlutterFragCoord().xy;
  vec2 uv = frag / size;

  float minSide = min(size.x, size.y);
  float radiusPx = clamp(u_radius_norm * minSide, 2.0, minSide * 0.5);
  vec2 halfSize = size * 0.5;
  vec2 p = frag - halfSize;

  float d = sdRoundedBox(p, halfSize, radiusPx);
  float distFromEdge = max(-d, 0.0);

  // Optical bezel thickness: crisp glass rim refraction zone without frosted fog.
  float bezelWidth = clamp(minSide * 0.18, 12.0, 52.0);
  float rimT = 1.0 - clamp(distFromEdge / bezelWidth, 0.0, 1.0);
  float lensProfile = rimT * rimT * (3.0 - 2.0 * rimT);

  // Analytical-style SDF gradient normal pointing outward from glass interior.
  float eps = 1.5;
  float dx = sdRoundedBox(p + vec2(eps, 0.0), halfSize, radiusPx) -
             sdRoundedBox(p - vec2(eps, 0.0), halfSize, radiusPx);
  float dy = sdRoundedBox(p + vec2(0.0, eps), halfSize, radiusPx) -
             sdRoundedBox(p - vec2(0.0, eps), halfSize, radiusPx);
  vec2 normal = normalize(vec2(dx, dy) + vec2(0.0001));

  // Paraxial optical bend near the curved glass bevel; crystal-clear center.
  vec2 refractShift = -normal * lensProfile * u_refract * (minSide / size);
  vec2 dispShift = normal * lensProfile * u_aberration * (minSide / size);

  vec2 uvR = uv + refractShift + dispShift;
  vec2 uvG = uv + refractShift;
  vec2 uvB = uv + refractShift - dispShift;

  // Ultra-subtle optical clarity smoothing (NOT frosted blur) to keep text/lines silky.
  vec2 px = (1.1 + lensProfile * 1.4) / size;
  float r = (texture(u_texture, toTexUv(uvR)).r * 0.60 +
             texture(u_texture, toTexUv(uvR + vec2(px.x, 0.0))).r * 0.10 +
             texture(u_texture, toTexUv(uvR - vec2(px.x, 0.0))).r * 0.10 +
             texture(u_texture, toTexUv(uvR + vec2(0.0, px.y))).r * 0.10 +
             texture(u_texture, toTexUv(uvR - vec2(0.0, px.y))).r * 0.10);
  float g = (texture(u_texture, toTexUv(uvG)).g * 0.60 +
             texture(u_texture, toTexUv(uvG + vec2(px.x, 0.0))).g * 0.10 +
             texture(u_texture, toTexUv(uvG - vec2(px.x, 0.0))).g * 0.10 +
             texture(u_texture, toTexUv(uvG + vec2(0.0, px.y))).g * 0.10 +
             texture(u_texture, toTexUv(uvG - vec2(0.0, px.y))).g * 0.10);
  float b = (texture(u_texture, toTexUv(uvB)).b * 0.60 +
             texture(u_texture, toTexUv(uvB + vec2(px.x, 0.0))).b * 0.10 +
             texture(u_texture, toTexUv(uvB - vec2(px.x, 0.0))).b * 0.10 +
             texture(u_texture, toTexUv(uvB + vec2(0.0, px.y))).b * 0.10 +
             texture(u_texture, toTexUv(uvB - vec2(0.0, px.y))).b * 0.10);

  vec3 refracted = vec3(r, g, b);

  // Subtle luminance boost for clean optical glass brilliance.
  vec3 lightTint = vec3(0.985, 0.992, 1.0);
  vec3 darkTint = vec3(0.095, 0.120, 0.175);
  vec3 tintColor = mix(lightTint, darkTint, u_is_dark);

  // Keep center slightly calmer and edges more crystalline.
  float effectiveTint = clamp(u_tint_alpha * (1.0 - lensProfile * 0.22), 0.0, 0.85);
  vec3 glassColor = mix(refracted, tintColor, effectiveTint);

  // Directional Fresnel specular rim (top-left bright skylight + bottom-right cool bounce).
  vec2 lightDir = normalize(vec2(-0.72, -0.69));
  float specTop = pow(max(dot(-normal, lightDir), 0.0), 2.4) * pow(rimT, 3.2);
  float specBot = pow(max(dot(normal, lightDir), 0.0), 2.8) * pow(rimT, 3.6);

  vec3 topGlintColor = mix(vec3(1.0, 1.0, 1.0), vec3(0.84, 0.93, 1.0), u_is_dark);
  vec3 botGlintColor = mix(vec3(0.66, 0.84, 1.0), vec3(0.36, 0.72, 0.96), u_is_dark);

  glassColor += topGlintColor * specTop * mix(0.55, 0.34, u_is_dark);
  glassColor += botGlintColor * specBot * mix(0.24, 0.22, u_is_dark);

  // Subtle top curved liquid caustic reflection.
  float topArc = smoothstep(0.42, 0.0, uv.y) * (1.0 - abs(uv.x - 0.5) * 0.65);
  glassColor += topGlintColor * topArc * mix(0.11, 0.055, u_is_dark);

  frag_color = vec4(clamp(glassColor, 0.0, 1.0), 1.0);
}
