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
    var fallDistance: Float = 0
    var fallVelocity: Float = 0
    var horizontalOffset: Float = 0
    var opacity: Float = 1

    var hasSnow: Bool {
        heights.contains { $0 > 0.01 }
    }
}

final class SnowdriftController {
    private let columnCount = 64
    private let scale: Float
    private var screenSize: simd_float2
    private var attached: Snowdrift?
    private var falling: [Snowdrift] = []

    init(screenSize: simd_float2, scale: Float) {
        self.screenSize = screenSize
        self.scale = scale
    }

    func resize(screenSize: simd_float2) {
        self.screenSize = screenSize
    }

    func update(activeWindow: SnowdriftWindow?, deltaTime: Float, windStrength: Float, isEnabled: Bool) {
        if let current = attached, !isEnabled || activeWindow?.id != current.id {
            if current.hasSnow { falling.append(current) }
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

        let step = min(deltaTime, 0.1)
        for index in falling.indices {
            falling[index].fallVelocity += 700 * scale * step
            falling[index].fallDistance += falling[index].fallVelocity * step
            falling[index].horizontalOffset += windStrength * 18 * scale * step

            let drift = falling[index]
            let top = Float(drift.frame.minY) + drift.fallDistance - 36 * scale
            let remaining = screenSize.y - top
            falling[index].opacity = min(1, max(0, remaining / (100 * scale)))
        }
        falling.removeAll { drift in
            let top = Float(drift.frame.minY) + drift.fallDistance - 36 * scale
            return top > screenSize.y + 40 * scale || drift.opacity <= 0
        }
    }

    func deposit(at x: Float, amount: Float) {
        guard var drift = attached, drift.frame.width > 0 else { return }
        let position = (x - Float(drift.frame.minX)) / Float(drift.frame.width)
        let column = min(columnCount - 1, max(0, Int(position * Float(columnCount))))
        add(amount * 0.1, to: column - 2, heights: &drift.heights)
        add(amount * 0.35, to: column - 1, heights: &drift.heights)
        add(amount, to: column, heights: &drift.heights)
        add(amount * 0.35, to: column + 1, heights: &drift.heights)
        add(amount * 0.1, to: column + 2, heights: &drift.heights)
        attached = drift
    }

    func makeVertices() -> [SnowdriftVertex] {
        let driftCount = (attached == nil ? 0 : 1) + falling.count
        var vertices: [SnowdriftVertex] = []
        vertices.reserveCapacity(driftCount * (columnCount - 1) * 6)
        if let attached { appendVertices(for: attached, to: &vertices) }
        for drift in falling { appendVertices(for: drift, to: &vertices) }
        return vertices
    }

    private func add(_ amount: Float, to column: Int, heights: inout [Float]) {
        guard heights.indices.contains(column) else { return }
        heights[column] = min(36 * scale, heights[column] + amount)
    }

    private func appendVertices(for drift: Snowdrift, to vertices: inout [SnowdriftVertex]) {
        let width = Float(drift.frame.width)
        guard width > 0 else { return }
        let minimumX = Float(drift.frame.minX)
        let base = Float(drift.frame.minY) + 2 * scale + drift.fallDistance
        let crumbling = min(10 * scale, drift.fallDistance * 0.035)
        let swaying = min(5 * scale, drift.fallDistance * 0.015)

        for column in 0..<(columnCount - 1) {
            let next = column + 1
            let leftHeight = smoothedHeight(at: column, in: drift.heights)
            let rightHeight = smoothedHeight(at: next, in: drift.heights)
            guard max(leftHeight, rightHeight) > 0.05 else { continue }

            let leftFall = drift.fallDistance > 0 ? sin(Float(column) * 2.17) * crumbling : 0
            let rightFall = drift.fallDistance > 0 ? sin(Float(next) * 2.17) * crumbling : 0
            let leftSway = drift.fallDistance > 0 ? sin(Float(column) * 1.31) * swaying : 0
            let rightSway = drift.fallDistance > 0 ? sin(Float(next) * 1.31) * swaying : 0
            let leftX = minimumX + width * Float(column) / Float(columnCount - 1)
                + drift.horizontalOffset + leftSway
            let rightX = minimumX + width * Float(next) / Float(columnCount - 1)
                + drift.horizontalOffset + rightSway
            let leftBase = base + leftFall
            let rightBase = base + rightFall
            let leftTop = leftBase - leftHeight
            let rightTop = rightBase - rightHeight
            let topColor = SIMD4<Float>(1, 1, 1, 0.96 * drift.opacity)
            let bottomColor = SIMD4<Float>(0.91, 0.95, 1, 0.84 * drift.opacity)

            vertices.append(SnowdriftVertex(position: SIMD2(leftX, leftTop), color: topColor))
            vertices.append(SnowdriftVertex(position: SIMD2(leftX, leftBase), color: bottomColor))
            vertices.append(SnowdriftVertex(position: SIMD2(rightX, rightBase), color: bottomColor))
            vertices.append(SnowdriftVertex(position: SIMD2(leftX, leftTop), color: topColor))
            vertices.append(SnowdriftVertex(position: SIMD2(rightX, rightBase), color: bottomColor))
            vertices.append(SnowdriftVertex(position: SIMD2(rightX, rightTop), color: topColor))
        }
    }

    private func smoothedHeight(at column: Int, in heights: [Float]) -> Float {
        let previous = heights[max(0, column - 1)]
        let next = heights[min(columnCount - 1, column + 1)]
        return (previous + heights[column] * 2 + next) / 4
    }
}
