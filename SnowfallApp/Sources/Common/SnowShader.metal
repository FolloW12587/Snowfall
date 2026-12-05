#include <metal_stdlib>
using namespace metal;

struct Snowflake {
    float2 position;
    float2 velocity;
    float4 color;
    float size;
    bool hasLanded;
};

struct VertexOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float4 color;
    float haze;
};

struct Uniforms {
    float2 screenSize;
    float2 mousePosition;
    float4 windowRect;
    float time;
    float deltaTime;
    float windStrength;
    float minSize;
    float maxSize;
    float minSpeed;
    float maxSpeed;
    bool isWindowInteractionEnabled;
    float particleCount;
    float renderScale;
    float fogDensity;
    float fogTime;
};

float2 convert_to_metal_coordinates(float2 point, float2 viewSize) {
    float2 inverseViewSize = 1.0 / viewSize;
    return float2((2.0f * point.x * inverseViewSize.x) - 1.0f,
                  (2.0f * -point.y * inverseViewSize.y) + 1.0f);
}

float fog_window_visibility(float2 point, constant Uniforms &uniforms) {
    if (!uniforms.isWindowInteractionEnabled || uniforms.windowRect.z <= 0.0) return 1.0;

    float2 center = uniforms.windowRect.xy + uniforms.windowRect.zw * 0.5;
    float2 halfSize = uniforms.windowRect.zw * 0.5;
    float displayScale = uniforms.screenSize.y / 1080.0;
    float radius = min(10.0 * displayScale, min(halfSize.x, halfSize.y));
    float2 offset = abs(point - center) - halfSize + radius;
    float distance = length(max(offset, 0.0)) + min(max(offset.x, offset.y), 0.0) - radius;
    return smoothstep(0.0, 120.0 * displayScale, distance);
}

vertex VertexOut vertex_main(const device Snowflake *snowflakes [[buffer(0)]],
                              constant Uniforms &uniforms [[buffer(1)]],
                              uint vertexID [[vertex_id]]) {
    VertexOut out;
    Snowflake flake = snowflakes[vertexID];
    float2 pos = convert_to_metal_coordinates(flake.position, uniforms.screenSize);
    float sizeRange = max(0.001, uniforms.maxSize - uniforms.minSize);
    float depth = 1.0 - clamp((flake.size - uniforms.minSize) / sizeRange, 0.0, 1.0);
    float haze = uniforms.fogDensity * (0.2 + depth * 0.8)
        * fog_window_visibility(flake.position, uniforms);
    out.position = float4(pos, 0, 1);
    out.pointSize = flake.size * uniforms.renderScale;
    out.color = flake.color;
    out.color.rgb = mix(out.color.rgb, float3(0.82, 0.87, 0.93), haze * 0.3);
    out.color.a *= 1.0 - haze * 0.75;
    out.haze = haze;
    return out;
}

fragment float4 fragment_main(VertexOut fragData [[stage_in]],
                               float2 pointCoord [[point_coord]]) {
    float dist = length(pointCoord - 0.5);
    float delta = fwidth(dist);
    float innerEdge = mix(0.45 - delta, 0.16, fragData.haze);
    float alpha = 1.0 - smoothstep(innerEdge, 0.48 + delta, dist);
    if (alpha < 0.01) discard_fragment();

    float finalAlpha = fragData.color.a * alpha;
    return float4(fragData.color.rgb * finalAlpha, finalAlpha);
}

struct FogVertexOut {
    float4 position [[position]];
};

vertex FogVertexOut fog_vertex(uint vertexID [[vertex_id]]) {
    const float2 positions[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    FogVertexOut out;
    out.position = float4(positions[vertexID], 0, 1);
    return out;
}

float fog_hash(float2 point) {
    float3 p3 = fract(float3(point.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

float fog_noise(float2 point) {
    float2 cell = floor(point);
    float2 local = fract(point);
    local = local * local * (3.0 - 2.0 * local);
    float a = fog_hash(cell);
    float b = fog_hash(cell + float2(1, 0));
    float c = fog_hash(cell + float2(0, 1));
    float d = fog_hash(cell + float2(1, 1));
    return mix(mix(a, b, local.x), mix(c, d, local.x), local.y);
}

fragment float4 fog_fragment(FogVertexOut fragData [[stage_in]],
                              constant Uniforms &uniforms [[buffer(1)]]) {
    if (uniforms.fogDensity <= 0.0) discard_fragment();

    float2 point = fragData.position.xy / uniforms.renderScale;
    float2 uv = point / uniforms.screenSize;
    float2 aspectUV = float2(uv.x * uniforms.screenSize.x / uniforms.screenSize.y, uv.y);
    float wind = clamp(uniforms.windStrength, 0.0, 5.0);
    float fogTime = uniforms.fogTime;
    float2 largeFlow = float2(fogTime * (0.015 + wind * 0.004), fogTime * 0.005);
    float largeNoise = fog_noise(aspectUV * 2.4 + largeFlow);
    float2 detailFlow = float2(-fogTime * 0.012, fogTime * 0.018);
    float detailNoise = fog_noise(aspectUV * 7.5 + detailFlow + (largeNoise - 0.5) * 0.35);
    float banks = largeNoise * 0.75 + detailNoise * 0.25;
    float densityVariation = (banks - 0.5) * 0.14;
    float modulation = 1.0 + sin(fogTime * 0.27) * 0.035
        + sin(fogTime * 0.11 + 1.7) * 0.015;
    float verticalGradient = mix(0.94, 1.06, uv.y);
    float alpha = uniforms.fogDensity * (0.38 + densityVariation) * modulation * verticalGradient;
    alpha *= fog_window_visibility(point, uniforms);

    if (alpha < 0.001) discard_fragment();
    return float4(0.82, 0.87, 0.93, alpha);
}

struct SnowdriftVertex {
    float2 position;
    float4 color;
};

struct SnowdriftVertexOut {
    float4 position [[position]];
    float4 color;
};

vertex SnowdriftVertexOut drift_vertex(const device SnowdriftVertex *vertices [[buffer(0)]],
                                        constant Uniforms &uniforms [[buffer(1)]],
                                        uint vertexID [[vertex_id]]) {
    SnowdriftVertexOut out;
    float2 position = convert_to_metal_coordinates(vertices[vertexID].position, uniforms.screenSize);
    out.position = float4(position, 0, 1);
    out.color = vertices[vertexID].color;
    return out;
}

fragment float4 drift_fragment(SnowdriftVertexOut fragData [[stage_in]]) {
    return fragData.color;
}
