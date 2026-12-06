import CoreGraphics
import simd

struct SnowdriftVertex {
    var position: simd_float2
    var color: simd_float4
}

struct SnowdriftWindow: Equatable {
    var id: UInt32
    var frame: CGRect
}

private struct Snowdrift {
    var id: UInt32
    var frame: CGRect
    var heights: [Float]

    var hasSnow: Bool {
        heights.contains { $0 > 0.001 }
    }
}

final class SnowdriftController {
    private let columnCount = 64
    private let scale: Float
    private let smoothingWeights: [Float] = [1, 2, 4, 6, 7, 6, 4, 2, 1]
    private var attached: Snowdrift?
    private var burstSeed = 0

    init(scale: Float) {
        self.scale = scale
    }

    func update(activeWindow: SnowdriftWindow?, deltaTime: Float,
                windStrength: Float, isEnabled: Bool) -> [Snowflake] {
        var released: [Snowflake] = []
        if let current = attached, !isEnabled || activeWindow?.id != current.id {
            if current.hasSnow { released = makeBurst(from: current, windStrength: windStrength) }
            attached = nil
        }

        if isEnabled, let activeWindow {
            if attached == nil {
                attached = Snowdrift(id: activeWindow.id, frame: activeWindow.frame,
                                     heights: [Float](repeating: 0, count: columnCount))
            } else {
                attached?.frame = activeWindow.frame
            }
        }
        settle(deltaTime: deltaTime)
        return released
    }

    private func settle(deltaTime: Float) {
        guard var drift = attached else { return }
        let average = drift.heights.reduce(0, +) / Float(columnCount)
        let blend = min(1, max(0, deltaTime * 0.35))
        for column in drift.heights.indices {
            drift.heights[column] += (average - drift.heights[column]) * blend
        }
        attached = drift
    }

    /// `fraction` is the landing position across the window width (0...1).
    func deposit(windowID: UInt32, fraction: Float, amount: Float) {
        guard attached?.id == windowID else { return }
        let column = min(columnCount - 1, max(0, Int(fraction * Float(columnCount))))
        // Mutate in place: copying `attached` first would duplicate the heights array on every call.
        add(amount * 0.1, to: column - 2, heights: &attached!.heights)
        add(amount * 0.35, to: column - 1, heights: &attached!.heights)
        add(amount, to: column, heights: &attached!.heights)
        add(amount * 0.35, to: column + 1, heights: &attached!.heights)
        add(amount * 0.1, to: column + 2, heights: &attached!.heights)
    }

    func makeVertices() -> [SnowdriftVertex] {
        guard let attached else { return [] }
        var vertices: [SnowdriftVertex] = []
        vertices.reserveCapacity((columnCount - 1) * 6)
        appendVertices(for: attached, to: &vertices)
        return vertices
    }

    private func add(_ amount: Float, to column: Int, heights: inout [Float]) {
        guard heights.indices.contains(column) else { return }
        heights[column] = min(7.2 * scale, heights[column] + amount)
    }

    private func makeBurst(from drift: Snowdrift, windStrength: Float) -> [Snowflake] {
        burstSeed += 1
        let profile = drift.heights.indices.map { smoothedHeight(at: $0, in: drift.heights) }
        let totalMass = profile.reduce(0, +)
        let logicalMass = totalMass / scale
        let count = min(400, max(1, Int(logicalMass * 0.85)))
        let columnWidth = Float(drift.frame.width) / Float(columnCount - 1)

        return (0..<count).map { index in
            let column = weightedColumn(random: random(index, salt: 0), heights: profile)
            let x = Float(drift.frame.minX) + Float(column) * columnWidth
                + (random(index, salt: 1) - 0.5) * columnWidth
            let y = Float(drift.frame.minY) + 0.4 * scale
                - random(index, salt: 2) * profile[column]
            let size = (1.5 + random(index, salt: 3) * 2.5) * scale
            let velocity = SIMD2(
                ((random(index, salt: 4) - 0.5) * 0.8 + windStrength * 0.12) * scale,
                (0.8 + random(index, salt: 5) * 1.2) * scale
            )
            let opacity = 0.5 + random(index, salt: 6) * 0.4
            return Snowflake(position: SIMD2(x, y), velocity: velocity,
                             color: SIMD4(1, 1, 1, opacity), size: size)
        }
    }

    private func weightedColumn(random: Float, heights: [Float]) -> Int {
        var target = random * heights.reduce(0, +)
        for (column, height) in heights.enumerated() {
            target -= height
            if target <= 0 { return column }
        }
        return heights.count - 1
    }

    private func random(_ index: Int, salt: Int) -> Float {
        let seed = Float(index * 12 + salt * 37 + burstSeed * 101)
        let value = sin(seed * 12.9898) * 43758.5453
        return value - floor(value)
    }

    private func appendVertices(for drift: Snowdrift, to vertices: inout [SnowdriftVertex]) {
        let width = Float(drift.frame.width)
        guard width > 0 else { return }
        let minimumX = Float(drift.frame.minX)
        let base = Float(drift.frame.minY) + 0.4 * scale

        for column in 0..<(columnCount - 1) {
            let next = column + 1
            let leftHeight = smoothedHeight(at: column, in: drift.heights)
            let rightHeight = smoothedHeight(at: next, in: drift.heights)
            guard max(leftHeight, rightHeight) > 0.01 else { continue }

            let leftX = minimumX + width * Float(column) / Float(columnCount - 1)
            let rightX = minimumX + width * Float(next) / Float(columnCount - 1)
            let leftTop = base - leftHeight
            let rightTop = base - rightHeight
            let topColor = SIMD4<Float>(1, 1, 1, 0.96)
            let bottomColor = SIMD4<Float>(0.91, 0.95, 1, 0.84)

            vertices.append(SnowdriftVertex(position: SIMD2(leftX, leftTop), color: topColor))
            vertices.append(SnowdriftVertex(position: SIMD2(leftX, base), color: bottomColor))
            vertices.append(SnowdriftVertex(position: SIMD2(rightX, base), color: bottomColor))
            vertices.append(SnowdriftVertex(position: SIMD2(leftX, leftTop), color: topColor))
            vertices.append(SnowdriftVertex(position: SIMD2(rightX, base), color: bottomColor))
            vertices.append(SnowdriftVertex(position: SIMD2(rightX, rightTop), color: topColor))
        }
    }

    private func smoothedHeight(at column: Int, in heights: [Float]) -> Float {
        var total: Float = 0
        for offset in -4...4 {
            let index = min(columnCount - 1, max(0, column + offset))
            total += heights[index] * smoothingWeights[offset + 4]
        }
        let smoothed = total / smoothingWeights.reduce(0, +)
        let edgeDistance = min(column, columnCount - 1 - column)
        let edge = min(1, Float(edgeDistance) / 4)
        return smoothed * edge * edge * (3 - 2 * edge)
    }
}
