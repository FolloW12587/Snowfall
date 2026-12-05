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
};

float2 convert_to_metal_coordinates(float2 point, float2 viewSize) {
    float2 inverseViewSize = 1.0 / viewSize;
    return float2((2.0f * point.x * inverseViewSize.x) - 1.0f,
                  (2.0f * -point.y * inverseViewSize.y) + 1.0f);
}

vertex VertexOut vertex_main(const device Snowflake *snowflakes [[buffer(0)]],
                              constant Uniforms &uniforms [[buffer(1)]],
                              uint vertexID [[vertex_id]]) {
    VertexOut out;
    float2 pos = convert_to_metal_coordinates(snowflakes[vertexID].position, uniforms.screenSize);
    out.position = float4(pos, 0, 1);
    out.pointSize = snowflakes[vertexID].size * uniforms.renderScale;
    out.color = snowflakes[vertexID].color;
    return out;
}

fragment float4 fragment_main(VertexOut fragData [[stage_in]],
                               float2 pointCoord [[point_coord]]) {
    float dist = length(pointCoord - 0.5);
    float delta = fwidth(dist);
    float alpha = 1.0 - smoothstep(0.45 - delta, 0.45 + delta, dist);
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
    float noise = fog_noise(uv * float2(9.0, 6.0) + float2(uniforms.time * 0.025, 0.0));
    float alpha = uniforms.fogDensity * (0.38 + noise * 0.16);

    if (uniforms.isWindowInteractionEnabled && uniforms.windowRect.z > 0.0) {
        float2 minimum = uniforms.windowRect.xy;
        float2 maximum = minimum + uniforms.windowRect.zw;
        float2 distance = max(max(minimum - point, point - maximum), 0.0);
        float feather = 28.0 * uniforms.screenSize.y / 1080.0;
        alpha *= smoothstep(0.0, feather, length(distance));
    }

    if (alpha < 0.001) discard_fragment();
    return float4(0.94, 0.97, 1.0, alpha);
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
