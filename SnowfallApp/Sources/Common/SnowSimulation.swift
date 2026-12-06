import simd

/// CPU physics for the small set of particles released from snowdrifts.
/// The main snowfall is simulated on the GPU (`update_snowflakes` in SnowShader.metal).
enum SnowSimulation {
    static func updateReleased(_ flakes: inout [Snowflake], uniforms u: SnowUniforms) {
        let step = u.deltaTime * 60
        for id in flakes.indices {
            flakes[id].velocity.y += 0.08 * step
            flakes[id].position += flakes[id].velocity * step
            flakes[id].position.x += u.windStrength * flakes[id].size * 0.025 * step
            let remaining = u.screenSize.y - flakes[id].position.y
            if remaining < 100 {
                flakes[id].color.w = min(flakes[id].color.w, max(0, remaining / 100))
            }
        }
        flakes.removeAll { flake in
            flake.position.y > u.screenSize.y + flake.size
                || flake.position.x < -200 || flake.position.x > u.screenSize.x + 200
                || flake.color.w <= 0
        }
    }
}
