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
}

final class SnowRenderer: NSObject {
    private var device: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var renderPipelineState: MTLRenderPipelineState!
    private var fogPipelineState: MTLRenderPipelineState!
    private var driftPipelineState: MTLRenderPipelineState!
    private var snowflakes: [Snowflake] = []
    private var releasedSnowflakes: [Snowflake] = []
    private final class FrameSlot {
        var buffer: MTLBuffer?
        var driftBuffer: MTLBuffer?
        let available = DispatchSemaphore(value: 1)
    }
    private let frameSlots = [FrameSlot(), FrameSlot()]
    private var nextFrameSlot = 0
    private var particleCount: Int = 0
    private var globalRect: CGRect!
    private var screenRect: CGRect!
    private var backingScaleFactor: CGFloat = 1
    private var renderScale: Float = 1
    private var snowdrifts: SnowdriftController!
    private var appliedSpeedRange: ClosedRange<Float> = Settings.shared.snowflakeSpeedRange
    private var appliedSizeRange: ClosedRange<Float> = Settings.shared.snowflakeSizeRange

    var mousePosition: simd_float2 = simd_float2(-1000, -1000)
    var screenSize: simd_float2 = .zero

    private var cachedWindowRect: CGRect = .zero
    private var cachedWindowID: UInt32?
    private var lastWindowCheckTime: TimeInterval = 0
    private let windowCheckInterval: TimeInterval = 0.5
    private var lastDrawTime: CFTimeInterval = CACurrentMediaTime()
    private var fogAnimationTime: Float = 0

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
        generateSnowflakes()
    }

    func resetFrameTime() {
        lastDrawTime = CACurrentMediaTime()
    }

    func restoreGPUResources(in view: MTKView) {
        device = view.device
        commandQueue = device.makeCommandQueue(maxCommandBufferCount: 2)
        renderScale = Float(view.drawableSize.width) / screenSize.x
        autoreleasepool { createPipelineStates() }
        resetFrameTime()
    }

    func releaseGPUResources() {
        for slot in frameSlots {
            slot.buffer = nil
            slot.driftBuffer = nil
        }
        renderPipelineState = nil
        fogPipelineState = nil
        driftPipelineState = nil
        commandQueue = nil
        device = nil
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
            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "fog_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fog_fragment")
            fogPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "drift_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "drift_fragment")
            driftPipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        } catch {
            print("Render Pipeline Error: \(error)")
        }
    }

    private func generateSnowflakes() {
        particleCount = Settings.shared.maxSnowflakes
        initializeParticles()
    }

    private func initializeParticles() {
        appliedSpeedRange = Settings.shared.snowflakeSpeedRange
        appliedSizeRange = Settings.shared.snowflakeSizeRange
        snowflakes = SnowSimulation.initialize(count: particleCount, uniforms: makeCurrentUniforms())
    }

    private func updateParticleRangesIfNeeded() {
        let settings = Settings.shared
        let speedChanged = settings.snowflakeSpeedRange != appliedSpeedRange
        let sizeChanged = settings.snowflakeSizeRange != appliedSizeRange
        guard speedChanged || sizeChanged else { return }

        SnowSimulation.rescale(&snowflakes,
                               fromSpeed: appliedSpeedRange, toSpeed: settings.snowflakeSpeedRange,
                               fromSize: appliedSizeRange, toSize: settings.snowflakeSizeRange)
        appliedSpeedRange = settings.snowflakeSpeedRange
        appliedSizeRange = settings.snowflakeSizeRange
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
            fogTime: fogAnimationTime
        )
    }

    private func updateActiveWindowRect() {
        let currentTime = CACurrentMediaTime()
        if currentTime - lastWindowCheckTime > windowCheckInterval {
            if Settings.shared.windowInteraction,
               let window = WindowInfo.shared.getActiveWindow(), screenRect.intersects(window.frame) {
                cachedWindowRect = window.frame
                cachedWindowID = window.id
            } else {
                cachedWindowRect = CGRect(x: -1000, y: -1000, width: 0, height: 0)
                cachedWindowID = nil
            }
            lastWindowCheckTime = currentTime
        }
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
        guard slot.available.wait(timeout: .now()) == .success else { return }
        var submitted = false
        defer { if !submitted { slot.available.signal() } }
        guard let commandQueue, let device,
              let renderPipeline = renderPipelineState,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor else { return }

        if particleCount != Settings.shared.maxSnowflakes {
            generateSnowflakes()
        } else {
            updateParticleRangesIfNeeded()
        }

        updateActiveWindowRect()

        let currentTime = CACurrentMediaTime()
        let deltaTime = Float(min(currentTime - lastDrawTime, 0.1))
        lastDrawTime = currentTime
        fogAnimationTime += deltaTime * Settings.shared.fogSpeed

        var uniforms = makeCurrentUniforms()
        uniforms.deltaTime = deltaTime

        let accumulationEnabled = Settings.shared.windowInteraction && Settings.shared.snowAccumulationEnabled
        let driftWindow: SnowdriftWindow?
        if accumulationEnabled, let cachedWindowID {
            driftWindow = SnowdriftWindow(
                id: cachedWindowID,
                frame: CGRect(x: CGFloat(uniforms.windowRect.x), y: CGFloat(uniforms.windowRect.y),
                              width: CGFloat(uniforms.windowRect.z), height: CGFloat(uniforms.windowRect.w))
            )
        } else {
            driftWindow = nil
        }
        let burst = snowdrifts.update(activeWindow: driftWindow, deltaTime: deltaTime,
                                      windStrength: Settings.shared.windStrength,
                                      isEnabled: accumulationEnabled)
        releasedSnowflakes.append(contentsOf: burst)
        SnowSimulation.updateReleased(&releasedSnowflakes, uniforms: uniforms)
        let landingHandler: ((Float, Float) -> Void)? = accumulationEnabled ? { x, amount in
            self.snowdrifts.deposit(at: x, amount: amount)
        } : nil
        SnowSimulation.update(&snowflakes, uniforms: uniforms, onLanding: landingHandler)
        let driftVertices = snowdrifts.makeVertices()

        let totalParticleCount = particleCount + releasedSnowflakes.count
        let bufferSize = totalParticleCount * MemoryLayout<Snowflake>.stride
        if slot.buffer?.length ?? 0 < bufferSize {
            slot.buffer = device.makeBuffer(length: bufferSize, options: .storageModeShared)
        }
        guard let particleBuffer = slot.buffer else { return }
        snowflakes.withUnsafeBytes { bytes in
            particleBuffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: particleCount * MemoryLayout<Snowflake>.stride)
        }
        if !releasedSnowflakes.isEmpty {
            releasedSnowflakes.withUnsafeBytes { bytes in
                particleBuffer.contents().advanced(by: particleCount * MemoryLayout<Snowflake>.stride)
                    .copyMemory(from: bytes.baseAddress!, byteCount: releasedSnowflakes.count * MemoryLayout<Snowflake>.stride)
            }
        }

        let driftBufferSize = driftVertices.count * MemoryLayout<SnowdriftVertex>.stride
        if driftBufferSize > 0, slot.driftBuffer?.length ?? 0 < driftBufferSize {
            slot.driftBuffer = device.makeBuffer(length: max(4096, driftBufferSize), options: .storageModeShared)
        }
        if driftBufferSize > 0, let driftBuffer = slot.driftBuffer {
            driftVertices.withUnsafeBytes { bytes in
                driftBuffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: driftBufferSize)
            }
        }

        let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor)!
        if uniforms.fogDensity > 0, let fogPipeline = fogPipelineState {
            renderEncoder.setRenderPipelineState(fogPipeline)
            renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        renderEncoder.setRenderPipelineState(renderPipeline)
        renderEncoder.setVertexBuffer(particleBuffer, offset: 0, index: 0)
        renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
        renderEncoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: totalParticleCount)
        if !driftVertices.isEmpty, let driftPipeline = driftPipelineState, let driftBuffer = slot.driftBuffer {
            renderEncoder.setRenderPipelineState(driftPipeline)
            renderEncoder.setVertexBuffer(driftBuffer, offset: 0, index: 0)
            renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: driftVertices.count)
        }
        renderEncoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { _ in slot.available.signal() }
        nextFrameSlot = (nextFrameSlot + 1) % frameSlots.count
        submitted = true
        commandBuffer.commit()
    }
}
