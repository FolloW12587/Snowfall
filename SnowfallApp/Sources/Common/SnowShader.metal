#include <metal_stdlib>
using namespace metal;

// Units: positions, sizes and speeds are in backing pixels of the screen
// (speeds per 1/60 s step); the drawable may be smaller, see `renderScale`.

struct Snowflake {
    float2 position;
    float2 velocity;
    float4 color;
    float size;
    /// The flake's own size; `size` shrinks below it while the flake melts on a window.
    float baseSize;
    bool hasLanded;
};

struct VertexOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float4 color;
    float softness;
    /// 1 for distant flakes, which pass behind the active window and are hidden by it.
    float behindWindow;
};

// Must match SnowUniforms in SnowRenderer.swift.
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
    /// Veil morphing clock: integral of the veil speed setting over time.
    float fogTime;
    /// Seconds since the renderer started; drives sway and gusts.
    float snowTime;
    /// Integral of the gusting wind (per unit of flake size), for the stateless far layer.
    float windDrift;
    /// Integral of the veil's travel along the snowfall, in screen heights.
    float veilTravel;
    float farFlakeCount;
    float windowCornerRadius;
    /// Size distribution exponent: 1 = uniform sizes, higher = more small, distant flakes.
    float sizeExponent;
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
    float fromExponent;
    float toExponent;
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

/// Per-flake constant random value (does not change over time).
float flake_constant(uint id, uint salt) {
    return random01(id, salt, 0.0);
}

float spawn_x(uint id, uint salt, constant Uniforms &u) {
    return random01(id, salt, u.time) * (u.screenSize.x + 400.0) - 200.0;
}

float random_size(uint id, uint salt, constant Uniforms &u) {
    return u.minSize + pow(random01(id, salt, u.time), u.sizeExponent) * (u.maxSize - u.minSize);
}

float size_fraction(float size, constant Uniforms &u) {
    return saturate((size - u.minSize) / max(u.maxSize - u.minSize, 0.001));
}

/// Perspective: a flake twice as far looks half as big and moves half as fast. The speed
/// setting applies to the nearest (largest) flakes; smaller ones are scaled down by this.
/// The exponent is a bit below 1 so the tiniest flakes don't come to a near standstill.
float perspective(float size, float maxSize) {
    return pow(max(size, 0.3) / max(maxSize, 0.3), 0.85);
}

/// Only flakes close enough to the viewer hit the active window; smaller (more distant)
/// flakes pass behind it.
bool is_near(float size, constant Uniforms &u) {
    return size >= 0.4 * u.maxSize;
}

/// Far-layer speed relative to the speed setting. Must match SnowRenderer.farSpeedFactor.
float far_speed_factor(constant Uniforms &u) {
    return 0.7 * perspective(2.2, u.maxSize);
}

/// Relative gust strength in [-0.75, 0.75]. Must match SnowRenderer.gust(at:).
float gust(float t) {
    return 0.35 * sin(t * 0.37) + 0.25 * sin(t * 0.91 + 1.3) + 0.15 * sin(t * 2.3 + 0.7);
}

/// Gusts travel across the screen in the wind direction instead of hitting everywhere at once.
float local_gust(float x, constant Uniforms &u) {
    float direction = u.windStrength >= 0.0 ? 1.0 : -1.0;
    return gust(u.snowTime - x * direction / 900.0);
}

/// 0 inside the active window (with rounded corners), 1 outside, antialiased over one drawable pixel.
float window_coverage(float2 point, constant Uniforms &u) {
    if (!u.isWindowInteractionEnabled || u.windowRect.z <= 0.0) return 1.0;
    float2 halfSize = u.windowRect.zw * 0.5;
    float2 center = u.windowRect.xy + halfSize;
    float radius = min(u.windowCornerRadius, min(halfSize.x, halfSize.y));
    float2 q = abs(point - center) - halfSize + radius;
    float distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    return saturate(distance * u.renderScale + 0.5);
}

// MARK: - Simulation (main snowfall)

/// Gives a flake a random size and the speed and brightness that go with it. Each flake keeps
/// these for good (only a settings change rescales them): if flakes were given new sizes when
/// they melt on the window, near flakes (the only ones that hit it) would keep turning into
/// small ones, which never turn back, and the snowfall would thin out.
void assign_size(thread Snowflake &flake, uint id, uint salt, constant Uniforms &u) {
    float size = random_size(id, salt, u);
    flake.size = size;
    flake.baseSize = size;
    flake.velocity = float2(0.0, mix(u.minSpeed, u.maxSpeed, random01(id, salt + 100, u.time))
        * perspective(size, u.maxSize));
    flake.color = float4(1.0, 1.0, 1.0, max(0.2, size / u.maxSize));
}

/// Brings a flake that melted on the window back at the top, at full size. It re-enters only
/// after the time it would still have needed to fall past the bottom: respawning right away
/// would make flakes that hit the window cycle faster than the rest and crowd the screen.
void respawn_after_window(thread Snowflake &flake, uint id, constant Uniforms &u) {
    float remaining = max(u.screenSize.y - flake.position.y, 0.0);
    flake.size = flake.baseSize;
    flake.position = float2(spawn_x(id, 4, u), -flake.size - remaining);
    flake.hasLanded = false;
}

kernel void init_snowflakes(device Snowflake *flakes [[buffer(0)]],
                            constant Uniforms &u [[buffer(1)]],
                            uint id [[thread_position_in_grid]]) {
    if (id >= uint(u.particleCount)) return;
    Snowflake flake;
    assign_size(flake, id, 1, u);
    flake.position = float2(spawn_x(id, 0, u), random01(id, 2, u.time) * u.screenSize.y);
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
    // Keep each flake's place in the distribution: undo the old exponent, apply the new one.
    float seed = pow(range_fraction(flake.baseSize, p.fromSize), 1.0 / p.fromExponent);
    float size = mix(p.toSize.x, p.toSize.y, pow(seed, p.toExponent));
    flake.baseSize = size;
    // Undo the old perspective scaling to find where the flake sits in the speed range.
    float nearSpeed = flake.velocity.y / perspective(flake.baseSize, p.fromSize.y);
    float speedFraction = range_fraction(nearSpeed, p.fromSpeed);
    flake.size = size;
    flake.velocity.y = mix(p.toSpeed.x, p.toSpeed.y, speedFraction) * perspective(size, p.toSize.y);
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

    // Flakes already melting on the window stay there even as they shrink.
    bool onWindow = u.isWindowInteractionEnabled
        && (flake.hasLanded || is_near(flake.size, u))
        && flake.position.x >= u.windowRect.x
        && flake.position.x <= u.windowRect.x + u.windowRect.z
        && flake.position.y >= u.windowRect.y
        && flake.position.y <= u.windowRect.y + u.windowRect.w;

    if (onWindow) {
        if (!flake.hasLanded) {
            // Only flakes that just came in over the top edge can settle, and only some
            // of them stick, so the drift builds up unevenly.
            float depthIntoWindow = flake.position.y - u.windowRect.y;
            bool cameOverTop = depthIntoWindow <= max(flake.velocity.y, 1.0) * step * 2.0 + flake.size;
            bool sticks = random01(id, 9, u.time) < 0.4;
            if (accumulate != 0 && cameOverTop && sticks) {
                float fraction = (flake.position.x - u.windowRect.x) / max(u.windowRect.z, 1.0);
                uint bin = min(kLandingBinCount - 1, uint(max(fraction, 0.0) * float(kLandingBinCount)));
                // Fixed point: size² in 1/100 units.
                atomic_fetch_add_explicit(&landings[bin], uint(flake.size * flake.size * 100.0),
                                          memory_order_relaxed);
            }
            flake.hasLanded = true;
        }
        flake.position += flake.velocity * (0.1 * step);
        flake.size -= 0.1 * step;
        if (flake.size <= 0.5) {
            respawn_after_window(flake, id, u);
        }
    } else if (flake.hasLanded) {
        // The window it was melting on lost focus or moved away: finish it off the same way,
        // otherwise it would keep falling shrunken for good.
        respawn_after_window(flake, id, u);
    } else {
        float wind = u.windStrength * (1.0 + local_gust(flake.position.x, u));
        flake.position += flake.velocity * step;
        flake.position.x += wind * 0.05 * step * flake.size;

        // Flutter: each flake sways with its own rhythm; distant flakes sway proportionally less.
        float sway = 0.9 * perspective(flake.size, u.maxSize);
        float frequency = 1.2 + flake_constant(id, 7) * 1.6;
        float phase = flake_constant(id, 8) * 6.2831853;
        flake.position.x += sin(u.snowTime * frequency + phase) * sway * step;
        flake.position.y += cos(u.snowTime * frequency * 1.7 + phase) * 0.12 * sway * step;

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

// MARK: - Main snowflakes

vertex VertexOut vertex_main(const device Snowflake *snowflakes [[buffer(0)]],
                              constant Uniforms &uniforms [[buffer(1)]],
                              uint vertexID [[vertex_id]]) {
    VertexOut out;
    Snowflake flake = snowflakes[vertexID];
    out.position = float4(convert_to_metal_coordinates(flake.position, uniforms.screenSize), 0, 1);
    out.pointSize = flake.size * uniforms.renderScale;
    out.color = flake.color;
    // The nearest flakes are slightly out of focus.
    out.softness = smoothstep(0.7, 1.0, size_fraction(flake.size, uniforms)) * 0.6;
    out.behindWindow = flake.hasLanded || is_near(flake.size, uniforms) ? 0.0 : 1.0;
    return out;
}

fragment float4 fragment_main(VertexOut fragData [[stage_in]],
                               float2 pointCoord [[point_coord]],
                               constant Uniforms &uniforms [[buffer(1)]]) {
    float dist = length(pointCoord - 0.5);
    float delta = fwidth(dist);
    float innerEdge = mix(0.45 - delta, 0.12, fragData.softness);
    float alpha = 1.0 - smoothstep(innerEdge, 0.48 + delta, dist);
    if (fragData.behindWindow > 0.0) {
        alpha *= window_coverage(fragData.position.xy / uniforms.renderScale, uniforms);
    }
    if (alpha < 0.01) discard_fragment();

    float finalAlpha = fragData.color.a * alpha;
    return float4(fragData.color.rgb * finalAlpha, finalAlpha);
}

// Clumps and powder falling from a snowdrift. They are not part of the snowfall's size range,
// so their edge softness is passed in `velocity.x`.
vertex VertexOut released_vertex(const device Snowflake *particles [[buffer(0)]],
                                 constant Uniforms &uniforms [[buffer(1)]],
                                 uint vertexID [[vertex_id]]) {
    VertexOut out;
    Snowflake particle = particles[vertexID];
    out.position = float4(convert_to_metal_coordinates(particle.position, uniforms.screenSize), 0, 1);
    out.pointSize = max(particle.size * uniforms.renderScale, 1.0);
    out.color = particle.color;
    out.softness = particle.velocity.x;
    out.behindWindow = 0.0;
    return out;
}

// MARK: - Far layer
// Thousands of tiny, slow, faint flakes. They have no state: each position is a function
// of the flake index and time, so the layer costs no simulation and no buffers.

struct FarVertexOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float alpha;
};

float wrap(float value, float period) {
    return value - period * floor(value / period);
}

vertex FarVertexOut far_vertex(constant Uniforms &u [[buffer(1)]],
                               uint id [[vertex_id]]) {
    const float margin = 20.0;
    float2 period = u.screenSize + 2.0 * margin;
    float depth = flake_constant(id, 13);                 // 0 = farthest
    float size = mix(1.2, 3.2, depth * depth);
    // Beyond the smallest main flakes, so slower still than perspective alone suggests.
    float fall = mix(u.minSpeed, u.maxSpeed, flake_constant(id, 14))
        * 0.7 * perspective(size, u.maxSize) * 60.0;       // px per second
    float frequency = 0.8 + flake_constant(id, 15) * 1.2;
    float phase = flake_constant(id, 16) * 6.2831853;
    float sway = sin(u.snowTime * frequency + phase) * mix(1.5, 5.0, depth);

    float2 position;
    position.y = wrap(flake_constant(id, 11) * period.y + u.snowTime * fall, period.y) - margin;
    position.x = wrap(flake_constant(id, 12) * period.x + u.windDrift * size + sway, period.x) - margin;

    FarVertexOut out;
    out.position = float4(convert_to_metal_coordinates(position, u.screenSize), 0, 1);
    float pointSize = size * u.renderScale;
    out.alpha = mix(0.16, 0.45, depth) * (0.6 + 0.4 * u.fogDensity);
    if (pointSize < 1.5) {
        // Keep sub-pixel flakes as faint 1.5 px dots instead of aliased specks.
        out.alpha *= pointSize / 1.5;
        pointSize = 1.5;
    }
    out.pointSize = pointSize;
    return out;
}

fragment float4 far_fragment(FarVertexOut in [[stage_in]],
                             float2 pointCoord [[point_coord]],
                             constant Uniforms &u [[buffer(1)]]) {
    float shape = 1.0 - smoothstep(0.15, 0.5, length(pointCoord - 0.5));
    float alpha = in.alpha * shape * window_coverage(in.position.xy / u.renderScale, u);
    if (alpha < 0.004) discard_fragment();
    return float4(1.0, 1.0, 1.0, alpha);
}

// MARK: - Veil
// Snow haze drawn between the far layer and the main flakes. It is stretched into streaks
// along the snowfall direction, travels with the far snow and brightens with passing gusts.

struct VeilVertexOut {
    float4 position [[position]];
};

vertex VeilVertexOut veil_vertex(uint vertexID [[vertex_id]]) {
    const float2 positions[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VeilVertexOut out;
    out.position = float4(positions[vertexID], 0, 1);
    return out;
}

float veil_hash(float2 point) {
    float3 p3 = fract(float3(point.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

float veil_noise(float2 point) {
    float2 cell = floor(point);
    float2 local = fract(point);
    local = local * local * (3.0 - 2.0 * local);
    float a = veil_hash(cell);
    float b = veil_hash(cell + float2(1, 0));
    float c = veil_hash(cell + float2(0, 1));
    float d = veil_hash(cell + float2(1, 1));
    return mix(mix(a, b, local.x), mix(c, d, local.x), local.y);
}

/// Direction the far snow travels on screen. Must match SnowRenderer.veilFlow.
float2 veil_flow_direction(constant Uniforms &u) {
    float fall = max(0.5 * (u.minSpeed + u.maxSpeed) * far_speed_factor(u), 0.05);
    float side = u.windStrength * 0.05 * 2.2;
    return normalize(float2(side, fall));
}

fragment float4 veil_fragment(VeilVertexOut in [[stage_in]],
                              constant Uniforms &u [[buffer(1)]]) {
    float2 point = in.position.xy / u.renderScale;
    float coverage = window_coverage(point, u);
    if (coverage <= 0.0) discard_fragment();

    float2 p = point / u.screenSize.y;
    float2 along = veil_flow_direction(u);
    float2 across = float2(along.y, -along.x);
    // Coordinates in the snowfall frame: streaks are long along the fall and narrow across it.
    // Streaks are small enough that the screen always holds a mix of thick and thin haze,
    // so the overall density never drops out at once.
    float2 c = float2(dot(p, across) * 7.0, (dot(p, along) - u.veilTravel) * 2.2);
    float n = 0.55 * veil_noise(c)
        + 0.30 * veil_noise(c * 2.03 + float2(u.fogTime * 0.11, 0.0))
        + 0.15 * veil_noise(c * 4.10 - float2(0.0, u.fogTime * 0.07));
    float banks = smoothstep(0.25, 0.8, n);

    float gustiness = saturate(abs(u.windStrength) * 0.5);
    float gustBoost = 1.0 + 0.35 * local_gust(point.x, u) * gustiness;
    // Thin areas keep 65% of the average haze: it varies, but never clears completely.
    float alpha = u.fogDensity * 0.32 * mix(0.65, 1.3, banks) * gustBoost * coverage;
    if (alpha < 0.002) discard_fragment();
    return float4(0.86, 0.90, 0.96, alpha);
}

// MARK: - Snowdrifts
// One quad above the window's top edge; the surface is interpolated from the height field
// per pixel, so the edge is smooth and antialiased regardless of the column spacing.

// Must match SnowdriftParams in Snowdrift.swift.
struct DriftParams {
    float2 origin;          // x: window left edge, y: window top edge
    float width;
    float columnCount;
    float maxHeight;
    float cornerRadius;
};

struct DriftVertexOut {
    float4 position [[position]];
};

vertex DriftVertexOut drift_vertex(constant Uniforms &u [[buffer(1)]],
                                   constant DriftParams &p [[buffer(2)]],
                                   uint vertexID [[vertex_id]]) {
    float pad = 2.0 / u.renderScale;
    float left = p.origin.x - pad;
    float right = p.origin.x + p.width + pad;
    float top = p.origin.y - p.maxHeight - pad;
    float bottom = p.origin.y + p.cornerRadius + pad;
    float2 corners[4] = { float2(left, top), float2(right, top), float2(left, bottom), float2(right, bottom) };
    DriftVertexOut out;
    out.position = float4(convert_to_metal_coordinates(corners[vertexID], u.screenSize), 0, 1);
    return out;
}

/// Catmull-Rom interpolation of the height field; also returns the slope (dh/dx).
float drift_height(constant float *heights, constant DriftParams &p, float x, thread float &slope) {
    int last = int(p.columnCount) - 1;
    float columnWidth = p.width / max(float(last), 1.0);
    float u = clamp((x - p.origin.x) / columnWidth, 0.0, float(last));
    int i = min(int(floor(u)), max(last - 1, 0));
    float t = u - float(i);
    float h0 = heights[max(i - 1, 0)];
    float h1 = heights[i];
    float h2 = heights[min(i + 1, last)];
    float h3 = heights[min(i + 2, last)];
    float a = -0.5 * h0 + 1.5 * h1 - 1.5 * h2 + 0.5 * h3;
    float b = h0 - 2.5 * h1 + 2.0 * h2 - 0.5 * h3;
    float c = -0.5 * h0 + 0.5 * h2;
    slope = ((3.0 * a * t + 2.0 * b) * t + c) / columnWidth;
    return max(((a * t + b) * t + c) * t + h1, 0.0);
}

/// The window's top edge, following its rounded corners.
float drift_base(float x, constant DriftParams &p) {
    float r = p.cornerRadius;
    float edgeDistance = min(x - p.origin.x, p.origin.x + p.width - x);
    if (edgeDistance >= r) return p.origin.y;
    float k = r - edgeDistance;
    return p.origin.y + r - sqrt(max(r * r - k * k, 0.0));
}

fragment float4 drift_fragment(DriftVertexOut in [[stage_in]],
                               constant float *heights [[buffer(0)]],
                               constant Uniforms &u [[buffer(1)]],
                               constant DriftParams &p [[buffer(2)]]) {
    float2 point = in.position.xy / u.renderScale;
    if (point.x < p.origin.x || point.x > p.origin.x + p.width) discard_fragment();
    float slope;
    float height = drift_height(heights, p, point.x, slope);
    if (height < 0.25) discard_fragment();

    float pixel = 1.0 / u.renderScale;
    float base = drift_base(point.x, p);
    float top = base - height;
    float topCoverage = saturate((point.y - top) / (pixel * sqrt(1.0 + slope * slope)) + 0.5);
    float bottomCoverage = saturate((base - point.y) / pixel + 1.0);
    // The first thin layer fades in rather than appearing as a hard line.
    float coverage = topCoverage * bottomCoverage * smoothstep(0.25, 2.5, height);
    if (coverage < 0.004) discard_fragment();

    float depth = saturate((point.y - top) / max(height, 1.0));
    float3 color = mix(float3(1.0), float3(0.84, 0.89, 0.97), smoothstep(0.15, 1.0, depth));
    // Contact shadow where the snow sits on the window.
    color *= mix(1.0, 0.86, smoothstep(base - 3.0 * pixel, base, point.y));
    // Grain and sparkles fixed to the snow, so they move with the window.
    float grain = veil_hash(floor(float2(point.x - p.origin.x, point.y - base) / 1.5));
    color *= 0.97 + 0.06 * grain;
    if (grain > 0.985 && depth < 0.6) color = float3(1.0);
    return float4(color, 0.96 * coverage);
}
