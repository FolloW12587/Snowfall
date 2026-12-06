import simd

struct Snowflake {
    var position: simd_float2
    var velocity: simd_float2
    var color: simd_float4
    var size: Float
    /// The flake's own size; `size` shrinks below it while the flake melts on a window.
    var baseSize: Float
    var hasLanded: Bool

    init(position: simd_float2, velocity: simd_float2, color: simd_float4, size: Float,
         hasLanded: Bool = false) {
        self.position = position
        self.velocity = velocity
        self.color = color
        self.size = size
        self.baseSize = size
        self.hasLanded = hasLanded
    }
}
