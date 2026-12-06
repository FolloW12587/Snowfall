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

struct RescaleParams {
    float2 fromSpeed;
    float2 toSpeed;
    float2 fromSize;
    float2 toSize;
};

// Must match SnowRenderer.landingBinCount.
constant uint kLandingBinCount = 256;

uint hash_uint(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352dU;
    x ^= x >> 15;
    x *= 0x846ca68bU;
    x ^= x >> 16;
    return x;
}

float random01(uint id, uint salt, float time) {
    uint h = hash_uint(id * 0x9E3779B9U ^ hash_uint(salt * 0x85EBCA6BU + as_type<uint>(time)));
    return float(h >> 8) * (1.0 / 16777216.0);
}

float spawn_x(uint id, uint salt, constant Uniforms &u) {
    return random01(id, salt, u.time) * (u.screenSize.x + 400.0) - 200.0;
}

float random_size(uint id, uint salt, constant Uniforms &u) {
    return u.minSize + random01(id, salt, u.time) * (u.maxSize - u.minSize);
}

kernel void init_snowflakes(device Snowflake *flakes [[buffer(0)]],
                            constant Uniforms &u [[buffer(1)]],
                            uint id [[thread_position_in_grid]]) {
    if (id >= uint(u.particleCount)) return;
    float size = random_size(id, 1, u);
    Snowflake flake;
    flake.position = float2(spawn_x(id, 0, u), random01(id, 2, u.time) * u.screenSize.y);
    flake.velocity = float2(0.0, u.minSpeed + random01(id, 3, u.time) * (u.maxSpeed - u.minSpeed));
    flake.color = float4(1.0, 1.0, 1.0, max(0.2, size / u.maxSize));
    flake.size = size;
    flake.hasLanded = false;
    flakes[id] = flake;
}

float range_fraction(float value, float2 range) {
    if (range.y <= range.x) return 0.0;
    return clamp((value - range.x) / (range.y - range.x), 0.0, 1.0);
}

kernel void rescale_snowflakes(device Snowflake *flakes [[buffer(0)]],
                               constant RescaleParams &p [[buffer(1)]],
                               constant uint &count [[buffer(2)]],
                               uint id [[thread_position_in_grid]]) {
    if (id >= count) return;
    Snowflake flake = flakes[id];
    float size = mix(p.toSize.x, p.toSize.y, range_fraction(flake.size, p.fromSize));
    flake.size = size;
    flake.velocity.y = mix(p.toSpeed.x, p.toSpeed.y, range_fraction(flake.velocity.y, p.fromSpeed));
    flake.color.a = max(0.2, size / p.toSize.y);
    flakes[id] = flake;
}

kernel void update_snowflakes(device Snowflake *flakes [[buffer(0)]],
                              constant Uniforms &u [[buffer(1)]],
                              device atomic_uint *landings [[buffer(2)]],
                              constant uint &accumulate [[buffer(3)]],
                              uint id [[thread_position_in_grid]]) {
    if (id >= uint(u.particleCount)) return;
    Snowflake flake = flakes[id];
    float step = u.deltaTime * 60.0;

    bool onWindow = u.isWindowInteractionEnabled
        && flake.position.x >= u.windowRect.x
        && flake.position.x <= u.windowRect.x + u.windowRect.z
        && flake.position.y >= u.windowRect.y
        && flake.position.y <= u.windowRect.y + u.windowRect.w;

    if (onWindow) {
        if (accumulate != 0 && !flake.hasLanded) {
            float fraction = (flake.position.x - u.windowRect.x) / max(u.windowRect.z, 1.0);
            uint bin = min(kLandingBinCount - 1, uint(max(fraction, 0.0) * float(kLandingBinCount)));
            // Fixed point: 1/1000 of a size unit.
            atomic_fetch_add_explicit(&landings[bin], uint(flake.size * 1000.0), memory_order_relaxed);
            flake.hasLanded = true;
        }
        flake.position += flake.velocity * (0.1 * step);
        flake.size -= 0.1 * step;
        if (flake.size <= 0.5) {
            flake.position = float2(spawn_x(id, 4, u), -10.0);
            flake.size = random_size(id, 5, u);
            flake.hasLanded = false;
        }
    } else {
        flake.position += flake.velocity * step;
        flake.position.x += u.windStrength * 0.05 * step * flake.size;
        float2 direction = flake.position - u.mousePosition;
        float distanceSquared = dot(direction, direction);
        if (distanceSquared > 0.0 && distanceSquared < 2500.0) {
            float distance = sqrt(distanceSquared);
            float force = (50.0 - distance) / 50.0;
            flake.position += direction / distance * (force * 20.0 * step);
        }
        if (flake.position.y > u.screenSize.y + flake.size) {
            flake.position = float2(spawn_x(id, 6, u), -flake.size);
            flake.hasLanded = false;
        }
        if (flake.position.x > u.screenSize.x + 200.0) {
            flake.position.x = -100.0;
        } else if (flake.position.x < -200.0) {
            flake.position.x = u.screenSize.x + 100.0;
        }
    }
    flakes[id] = flake;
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
