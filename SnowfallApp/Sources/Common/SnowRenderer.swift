import MetalKit
import Foundation
import simd
import QuartzCore

struct SnowUniforms {
    var screenSize: simd_float2
    var mousePosition: simd_float2
    var windowRect: simd_float4
    var time: Float
    var deltaTime: Float
    var windStrength: Float
    var minSize: Float
    var maxSize: Float
    var minSpeed: Float
    var maxSpeed: Float
    var isWindowInteractionEnabled: Bool
    var particleCount: Float
    var renderScale: Float
    var fogDensity: Float
    var fogTime: Float
    var snowTime: Float
    var windDrift: Float
    var veilTravel: Float
    var farFlakeCount: Float
    var windowCornerRadius: Float
    var sizeExponent: Float
}

/// Matches `RescaleParams` in SnowShader.metal.
private struct SnowRescaleParams {
    var fromSpeed: simd_float2
    var toSpeed: simd_float2
    var fromSize: simd_float2
    var toSize: simd_float2
    var fromExponent: Float
    var toExponent: Float
}

final class SnowRenderer: NSObject {
    /// Must match `kLandingBinCount` in SnowShader.metal.
    static let landingBinCount = 256
    static let maxFramesInFlight = 3

    private var device: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var renderPipelineState: MTLRenderPipelineState!
    private var farPipelineState: MTLRenderPipelineState!
    private var veilPipelineState: MTLRenderPipelineState!
    private var driftPipelineState: MTLRenderPipelineState!
    private var releasedPipelineState: MTLRenderPipelineState!
    private var initPipelineState: MTLComputePipelineState?
    private var updatePipelineState: MTLComputePipelineState?
    private var rescalePipelineState: MTLComputePipelineState?

    /// The main snowfall lives only on the GPU; it is copied to `savedParticles`
    /// while GPU resources are released, so pausing doesn't reset the snowfall.
    private var particleBuffer: MTLBuffer?
    private var savedParticles: [Snowflake] = []
    private var needsParticleInitialization = true
    private var pendingRescale: SnowRescaleParams?
    private var releasedSnowflakes: [Snowflake] = []

    private final class FrameSlot {
        var releasedBuffer: MTLBuffer?
        var driftBuffer: MTLBuffer?
        var landingBuffer: MTLBuffer?
        /// Window the landing bins were recorded against; nil when nothing was recorded.
        var landingWindowID: UInt32?
        let available = DispatchSemaphore(value: 1)
    }
    private let frameSlots = (0..<SnowRenderer.maxFramesInFlight).map { _ in FrameSlot() }
    private var nextFrameSlot = 0
    private var particleCount: Int = 0
    private var globalRect: CGRect!
    private var screenRect: CGRect!
    private var backingScaleFactor: CGFloat = 1
    private var renderScale: Float = 1
    private var snowdrifts: SnowdriftController!
    private var appliedSpeedRange: ClosedRange<Float> = Settings.shared.snowflakeSpeedRange
    private var appliedSizeRange: ClosedRange<Float> = Settings.shared.snowflakeSizeRange
    private var appliedSizeExponent: Float = Settings.shared.sizeExponent

    var mousePosition: simd_float2 = simd_float2(-1000, -1000)
    var screenSize: simd_float2 = .zero

    private var cachedWindowRect: CGRect = .zero
    private var cachedWindowID: UInt32?
    private var cachedWindowSampleTime: CFTimeInterval = 0
    private var lastDrawTime: CFTimeInterval = CACurrentMediaTime()
    private var fogAnimationTime: Float = 0
    /// Clocks accumulated in Double so long sessions don't lose precision.
    private var snowTime: Double = 0
    private var windDrift: Double = 0
    private var veilTravel: Double = 0
    /// Corner radius used to mask the veil and far snow over the active window, in points.
    /// Slightly smaller than typical macOS windows so the veil never covers window corners.
    private let windowCornerRadiusPoints: CGFloat = 10
    /// Far-layer flakes per screen at 100% veil, for a 1512x982 pt screen; scales with area.
    private let farFlakesAtFullVeil = 12_000.0

    init(mtkView: MTKView, screenRect: CGRect, globalRect: CGRect, backingScaleFactor: CGFloat) {
        super.init()
        self.globalRect = globalRect
        self.screenRect = screenRect
        self.backingScaleFactor = backingScaleFactor
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.layer?.isOpaque = false

        self.screenSize = SIMD2(Float(screenRect.width * backingScaleFactor),
                                Float(screenRect.height * backingScaleFactor))
        self.renderScale = Float(mtkView.drawableSize.width) / screenSize.x
        self.snowdrifts = SnowdriftController(scale: Float(backingScaleFactor))
        self.particleCount = Settings.shared.maxSnowflakes
    }

    func resetFrameTime() {
        lastDrawTime = CACurrentMediaTime()
    }

    func restoreGPUResources(in view: MTKView) {
        device = view.device
        commandQueue = device.makeCommandQueue(maxCommandBufferCount: Self.maxFramesInFlight)
        renderScale = Float(view.drawableSize.width) / screenSize.x
        autoreleasepool { createPipelineStates() }
        restoreParticleBuffer()
        resetFrameTime()
    }

    func releaseGPUResources() {
        waitForFramesInFlight()
        saveParticles()
        particleBuffer = nil
        for slot in frameSlots {
            slot.releasedBuffer = nil
            slot.driftBuffer = nil
            slot.landingBuffer = nil
            slot.landingWindowID = nil
        }
        renderPipelineState = nil
        farPipelineState = nil
        veilPipelineState = nil
        driftPipelineState = nil
        releasedPipelineState = nil
        initPipelineState = nil
        updatePipelineState = nil
        rescalePipelineState = nil
        commandQueue = nil
        device = nil
    }

    private func waitForFramesInFlight() {
        for slot in frameSlots where slot.available.wait(timeout: .now() + 0.25) == .success {
            slot.available.signal()
        }
    }

    private func saveParticles() {
        guard let particleBuffer, !needsParticleInitialization, particleCount > 0,
              particleBuffer.length >= particleCount * MemoryLayout<Snowflake>.stride else { return }
        let pointer = particleBuffer.contents().bindMemory(to: Snowflake.self, capacity: particleCount)
        savedParticles = Array(UnsafeBufferPointer(start: pointer, count: particleCount))
    }

    private func restoreParticleBuffer() {
        if savedParticles.count == particleCount, particleCount > 0 {
            particleBuffer = savedParticles.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
            needsParticleInitialization = false
        } else {
            allocateParticleBuffer()
        }
        savedParticles = []
    }

    private func allocateParticleBuffer() {
        particleBuffer = device.makeBuffer(length: max(1, particleCount) * MemoryLayout<Snowflake>.stride,
                                           options: .storageModeShared)
        needsParticleInitialization = true
        pendingRescale = nil
    }

    private func createPipelineStates() {
        let library = device.makeDefaultLibrary()
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true
        pipelineDescriptor.colorAttachments[0].rgbBlendOperation = .add
        pipelineDescriptor.colorAttachments[0].alphaBlendOperation = .add
        pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
        pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        do {
            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "vertex_main")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fragment_main")
            renderPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "far_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "far_fragment")
            farPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "veil_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "veil_fragment")
            veilPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "drift_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "drift_fragment")
            driftPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "released_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fragment_main")
            releasedPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            func compute(_ name: String) throws -> MTLComputePipelineState? {
                guard let function = library?.makeFunction(name: name) else { return nil }
                return try device.makeComputePipelineState(function: function)
            }
            initPipelineState = try compute("init_snowflakes")
            updatePipelineState = try compute("update_snowflakes")
            rescalePipelineState = try compute("rescale_snowflakes")
        } catch {
            print("Pipeline Error: \(error)")
        }
    }

    private func updateParticleRangesIfNeeded() {
        let settings = Settings.shared
        guard settings.snowflakeSpeedRange != appliedSpeedRange
                || settings.snowflakeSizeRange != appliedSizeRange
                || settings.sizeExponent != appliedSizeExponent else { return }

        if !needsParticleInitialization {
            // Rescale from the ranges the particles currently have (including a rescale
            // that is queued but not yet encoded).
            let from = pendingRescale
            pendingRescale = SnowRescaleParams(
                fromSpeed: from?.fromSpeed ?? Self.vector(appliedSpeedRange),
                toSpeed: Self.vector(settings.snowflakeSpeedRange),
                fromSize: from?.fromSize ?? Self.vector(appliedSizeRange),
                toSize: Self.vector(settings.snowflakeSizeRange),
                fromExponent: from?.fromExponent ?? appliedSizeExponent,
                toExponent: settings.sizeExponent)
        }
        appliedSpeedRange = settings.snowflakeSpeedRange
        appliedSizeRange = settings.snowflakeSizeRange
        appliedSizeExponent = settings.sizeExponent
    }

    private static func vector(_ range: ClosedRange<Float>) -> simd_float2 {
        simd_float2(range.lowerBound, range.upperBound)
    }

    private func makeCurrentUniforms() -> SnowUniforms {
        let localOrigin = WindowInfo.shared.cast(from: globalRect, to: screenRect, point: cachedWindowRect.origin)
        return SnowUniforms(
            screenSize: screenSize,
            mousePosition: mousePosition,
            windowRect: simd_float4(
                Float(localOrigin.x * backingScaleFactor),
                Float(localOrigin.y * backingScaleFactor),
                Float(cachedWindowRect.width * backingScaleFactor),
                Float(cachedWindowRect.height * backingScaleFactor)
            ),
            time: Float(CACurrentMediaTime()),
            deltaTime: Float(CACurrentMediaTime() - lastDrawTime),
            windStrength: Settings.shared.windStrength,
            minSize: Settings.shared.snowflakeSizeRange.lowerBound,
            maxSize: Settings.shared.snowflakeSizeRange.upperBound,
            minSpeed: Settings.shared.snowflakeSpeedRange.lowerBound,
            maxSpeed: Settings.shared.snowflakeSpeedRange.upperBound,
            isWindowInteractionEnabled: Settings.shared.windowInteraction,
            particleCount: Float(particleCount),
            renderScale: renderScale,
            fogDensity: Settings.shared.fogDensity,
            fogTime: fogAnimationTime,
            snowTime: Float(snowTime),
            windDrift: Float(windDrift),
            veilTravel: Float(veilTravel),
            farFlakeCount: Float(farFlakeCount),
            windowCornerRadius: Float(windowCornerRadiusPoints * backingScaleFactor),
            sizeExponent: Settings.shared.sizeExponent
        )
    }

    private var farFlakeCount: Int {
        let area = Double(screenRect.width * screenRect.height) / (1512 * 982)
        return Int(Double(Settings.shared.fogDensity) * farFlakesAtFullVeil * area)
    }

    /// Far-layer speed relative to the speed setting. Must match `far_speed_factor` in SnowShader.metal.
    private static func farSpeedFactor(maxSize: Float) -> Double {
        0.7 * pow(2.2 / Double(max(maxSize, 0.3)), 0.85)
    }

    /// Relative gust strength in [-0.75, 0.75]. Must match `gust` in SnowShader.metal.
    private static func gust(at time: Double) -> Double {
        0.35 * sin(time * 0.37) + 0.25 * sin(time * 0.91 + 1.3) + 0.15 * sin(time * 2.3 + 0.7)
    }

    /// Advances the clocks shared by the simulation, the far layer and the veil.
    private func advanceClocks(by deltaTime: Float) {
        let settings = Settings.shared
        let dt = Double(deltaTime)
        snowTime += dt
        fogAnimationTime += deltaTime * settings.fogSpeed
        // Same wind as the simulation applies per unit of flake size, integrated over time.
        windDrift += Double(settings.windStrength) * (1 + Self.gust(at: snowTime)) * 0.05 * 60 * dt
        // The veil travels with the far snow (see `veil_flow_direction` in the shader).
        let fall = max(Double(settings.snowflakeSpeedRange.lowerBound + settings.snowflakeSpeedRange.upperBound)
                       * 0.5 * Self.farSpeedFactor(maxSize: settings.snowflakeSizeRange.upperBound), 0.05)
        let side = Double(settings.windStrength) * 0.05 * 2.2
        let pixelsPerSecond = (fall * fall + side * side).squareRoot() * 60
        veilTravel += dt * Double(settings.fogSpeed) * pixelsPerSecond / Double(max(screenSize.y, 1))
    }

    /// Called every frame; `WindowInfo` keeps the per-frame cost to one single-window query.
    private func updateActiveWindowRect() {
        if Settings.shared.windowInteraction,
           let window = WindowInfo.shared.getActiveWindow(), screenRect.intersects(window.frame) {
            cachedWindowRect = window.frame
            cachedWindowID = window.id
            cachedWindowSampleTime = window.sampleTime
        } else {
            cachedWindowRect = CGRect(x: -1000, y: -1000, width: 0, height: 0)
            cachedWindowID = nil
        }
    }

    /// Feeds landings recorded by the GPU into the snowdrift. Only called once the slot's
    /// previous command buffer has completed, so the bins are final.
    private func consumeLandings(in slot: FrameSlot) {
        guard let buffer = slot.landingBuffer else { return }
        defer { slot.landingWindowID = nil }
        guard let windowID = slot.landingWindowID else { return }
        let bins = buffer.contents().bindMemory(to: UInt32.self, capacity: Self.landingBinCount)
        for bin in 0..<Self.landingBinCount where bins[bin] > 0 {
            let fraction = (Float(bin) + 0.5) / Float(Self.landingBinCount)
            // Bins hold the sum of size² of landed flakes, in 1/100 units.
            let area = Float(bins[bin]) / 100 * Float.pi / 4
            snowdrifts.deposit(windowID: windowID, fraction: fraction, area: area)
            bins[bin] = 0
        }
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, count: Int) {
        encoder.setComputePipelineState(pipeline)
        let width = min(pipeline.threadExecutionWidth, pipeline.maxTotalThreadsPerThreadgroup)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
    }
}

extension SnowRenderer: MTKViewDelegate {
    internal func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        self.screenSize = SIMD2(Float(view.bounds.width * backingScaleFactor),
                                Float(view.bounds.height * backingScaleFactor))
        self.renderScale = Float(size.width) / screenSize.x
    }

    internal func draw(in view: MTKView) {
        autoreleasepool { drawFrame(in: view) }
    }

    private func drawFrame(in view: MTKView) {
        let slot = frameSlots[nextFrameSlot]
        // Never block the main thread: skip the frame if the GPU is still busy with this slot.
        guard slot.available.wait(timeout: .now()) == .success else { return }
        var submitted = false
        defer { if !submitted { slot.available.signal() } }
        guard let commandQueue, let device,
              let renderPipeline = renderPipelineState,
              let initPipeline = initPipelineState,
              let updatePipeline = updatePipelineState,
              let rescalePipeline = rescalePipelineState else { return }

        if particleCount != Settings.shared.maxSnowflakes {
            particleCount = Settings.shared.maxSnowflakes
            allocateParticleBuffer()
        }
        updateParticleRangesIfNeeded()
        guard let particleBuffer, let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        updateActiveWindowRect()

        let currentTime = CACurrentMediaTime()
        let deltaTime = Float(min(currentTime - lastDrawTime, 0.1))
        lastDrawTime = currentTime
        advanceClocks(by: deltaTime)

        var uniforms = makeCurrentUniforms()
        uniforms.deltaTime = deltaTime

        let accumulationEnabled = Settings.shared.windowInteraction && Settings.shared.snowAccumulationEnabled
        let driftWindow: SnowdriftWindow?
        if accumulationEnabled, let cachedWindowID {
            driftWindow = SnowdriftWindow(
                id: cachedWindowID,
                frame: CGRect(x: CGFloat(uniforms.windowRect.x), y: CGFloat(uniforms.windowRect.y),
                              width: CGFloat(uniforms.windowRect.z), height: CGFloat(uniforms.windowRect.w)),
                sampleTime: cachedWindowSampleTime
            )
        } else {
            driftWindow = nil
        }
        snowdrifts.update(activeWindow: driftWindow, isEnabled: accumulationEnabled, deltaTime: deltaTime,
                          wind: Settings.shared.windStrength, cornerRadius: uniforms.windowCornerRadius,
                          screenSize: screenSize)
        consumeLandings(in: slot)
        releasedSnowflakes.removeAll(keepingCapacity: true)
        snowdrifts.appendParticles(to: &releasedSnowflakes)
        let drifts = snowdrifts.renderables

        // MARK: Simulation (GPU)
        if slot.landingBuffer == nil {
            slot.landingBuffer = device.makeBuffer(length: Self.landingBinCount * MemoryLayout<UInt32>.stride,
                                                   options: .storageModeShared)
        }
        guard let landingBuffer = slot.landingBuffer,
              let compute = commandBuffer.makeComputeCommandEncoder() else { return }
        compute.setBuffer(particleBuffer, offset: 0, index: 0)
        if particleCount > 0 {
            if needsParticleInitialization {
                compute.setBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
                dispatch(compute, initPipeline, count: particleCount)
            } else if var rescale = pendingRescale {
                var count = UInt32(particleCount)
                compute.setBytes(&rescale, length: MemoryLayout<SnowRescaleParams>.stride, index: 1)
                compute.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 2)
                dispatch(compute, rescalePipeline, count: particleCount)
            }
            var accumulate: UInt32 = accumulationEnabled && cachedWindowID != nil ? 1 : 0
            compute.setBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            compute.setBuffer(landingBuffer, offset: 0, index: 2)
            compute.setBytes(&accumulate, length: MemoryLayout<UInt32>.stride, index: 3)
            dispatch(compute, updatePipeline, count: particleCount)
            slot.landingWindowID = accumulate != 0 ? cachedWindowID : nil
        }
        compute.endEncoding()
        needsParticleInitialization = false
        pendingRescale = nil

        // MARK: Per-frame CPU data
        let releasedCount = releasedSnowflakes.count
        let releasedSize = releasedCount * MemoryLayout<Snowflake>.stride
        if releasedSize > 0, slot.releasedBuffer?.length ?? 0 < releasedSize {
            slot.releasedBuffer = device.makeBuffer(length: max(4096, releasedSize), options: .storageModeShared)
        }
        if releasedSize > 0, let releasedBuffer = slot.releasedBuffer {
            releasedSnowflakes.withUnsafeBytes { bytes in
                releasedBuffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: releasedSize)
            }
        }

        // Height fields of all drifts, back to back; `driftOffsets` are byte offsets.
        var driftOffsets: [Int] = []
        let driftBufferSize = drifts.reduce(0) { $0 + $1.heights.count } * MemoryLayout<Float>.stride
        if driftBufferSize > 0, slot.driftBuffer?.length ?? 0 < driftBufferSize {
            slot.driftBuffer = device.makeBuffer(length: max(16_384, driftBufferSize), options: .storageModeShared)
        }
        if driftBufferSize > 0, let driftBuffer = slot.driftBuffer {
            var offset = 0
            for drift in drifts {
                driftOffsets.append(offset)
                drift.heights.withUnsafeBytes { bytes in
                    driftBuffer.contents().advanced(by: offset).copyMemory(from: bytes.baseAddress!,
                                                                           byteCount: bytes.count)
                    offset += bytes.count
                }
            }
        }

        // MARK: Rendering
        // Acquire the drawable as late as possible; if none is available, still commit the
        // simulation so the snowfall keeps moving.
        if let renderPassDescriptor = view.currentRenderPassDescriptor,
           let drawable = view.currentDrawable,
           let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
            renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            // Back to front: far snow, veil, main snowfall, snowdrift, snow falling off it.
            let farCount = Int(uniforms.farFlakeCount)
            if farCount > 0, let farPipeline = farPipelineState {
                renderEncoder.setRenderPipelineState(farPipeline)
                renderEncoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: farCount)
            }
            if uniforms.fogDensity > 0, let veilPipeline = veilPipelineState {
                renderEncoder.setRenderPipelineState(veilPipeline)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            renderEncoder.setRenderPipelineState(renderPipeline)
            if particleCount > 0 {
                renderEncoder.setVertexBuffer(particleBuffer, offset: 0, index: 0)
                renderEncoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: particleCount)
            }
            if !drifts.isEmpty, let driftPipeline = driftPipelineState, let driftBuffer = slot.driftBuffer {
                renderEncoder.setRenderPipelineState(driftPipeline)
                for (drift, offset) in zip(drifts, driftOffsets) {
                    var params = drift.params
                    renderEncoder.setVertexBytes(&params, length: MemoryLayout<SnowdriftParams>.stride, index: 2)
                    renderEncoder.setFragmentBytes(&params, length: MemoryLayout<SnowdriftParams>.stride, index: 2)
                    renderEncoder.setFragmentBuffer(driftBuffer, offset: offset, index: 0)
                    renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
            if releasedCount > 0, let releasedPipeline = releasedPipelineState,
               let releasedBuffer = slot.releasedBuffer {
                renderEncoder.setRenderPipelineState(releasedPipeline)
                renderEncoder.setVertexBuffer(releasedBuffer, offset: 0, index: 0)
                renderEncoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: releasedCount)
            }
            renderEncoder.endEncoding()
            commandBuffer.present(drawable)
        }

        commandBuffer.addCompletedHandler { _ in slot.available.signal() }
        nextFrameSlot = (nextFrameSlot + 1) % frameSlots.count
        submitted = true
        commandBuffer.commit()
    }
}
