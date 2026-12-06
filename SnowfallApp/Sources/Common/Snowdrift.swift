import CoreGraphics
import QuartzCore
import simd

// Snow that accumulates on the top edge of the active window.
//
// The drift is a height field with one column every ~2 pt. Landed snow piles up where it
// falls and only slides to a neighbour when the slope gets steeper than the angle of repose,
// so the surface stays lumpy instead of levelling into a slab. Snow at the window ends and
// rounded corners spills off. When the window loses focus the drift collapses in a wave of
// clumps and powder; shaking the window knocks snow off.
//
// All lengths are backing pixels of the screen, times are seconds.

/// Matches `DriftParams` in SnowShader.metal.
struct SnowdriftParams {
    /// x: left edge of the window, y: its top edge.
    var origin: simd_float2
    var width: Float
    var columnCount: Float
    var maxHeight: Float
    var cornerRadius: Float
}

struct SnowdriftRenderable {
    var params: SnowdriftParams
    var heights: [Float]
}

struct SnowdriftWindow: Equatable {
    var id: UInt32
    var frame: CGRect
    /// When the window frame was sampled; used to estimate how the window moves.
    var sampleTime: CFTimeInterval
}

private struct Drift {
    var id: UInt32
    var frame: CGRect
    var heights: [Float]
    /// Fixed per drift: where snow sticks better and how high it can pile up.
    var seed: Float = Float.random(in: 0...1000)
    /// Collapse state: when each column falls, and time since the collapse started.
    var releaseTimes: [Float] = []
    var elapsed: Float = 0

    var columnWidth: Float { Float(frame.width) / Float(max(heights.count - 1, 1)) }
    var mass: Float { heights.reduce(0, +) * columnWidth }

    func x(ofColumn column: Int) -> Float { Float(frame.minX) + Float(column) * columnWidth }
}

private struct DriftParticle {
    var position: SIMD2<Float>
    var velocity: SIMD2<Float>
    var size: Float
    var alpha: Float
    var gravity: Float
    /// How quickly the particle adopts the air velocity (1/s).
    var drag: Float
    /// Alpha lost per second.
    var fade: Float
    var softness: Float
}

/// Collects released snow from neighbouring columns into one clump.
private struct ClumpBuilder {
    var mass: Float = 0
    var weightedX: Float = 0
    var height: Float = 0
    var targetMass: Float = 0
}

final class SnowdriftController {
    private let scale: Float
    private let columnSpacingPoints: Float = 2
    private let maxHeightPoints: Float = 16
    /// tan(35°): steeper slopes slide.
    private let angleOfRepose: Float = 0.7
    /// Share of a landed flake's area that stays as snow (fresh snow compacts, most flakes bounce).
    private let depositEfficiency: Float = 0.08
    /// Window acceleration that starts knocking snow off, in points/s².
    private let shakeThresholdPoints: Float = 6000
    private let maxParticles = 4000

    private var attached: Drift?
    private var collapsing: [Drift] = []
    private var particles: [DriftParticle] = []
    private var cornerRadius: Float = 0
    private var spillLeft: Float = 0
    private var spillRight: Float = 0

    private var lastSample: (time: CFTimeInterval, origin: SIMD2<Float>)?
    private var windowVelocity = SIMD2<Float>(0, 0)
    private var windowAcceleration = SIMD2<Float>(0, 0)

    private var maxHeight: Float { maxHeightPoints * scale }

    init(scale: Float) {
        self.scale = scale
    }

    // MARK: - Frame update

    func update(activeWindow: SnowdriftWindow?, isEnabled: Bool, deltaTime dt: Float,
                wind: Float, cornerRadius: Float, screenSize: SIMD2<Float>) {
        self.cornerRadius = cornerRadius
        if let current = attached, !isEnabled || activeWindow?.id != current.id {
            startCollapse(of: current)
            attached = nil
            resetMotion()
        }

        if isEnabled, let window = activeWindow, window.frame.width > 0 {
            if attached == nil {
                attached = Drift(id: window.id, frame: window.frame,
                                 heights: [Float](repeating: 0, count: columnCount(for: window.frame.width)))
                lastSample = nil
            } else {
                trackMotion(of: window, deltaTime: dt)
                resize(to: window.frame)
            }
        }

        if attached != nil {
            relaxAttached()
            shakeOff(deltaTime: dt)
        }
        advanceCollapses(deltaTime: dt)
        updateParticles(deltaTime: dt, wind: wind, screenSize: screenSize)
    }

    /// `fraction` is the landing position across the window width (0...1), `area` the total
    /// area of the flakes that landed there, in square pixels.
    func deposit(windowID: UInt32, fraction: Float, area: Float) {
        guard let drift = attached, drift.id == windowID else { return }
        let count = drift.heights.count
        let span = Float(count - 1) / Float(SnowRenderer.landingBinCount)
        let center = fraction * Float(count - 1) + Float.random(in: -0.5...0.5) * span
        let column = min(count - 1, max(0, Int(center.rounded())))
        // Snow sticks better in some stretches than others, which builds broad lumps
        // (~50 pt) on top of the fine-grained randomness of individual flakes.
        let stickiness = 0.5 + valueNoise(Float(column) / (25 * columnScale(drift)) + drift.seed)
        let gain = area * depositEfficiency * stickiness / drift.columnWidth
        add(gain * 0.5, to: column)
        add(gain * 0.25, to: column - 1)
        add(gain * 0.25, to: column + 1)
    }

    var renderables: [SnowdriftRenderable] {
        var result: [SnowdriftRenderable] = []
        for drift in collapsing + (attached.map { [$0] } ?? []) where drift.heights.count > 1 {
            result.append(SnowdriftRenderable(
                params: SnowdriftParams(origin: SIMD2(Float(drift.frame.minX), Float(drift.frame.minY)),
                                        width: Float(drift.frame.width),
                                        columnCount: Float(drift.heights.count),
                                        maxHeight: maxHeight, cornerRadius: cornerRadius),
                heights: drift.heights))
        }
        return result
    }

    /// Released clumps and powder, for drawing. `velocity.x` carries the edge softness.
    func appendParticles(to flakes: inout [Snowflake]) {
        for particle in particles {
            flakes.append(Snowflake(position: particle.position,
                                    velocity: SIMD2(particle.softness, 0),
                                    color: SIMD4(1, 1, 1, particle.alpha),
                                    size: particle.size))
        }
    }

    // MARK: - Accumulation

    private func columnCount(for width: CGFloat) -> Int {
        min(4096, max(8, Int(Float(width) / (columnSpacingPoints * scale)) + 1))
    }

    /// Columns per 2 pt (1 at the default spacing), to express noise scales in points.
    private func columnScale(_ drift: Drift) -> Float {
        2 * scale / drift.columnWidth
    }

    private func add(_ amount: Float, to column: Int) {
        guard let count = attached?.heights.count, column >= 0, column < count else { return }
        attached!.heights[column] += amount
    }

    /// Lets steep slopes slide, and spills snow that doesn't fit at the window ends.
    private func relaxAttached() {
        guard attached != nil else { return }
        let count = attached!.heights.count
        let columnWidth = attached!.columnWidth
        let limit = angleOfRepose * columnWidth

        for pass in 0..<2 {
            let forward = pass % 2 == 0
            for step in 0..<(count - 1) {
                let left = forward ? step : count - 2 - step
                let right = left + 1
                let difference = attached!.heights[left] - attached!.heights[right]
                let excess = abs(difference) - limit
                guard excess > 0 else { continue }
                let moved = excess * 0.25
                if difference > 0 {
                    attached!.heights[left] -= moved
                    attached!.heights[right] += moved
                } else {
                    attached!.heights[right] -= moved
                    attached!.heights[left] += moved
                }
            }
        }

        // Near the ends the window edge curves away, so less snow fits there. The ceiling also
        // undulates, so even a full drift stays lumpy instead of becoming a flat slab.
        let ramp = max(cornerRadius, 4 * scale) + 4 * scale
        let seed = attached!.seed
        let ceilingScale = 40 * columnScale(attached!)
        for column in 0..<count {
            let edgeDistance = Float(min(column, count - 1 - column)) * columnWidth
            let ceiling = maxHeight * (0.7 + 0.3 * valueNoise(Float(column) / ceilingScale + seed * 1.7))
            let capacity = ceiling * min(1, (edgeDistance + columnWidth * 0.5) / ramp)
            let height = attached!.heights[column]
            guard height > capacity else { continue }
            attached!.heights[column] = capacity
            if edgeDistance < ramp {
                let spilled = (height - capacity) * columnWidth
                if column < count / 2 { spillLeft += spilled } else { spillRight += spilled }
            }
        }

        let clumpMass = Float.pi * pow(3 * scale, 2)
        let drift = attached!
        let baseY = Float(drift.frame.minY)
        if spillLeft > clumpMass {
            spawnClump(mass: spillLeft, x: Float(drift.frame.minX) + columnWidth, y: baseY - 2 * scale,
                       height: 4 * scale, velocity: SIMD2(-25 * scale, 0))
            spillLeft = 0
        }
        if spillRight > clumpMass {
            spawnClump(mass: spillRight, x: Float(drift.frame.maxX) - columnWidth, y: baseY - 2 * scale,
                       height: 4 * scale, velocity: SIMD2(25 * scale, 0))
            spillRight = 0
        }
    }

    /// Keeps snow in place relative to the window when it is resized; snow past the new
    /// right edge falls.
    private func resize(to frame: CGRect) {
        guard var drift = attached else { return }
        let newCount = columnCount(for: frame.width)
        guard newCount != drift.heights.count || frame.width != drift.frame.width else {
            attached?.frame = frame
            return
        }
        let oldWidth = drift.columnWidth
        let newWidth = Float(frame.width) / Float(max(newCount - 1, 1))
        var heights = [Float](repeating: 0, count: newCount)
        for column in 0..<newCount {
            let source = Float(column) * newWidth / oldWidth
            let index = Int(source)
            guard index < drift.heights.count - 1 else { continue }
            let t = source - Float(index)
            heights[column] = drift.heights[index] * (1 - t) + drift.heights[index + 1] * t
        }
        // Snow beyond the new width falls off the right edge.
        let keptColumns = Int(Float(frame.width) / oldWidth)
        if keptColumns < drift.heights.count - 1 {
            var builder = ClumpBuilder()
            for column in (keptColumns + 1)..<drift.heights.count {
                release(mass: drift.heights[column] * oldWidth, x: Float(frame.maxX),
                        height: drift.heights[column], baseY: Float(frame.minY),
                        velocity: SIMD2(10 * scale, 0), into: &builder)
            }
            flush(&builder, baseY: Float(frame.minY), velocity: SIMD2(10 * scale, 0))
        }
        drift.frame = frame
        drift.heights = heights
        attached = drift
    }

    // MARK: - Window motion

    private func resetMotion() {
        lastSample = nil
        windowVelocity = .zero
        windowAcceleration = .zero
    }

    private func trackMotion(of window: SnowdriftWindow, deltaTime dt: Float) {
        let origin = SIMD2(Float(window.frame.minX), Float(window.frame.minY))
        guard let last = lastSample else {
            lastSample = (window.sampleTime, origin)
            return
        }
        guard window.sampleTime > last.time else {
            windowAcceleration *= exp(-dt * 20)
            return
        }
        let interval = Float(window.sampleTime - last.time)
        lastSample = (window.sampleTime, origin)
        guard interval < 0.12 else {
            windowVelocity = .zero
            windowAcceleration = .zero
            return
        }
        let velocity = (origin - last.origin) / interval
        let acceleration = (velocity - windowVelocity) / interval
        windowAcceleration = windowAcceleration * 0.5 + acceleration * 0.5
        windowVelocity = velocity
    }

    /// Hard jerks knock snow off, mostly from the trailing end of the drift.
    private func shakeOff(deltaTime dt: Float) {
        let threshold = shakeThresholdPoints * scale
        let magnitude = simd_length(windowAcceleration)
        guard magnitude > threshold, let drift = attached else { return }
        let rate = min((magnitude - threshold) / threshold, 3) * 0.6
        let fraction = min(rate * dt, 0.5)
        // Snow lags behind the window: accelerating right throws it off the left end.
        let lean = -windowAcceleration.x / magnitude
        let count = drift.heights.count
        let velocity = windowVelocity * 0.7
        let baseY = Float(drift.frame.minY)
        var builder = ClumpBuilder()
        for column in 0..<count {
            let position = Float(column) / Float(count - 1) * 2 - 1
            let weight = max(0, 1 + 0.6 * lean * position)
            let removed = drift.heights[column] * min(1, fraction * weight)
            guard removed > 0 else { flush(&builder, baseY: baseY, velocity: velocity); continue }
            attached!.heights[column] -= removed
            release(mass: removed * drift.columnWidth, x: drift.x(ofColumn: column),
                    height: drift.heights[column], baseY: baseY, velocity: velocity, into: &builder)
        }
        flush(&builder, baseY: baseY, velocity: velocity)
    }

    // MARK: - Collapse

    private func startCollapse(of drift: Drift) {
        let count = drift.heights.count
        guard count > 1, drift.mass > Float.pi * scale * scale else { return }
        var collapse = drift
        let fromLeft = Bool.random()
        let seed = Float.random(in: 0...100)
        collapse.releaseTimes = (0..<count).map { column in
            let position = Float(column) / Float(count - 1)
            let order = fromLeft ? position : 1 - position
            // A wave across the drift, broken up so neighbouring stretches fall together.
            return 0.3 * order + 0.15 * valueNoise(Float(column) / 14 + seed)
        }
        collapse.elapsed = 0
        collapsing.append(collapse)
    }

    private func advanceCollapses(deltaTime dt: Float) {
        for index in collapsing.indices {
            collapsing[index].elapsed += dt
            let drift = collapsing[index]
            let baseY = Float(drift.frame.minY)
            var builder = ClumpBuilder()
            for column in drift.heights.indices {
                let height = drift.heights[column]
                guard height > 0, drift.releaseTimes[column] <= drift.elapsed else {
                    flush(&builder, baseY: baseY, velocity: .zero)
                    continue
                }
                collapsing[index].heights[column] = 0
                release(mass: height * drift.columnWidth, x: drift.x(ofColumn: column),
                        height: height, baseY: baseY, velocity: .zero, into: &builder)
            }
            flush(&builder, baseY: baseY, velocity: .zero)
        }
        collapsing.removeAll { drift in !drift.heights.contains { $0 > 0 } }
    }

    // MARK: - Particles

    private func release(mass: Float, x: Float, height: Float, baseY: Float,
                         velocity: SIMD2<Float>, into builder: inout ClumpBuilder) {
        guard mass > 0 else { return }
        if builder.mass == 0 {
            // Clumps are about as big as the snow is deep, within reason.
            let size = min(max(height * Float.random(in: 0.7...1.2), 2.5 * scale), 12 * scale)
            builder.targetMass = Float.pi * size * size / 4 / 0.7
        }
        builder.mass += mass
        builder.weightedX += mass * x
        builder.height = max(builder.height, height)
        if builder.mass >= builder.targetMass {
            flush(&builder, baseY: baseY, velocity: velocity)
        }
    }

    private func flush(_ builder: inout ClumpBuilder, baseY: Float, velocity: SIMD2<Float>) {
        defer { builder = ClumpBuilder() }
        guard builder.mass > 0.5 * scale * scale else { return }
        spawnClump(mass: builder.mass, x: builder.weightedX / builder.mass,
                   y: baseY - builder.height * 0.5, height: builder.height, velocity: velocity)
    }

    /// 70% of the mass falls as one clump, the rest as powder that drifts on the wind.
    private func spawnClump(mass: Float, x: Float, y: Float, height: Float, velocity: SIMD2<Float>) {
        guard particles.count < maxParticles else { return }
        let clumpMass = mass * 0.7
        let size = 2 * (clumpMass / Float.pi).squareRoot()
        particles.append(DriftParticle(
            position: SIMD2(x, y),
            velocity: velocity + SIMD2(Float.random(in: -20...20), Float.random(in: -10...25)) * scale,
            size: size, alpha: 0.95, gravity: 700 * scale, drag: 0.15, fade: 0, softness: 0.1))

        let powderArea = Float.pi * pow(0.8 * scale, 2)
        let powderCount = min(12, Int(mass * 0.3 / powderArea))
        for _ in 0..<powderCount {
            particles.append(DriftParticle(
                position: SIMD2(x + Float.random(in: -size...size), y - Float.random(in: 0...height)),
                velocity: velocity + SIMD2(Float.random(in: -40...40), Float.random(in: -30...10)) * scale,
                size: Float.random(in: 0.8...1.8) * scale, alpha: Float.random(in: 0.35...0.7),
                gravity: 60 * scale, drag: 2.5, fade: Float.random(in: 0.45...0.9), softness: 0.5))
        }
    }

    private func updateParticles(deltaTime dt: Float, wind: Float, screenSize: SIMD2<Float>) {
        guard !particles.isEmpty else { return }
        for index in particles.indices {
            var particle = particles[index]
            // Same wind per unit of size as the snowfall, plus a gentle fall for powder.
            let air = SIMD2(wind * 0.05 * 60 * particle.size, 30 * scale)
            particle.velocity += (air - particle.velocity) * min(1, particle.drag * dt)
            particle.velocity.y += particle.gravity * dt
            particle.position += particle.velocity * dt
            particle.alpha -= particle.fade * dt
            particles[index] = particle
        }
        particles.removeAll { particle in
            particle.alpha <= 0 || particle.position.y > screenSize.y + particle.size
                || particle.position.x < -200 || particle.position.x > screenSize.x + 200
        }
    }

    private func valueNoise(_ x: Float) -> Float {
        let cell = x.rounded(.down)
        let t = x - cell
        let smooth = t * t * (3 - 2 * t)
        return hash(cell) + (hash(cell + 1) - hash(cell)) * smooth
    }

    private func hash(_ x: Float) -> Float {
        let value = sin(x * 127.1) * 43758.5453
        return value - value.rounded(.down)
    }
}
