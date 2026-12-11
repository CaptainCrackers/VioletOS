import AppKit
import Darwin
import Foundation
import Metal
import QuartzCore

enum EmulatorFramebufferConstants {
    static let width = 720
    static let height = 1600
    static let pitch = width * 4
    static let frameByteCount = pitch * height
    static let tailOffset = frameByteCount
    static let tailByteCount = 20
    static let dirtyMagic: UInt32 = 0x5452_4944 // "DIRT"
    static let frameOffset: off_t = 0x7945_0000 - 0x4000_0000
    static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    static func mappedLength(pageSize: Int = Int(vm_page_size)) -> Int {
        let safePageSize = max(4096, pageSize)
        let raw = frameByteCount + 4096
        return ((raw + safePageSize - 1) / safePageSize) * safePageSize
    }

    static func aspectFitViewport(drawableWidth: Int, drawableHeight: Int) -> MTLViewport {
        let dw = Double(max(1, drawableWidth))
        let dh = Double(max(1, drawableHeight))
        let srcAspect = Double(width) / Double(height)
        let dstAspect = dw / dh
        let vx: Double
        let vy: Double
        let vw: Double
        let vh: Double
        if dstAspect > srcAspect {
            vh = dh
            vw = dh * srcAspect
            vx = (dw - vw) * 0.5
            vy = 0
        } else {
            vw = dw
            vh = dw / srcAspect
            vx = 0
            vy = (dh - vh) * 0.5
        }
        return MTLViewport(originX: vx, originY: vy, width: vw, height: vh, znear: 0, zfar: 1)
    }
}

enum EmulatorRendererTier: String, Equatable {
    case metalZeroCopy = "zero-copy"
    case metalStaged = "staged"
    case legacyCGImage = "legacy"

    static func configuredDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        hasMetalDevice: Bool
    ) -> EmulatorRendererTier {
        switch environment["VIOLET_EMULATOR_RENDERER"]?.lowercased() {
        case "legacy":
            return .legacyCGImage
        case "staged":
            return hasMetalDevice ? .metalStaged : .legacyCGImage
        default:
            return hasMetalDevice ? .metalZeroCopy : .legacyCGImage
        }
    }
}

struct FrameUploadPlan: Equatable {
    enum Reason: Equatable {
        case dirtyRange
        case forcedFull
        case classicTimer
    }

    let y0: Int
    let y1: Int
    let reason: Reason
    let seq: UInt32
    let hasDirtyMagic: Bool
    let shouldRunTailCheck: Bool
}

enum FrameTickAction: Equatable {
    case idle
    case tailCheckOnly
    case upload(FrameUploadPlan)
}

/// Single-consumer dirty-record state machine (owned solely by the render thread or unit tests).
struct FrameDirtyConsumer {
    private(set) var lastSeq: UInt32?
    private(set) var lastFullAt: Date = .distantPast
    private(set) var lastTailCheckAt: Date = .distantPast
    private(set) var hasDoneInitialUpload = false

    mutating func reset() {
        lastSeq = nil
        lastFullAt = .distantPast
        lastTailCheckAt = .distantPast
        hasDoneInitialUpload = false
    }

    mutating func nextTick(
        tail: UnsafeMutablePointer<UInt32>,
        now: Date,
        forceFull: Bool,
        supportsTailCheck: Bool
    ) -> FrameTickAction {
        let seq = violet_atomic_load_acquire_u32(tail.advanced(by: 3))
        let magic = violet_atomic_load_relaxed_u32(tail)
        let hasDirtyMagic = (magic == EmulatorFramebufferConstants.dirtyMagic)
        let tailCheckDue = supportsTailCheck && (!hasDoneInitialUpload || now.timeIntervalSince(lastTailCheckAt) >= 0.5)

        if hasDirtyMagic {
            if seq != lastSeq {
                // Load y0/y1 relaxed, then publish seen=seq with release strictly AFTER those loads.
                let y0Raw = Int(violet_atomic_load_relaxed_u32(tail.advanced(by: 1)))
                let y1Raw = Int(violet_atomic_load_relaxed_u32(tail.advanced(by: 2)))
                violet_atomic_store_release_u32(tail.advanced(by: 4), seq)
                lastSeq = seq

                let clampedY0 = max(0, min(EmulatorFramebufferConstants.height, y0Raw))
                let clampedY1 = max(0, min(EmulatorFramebufferConstants.height, y1Raw))
                let useFull = forceFull || !hasDoneInitialUpload || clampedY0 >= clampedY1
                let y0 = useFull ? 0 : clampedY0
                let y1 = useFull ? EmulatorFramebufferConstants.height : clampedY1
                if useFull { lastFullAt = now }
                hasDoneInitialUpload = true
                if tailCheckDue { lastTailCheckAt = now }
                return .upload(FrameUploadPlan(
                    y0: y0,
                    y1: y1,
                    reason: useFull ? .forcedFull : .dirtyRange,
                    seq: seq,
                    hasDirtyMagic: true,
                    shouldRunTailCheck: tailCheckDue
                ))
            }

            if forceFull || !hasDoneInitialUpload {
                lastFullAt = now
                hasDoneInitialUpload = true
                if tailCheckDue { lastTailCheckAt = now }
                return .upload(FrameUploadPlan(
                    y0: 0,
                    y1: EmulatorFramebufferConstants.height,
                    reason: .forcedFull,
                    seq: seq,
                    hasDirtyMagic: true,
                    shouldRunTailCheck: tailCheckDue
                ))
            }

            if tailCheckDue {
                lastTailCheckAt = now
                return .tailCheckOnly
            }
            return .idle
        }

        // Classic boot before DIRT magic exists: rate-limit full uploads to 0.5 s.
        if forceFull || !hasDoneInitialUpload || now.timeIntervalSince(lastFullAt) >= 0.5 {
            lastFullAt = now
            hasDoneInitialUpload = true
            if tailCheckDue { lastTailCheckAt = now }
            return .upload(FrameUploadPlan(
                y0: 0,
                y1: EmulatorFramebufferConstants.height,
                reason: forceFull ? .forcedFull : .classicTimer,
                seq: seq,
                hasDirtyMagic: false,
                shouldRunTailCheck: tailCheckDue
            ))
        }
        return .idle
    }
}

enum TailValidationOutcome: Equatable {
    case ok
    case rebuildSource
    case demoteToStaged
}

struct TailValidationState {
    private(set) var hasValidatedStartup = false
    private(set) var staleCount = 0
    private(set) var hasRebuiltOnce = false

    mutating func resetForNewGeneration() {
        hasValidatedStartup = false
        staleCount = 0
        hasRebuiltOnce = false
    }

    mutating func resetForRebuiltSource() {
        hasValidatedStartup = false
        staleCount = 0
    }

    mutating func record(isStartup: Bool, mismatch: Bool) -> TailValidationOutcome {
        if !mismatch {
            hasValidatedStartup = true
            staleCount = 0
            return .ok
        }
        if isStartup || hasRebuiltOnce {
            return .demoteToStaged
        }
        staleCount += 1
        if staleCount >= 2 {
            hasRebuiltOnce = true
            staleCount = 0
            return .rebuildSource
        }
        return .ok
    }
}

enum GpuErrorOutcome: Equatable {
    case retryFullUpload
    case rebuildDevice
    case demoteToLegacy
}

struct GpuErrorState {
    private(set) var consecutiveErrors = 0
    private(set) var hasRebuiltOnce = false

    mutating func resetForNewGeneration() {
        consecutiveErrors = 0
        hasRebuiltOnce = false
    }

    mutating func recordCompleted() {
        consecutiveErrors = 0
    }

    mutating func recordError() -> GpuErrorOutcome {
        consecutiveErrors += 1
        if consecutiveErrors >= 3 {
            consecutiveErrors = 0
            if !hasRebuiltOnce {
                hasRebuiltOnce = true
                return .rebuildDevice
            }
            return .demoteToLegacy
        }
        return .retryFullUpload
    }
}

struct InFlightDrawableTracker {
    static let maxInFlight = 3
    static let staleAgeNs: UInt64 = 250_000_000

    private(set) var entries: [(id: UInt64, issuedNs: UInt64)] = []

    mutating func prune(nowNs: UInt64) {
        entries.removeAll { nowNs &- $0.issuedNs > Self.staleAgeNs }
    }

    mutating func canAcquire(isVisible: Bool, nowNs: UInt64) -> Bool {
        prune(nowNs: nowNs)
        return isVisible && entries.count < Self.maxInFlight
    }

    mutating func add(id: UInt64, nowNs: UInt64) {
        entries.append((id: id, issuedNs: nowNs))
    }

    mutating func remove(id: UInt64) {
        entries.removeAll { $0.id == id }
    }
}

struct FrameSourceKey: Equatable {
    let generation: Int
    let ramPath: String
    let inode: UInt64
    let deviceRegistryID: UInt64
}

/// Owns the guest RAM framebuffer mapping and optional Metal zero-copy / staged buffer.
final class FrameSource {
    let key: FrameSourceKey
    let tier: EmulatorRendererTier
    let mappedPtr: UnsafeMutableRawPointer
    let mapLength: Int
    let noCopyBuffer: MTLBuffer?
    let stagedBuffer: MTLBuffer?
    private let ownsRawMunmap: Bool

    var activeBuffer: MTLBuffer? { noCopyBuffer ?? stagedBuffer }
    var tailPtr: UnsafeMutablePointer<UInt32> {
        mappedPtr.advanced(by: EmulatorFramebufferConstants.tailOffset).assumingMemoryBound(to: UInt32.self)
    }

    private init(
        key: FrameSourceKey,
        tier: EmulatorRendererTier,
        mappedPtr: UnsafeMutableRawPointer,
        mapLength: Int,
        noCopyBuffer: MTLBuffer?,
        stagedBuffer: MTLBuffer?,
        ownsRawMunmap: Bool
    ) {
        self.key = key
        self.tier = tier
        self.mappedPtr = mappedPtr
        self.mapLength = mapLength
        self.noCopyBuffer = noCopyBuffer
        self.stagedBuffer = stagedBuffer
        self.ownsRawMunmap = ownsRawMunmap
    }

    deinit {
        // Sole ownership invariant: when makeBuffer(bytesNoCopy:) succeeds, its deallocator is the only munmap caller.
        if ownsRawMunmap {
            Darwin.munmap(mappedPtr, mapLength)
        }
    }

    static func open(
        ramPath: String,
        generation: Int,
        device: MTLDevice?,
        requestedTier: EmulatorRendererTier,
        onNoCopyDealloc: (() -> Void)? = nil
    ) -> FrameSource? {
        let pageSize = Int(vm_page_size)
        guard EmulatorFramebufferConstants.frameOffset % off_t(pageSize) == 0 else { return nil }
        let mapLength = EmulatorFramebufferConstants.mappedLength(pageSize: pageSize)

        let fd = Darwin.open(ramPath, O_RDWR)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        guard st.st_size >= EmulatorFramebufferConstants.frameOffset + off_t(mapLength) else { return nil }

        let ptr = Darwin.mmap(
            nil,
            mapLength,
            PROT_READ | PROT_WRITE,
            MAP_SHARED,
            fd,
            EmulatorFramebufferConstants.frameOffset
        )
        guard let ptr, ptr != MAP_FAILED else { return nil }
        guard Int(bitPattern: ptr) % pageSize == 0 else {
            Darwin.munmap(ptr, mapLength)
            return nil
        }

        let key = FrameSourceKey(
            generation: generation,
            ramPath: ramPath,
            inode: UInt64(st.st_ino),
            deviceRegistryID: device?.registryID ?? 0
        )

        if requestedTier == .metalZeroCopy, let device {
            if let buf = device.makeBuffer(
                bytesNoCopy: ptr,
                length: mapLength,
                options: [.storageModeShared, .hazardTrackingModeUntracked],
                deallocator: { pointer, length in
                    Darwin.munmap(pointer, length)
                    onNoCopyDealloc?()
                }
            ) {
                return FrameSource(
                    key: key,
                    tier: .metalZeroCopy,
                    mappedPtr: ptr,
                    mapLength: mapLength,
                    noCopyBuffer: buf,
                    stagedBuffer: nil,
                    ownsRawMunmap: false
                )
            }
        }

        if (requestedTier == .metalZeroCopy || requestedTier == .metalStaged), let device {
            if let staged = device.makeBuffer(
                length: mapLength,
                options: [.storageModeShared, .hazardTrackingModeUntracked]
            ) {
                return FrameSource(
                    key: key,
                    tier: .metalStaged,
                    mappedPtr: ptr,
                    mapLength: mapLength,
                    noCopyBuffer: nil,
                    stagedBuffer: staged,
                    ownsRawMunmap: true
                )
            }
        }

        if requestedTier == .legacyCGImage || device == nil {
            return FrameSource(
                key: key,
                tier: .legacyCGImage,
                mappedPtr: ptr,
                mapLength: mapLength,
                noCopyBuffer: nil,
                stagedBuffer: nil,
                ownsRawMunmap: true
            )
        }

        Darwin.munmap(ptr, mapLength)
        return nil
    }

    static func statInode(ramPath: String) -> UInt64? {
        var st = stat()
        guard stat(ramPath, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
    }

    func loadSeqAcquire() -> UInt32 {
        violet_atomic_load_acquire_u32(tailPtr.advanced(by: 3))
    }

    func loadMagicRelaxed() -> UInt32 {
        violet_atomic_load_relaxed_u32(tailPtr)
    }

    func loadPixelRelaxed(wordIndex: Int) -> UInt32 {
        let words = mappedPtr.assumingMemoryBound(to: UInt32.self)
        return violet_atomic_load_relaxed_u32(words.advanced(by: wordIndex))
    }

    func stageDirtyRows(y0: Int, y1: Int) {
        guard let stagedBuffer else { return }
        let clampedY0 = max(0, min(EmulatorFramebufferConstants.height, y0))
        let clampedY1 = max(clampedY0, min(EmulatorFramebufferConstants.height, y1))
        guard clampedY1 > clampedY0 else { return }
        let byteOffset = clampedY0 * EmulatorFramebufferConstants.pitch
        let byteCount = (clampedY1 - clampedY0) * EmulatorFramebufferConstants.pitch
        memcpy(
            stagedBuffer.contents().advanced(by: byteOffset),
            mappedPtr.advanced(by: byteOffset),
            byteCount
        )
    }
}

final class EmulatorMetalResources {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VioletVSOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VioletVSOut violetEmulatorVertex(uint vid [[vertex_id]]) {
        VioletVSOut out;
        float2 pos;
        float2 uv;
        if (vid == 0) {
            pos = float2(-1.0, 1.0);
            uv = float2(0.0, 0.0);
        } else if (vid == 1) {
            pos = float2(3.0, 1.0);
            uv = float2(2.0, 0.0);
        } else {
            pos = float2(-1.0, -3.0);
            uv = float2(0.0, 2.0);
        }
        out.position = float4(pos, 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    fragment float4 violetEmulatorFragment(
        VioletVSOut in [[stage_in]],
        texture2d<float> tex [[texture(0)]],
        sampler samp [[sampler(0)]]
    ) {
        float4 c = tex.sample(samp, in.uv);
        return float4(c.rgb, 1.0);
    }
    """

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let renderPipeline: MTLRenderPipelineState
    let sampler: MTLSamplerState
    let shadowTexture: MTLTexture
    let tailCheckBuffer: MTLBuffer

    init?(device: MTLDevice) {
        guard let commandQueue = device.makeCommandQueue() else { return nil }
        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vertexFn = library.makeFunction(name: "violetEmulatorVertex"),
              let fragmentFn = library.makeFunction(name: "violetEmulatorFragment") else {
            return nil
        }

        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.vertexFunction = vertexFn
        pipeDesc.fragmentFunction = fragmentFn
        pipeDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeDesc.colorAttachments[0].isBlendingEnabled = false
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: pipeDesc) else { return nil }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: sampDesc) else { return nil }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: EmulatorFramebufferConstants.width,
            height: EmulatorFramebufferConstants.height,
            mipmapped: true
        )
        texDesc.storageMode = .private
        texDesc.usage = [.shaderRead]
        guard let shadowTexture = device.makeTexture(descriptor: texDesc) else { return nil }

        guard let tailCheckBuffer = device.makeBuffer(length: 64, options: [.storageModeShared]) else {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
        self.renderPipeline = pipeline
        self.sampler = sampler
        self.shadowTexture = shadowTexture
        self.tailCheckBuffer = tailCheckBuffer
    }

    func encodeUpload(
        into cb: MTLCommandBuffer,
        source: MTLBuffer,
        y0: Int,
        y1: Int
    ) {
        let clampedY0 = max(0, min(EmulatorFramebufferConstants.height, y0))
        let clampedY1 = max(clampedY0, min(EmulatorFramebufferConstants.height, y1))
        let rows = clampedY1 - clampedY0
        guard rows > 0 else { return }
        guard let blit = cb.makeBlitCommandEncoder() else { return }
        let offset = clampedY0 * EmulatorFramebufferConstants.pitch
        blit.copy(
            from: source,
            sourceOffset: offset,
            sourceBytesPerRow: EmulatorFramebufferConstants.pitch,
            sourceBytesPerImage: EmulatorFramebufferConstants.frameByteCount,
            sourceSize: MTLSize(width: EmulatorFramebufferConstants.width, height: rows, depth: 1),
            to: shadowTexture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: clampedY0, z: 0)
        )
        blit.generateMipmaps(for: shadowTexture)
        blit.endEncoding()
    }

    func encodeTailCheck(
        into cb: MTLCommandBuffer,
        source: MTLBuffer,
        sampleWordIndices: [Int]
    ) {
        guard let blit = cb.makeBlitCommandEncoder() else { return }
        blit.copy(
            from: source,
            sourceOffset: EmulatorFramebufferConstants.tailOffset,
            to: tailCheckBuffer,
            destinationOffset: 0,
            size: EmulatorFramebufferConstants.tailByteCount
        )
        for (idx, wordIndex) in sampleWordIndices.prefix(4).enumerated() {
            blit.copy(
                from: source,
                sourceOffset: wordIndex * MemoryLayout<UInt32>.size,
                to: tailCheckBuffer,
                destinationOffset: EmulatorFramebufferConstants.tailByteCount + idx * 4,
                size: 4
            )
        }
        blit.endEncoding()
    }

    func encodeRenderPass(
        into cb: MTLCommandBuffer,
        drawableTexture: MTLTexture,
        drawableWidth: Int,
        drawableHeight: Int
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawableTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(renderPipeline)
        encoder.setViewport(EmulatorFramebufferConstants.aspectFitViewport(
            drawableWidth: drawableWidth,
            drawableHeight: drawableHeight
        ))
        encoder.setFragmentTexture(shadowTexture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }
}

/// Coordinates Metal zero-copy / staged rendering across mounted `CAMetalLayer` views.
final class EmulatorFramebufferPipeline {
    private final class DisplayLinkProxy: NSObject {
        weak var pipeline: EmulatorFramebufferPipeline?
        let layerID: ObjectIdentifier

        init(pipeline: EmulatorFramebufferPipeline, layerID: ObjectIdentifier) {
            self.pipeline = pipeline
            self.layerID = layerID
        }

        @objc func handleDisplayLink(_ link: CADisplayLink) {
            guard let pipeline else {
                link.invalidate()
                return
            }
            pipeline.renderThreadTick(for: layerID)
        }
    }

    private final class LayerEntry {
        weak var layer: CAMetalLayer?
        weak var displayLink: CADisplayLink?
        var isVisible: Bool
        var drawableSize: CGSize
        var needsRedraw: Bool
        var syncPresentPending: Bool
        var renderInProgress: Bool
        var inFlight = InFlightDrawableTracker()

        init(layer: CAMetalLayer, isVisible: Bool, drawableSize: CGSize) {
            self.layer = layer
            self.isVisible = isVisible
            self.drawableSize = drawableSize
            self.needsRedraw = true
            self.syncPresentPending = false
            self.renderInProgress = false
        }
    }

    private struct MainSyncSnapshot {
        let resources: EmulatorMetalResources
        let frameSource: FrameSource
        let hasShadowContent: Bool
        let drawableSize: CGSize
        let token: UInt64
    }

    private let lock = NSLock()
    private var renderThread: Thread?
    private var renderCFRunLoop: CFRunLoop?
    private var renderReadySemaphore = DispatchSemaphore(value: 0)
    private var renderExitSemaphore = DispatchSemaphore(value: 0)
    private var isStoppingThread = false

    private var generation = 0
    private var ramPath: String?
    private var folderURL: URL?
    private var configuredTier: EmulatorRendererTier
    private var activeTier: EmulatorRendererTier
    private var preferredDevice: MTLDevice?

    private var resources: EmulatorMetalResources?
    private var frameSource: FrameSource?
    private var hasShadowContent = false
    private var forceFullUpload = true
    private var pendingDeviceRebuild = false
    private var pendingSourceRebuild = false
    private var tailCheckInFlight = false
    private var nextDrawableToken: UInt64 = 1
    private var lastLoggedGeneration = -1
    private var lastLoggedTier: EmulatorRendererTier?
    private var lastFrameDumpAt: Date = .distantPast

    private var dirtyConsumer = FrameDirtyConsumer()
    private var tailValidation = TailValidationState()
    private var gpuErrorState = GpuErrorState()
    private var layers: [ObjectIdentifier: LayerEntry] = [:]

    var onDemoteToLegacy: ((Int) -> Void)?

    var effectiveTier: EmulatorRendererTier {
        lock.lock()
        defer { lock.unlock() }
        return activeTier
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let dev = MTLCreateSystemDefaultDevice()
        let initialTier = EmulatorRendererTier.configuredDefault(environment: environment, hasMetalDevice: dev != nil)
        self.preferredDevice = dev
        self.configuredTier = initialTier
        self.activeTier = initialTier
        if initialTier != .legacyCGImage {
            startRenderThread()
        }
    }

    deinit {
        stopForTermination(timeoutSeconds: 0.1)
    }

    // MARK: Lifecycle

    private func startRenderThread() {
        lock.lock()
        if renderThread != nil {
            lock.unlock()
            return
        }
        isStoppingThread = false
        let ready = DispatchSemaphore(value: 0)
        let exitSem = DispatchSemaphore(value: 0)
        renderReadySemaphore = ready
        renderExitSemaphore = exitSem
        let thread = Thread { [weak self] in
            self?.runRenderLoop(readySemaphore: ready, exitSemaphore: exitSem)
        }
        thread.name = "violet.emulator.render"
        thread.qualityOfService = .userInteractive
        renderThread = thread
        lock.unlock()
        thread.start()
        ready.wait()
    }

    private func runRenderLoop(readySemaphore: DispatchSemaphore, exitSemaphore: DispatchSemaphore) {
        let port = NSMachPort()
        let nsRunLoop = RunLoop.current
        nsRunLoop.add(port, forMode: .common)
        let cfRL = CFRunLoopGetCurrent()

        lock.lock()
        renderCFRunLoop = cfRL
        lock.unlock()
        readySemaphore.signal()

        while true {
            lock.lock()
            let stopping = isStoppingThread
            lock.unlock()
            if stopping { break }
            _ = nsRunLoop.run(mode: .default, before: Date.distantFuture)
        }

        nsRunLoop.remove(port, forMode: .common)
        port.invalidate()
        lock.lock()
        renderCFRunLoop = nil
        renderThread = nil
        lock.unlock()
        exitSemaphore.signal()
    }

    private func performOnRenderThread(_ block: @escaping () -> Void) {
        lock.lock()
        let rl = renderCFRunLoop
        let stopping = isStoppingThread
        lock.unlock()
        guard let rl, !stopping else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    func stopForTermination(timeoutSeconds: Double = 0.1) {
        lock.lock()
        isStoppingThread = true
        let rl = renderCFRunLoop
        let hadThread = (renderThread != nil)
        let exitSem = renderExitSemaphore
        let links = layers.values.compactMap { $0.displayLink }
        layers.removeAll()
        frameSource = nil
        resources = nil
        hasShadowContent = false
        lock.unlock()

        for link in links {
            link.invalidate()
        }

        if let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(rl)
            }
            CFRunLoopWakeUp(rl)
        }
        if hadThread {
            _ = exitSem.wait(timeout: .now() + timeoutSeconds)
        }
    }

    func prepareForGeneration(_ gen: Int, ramPath: String?, folder: URL?) {
        lock.lock()
        let tierToUse = configuredTier
        generation = gen
        self.ramPath = ramPath
        self.folderURL = folder
        activeTier = tierToUse
        frameSource = nil
        hasShadowContent = false
        forceFullUpload = true
        pendingDeviceRebuild = false
        pendingSourceRebuild = false
        tailCheckInFlight = false
        dirtyConsumer.reset()
        tailValidation.resetForNewGeneration()
        gpuErrorState.resetForNewGeneration()
        for entry in layers.values {
            entry.needsRedraw = true
        }
        lock.unlock()

        if tierToUse != .legacyCGImage {
            startRenderThread()
            performOnRenderThread { [weak self] in
                self?.prewarmOnRenderThread(expectedGeneration: gen)
            }
        }
    }

    func updateRamPath(_ path: String, generation gen: Int) {
        lock.lock()
        guard generation == gen else {
            lock.unlock()
            return
        }
        if ramPath != path {
            ramPath = path
            frameSource = nil
            forceFullUpload = true
        }
        let tier = activeTier
        lock.unlock()

        if tier != .legacyCGImage {
            performOnRenderThread { [weak self] in
                self?.prewarmOnRenderThread(expectedGeneration: gen)
            }
        }
    }

    func resetGeneration() {
        lock.lock()
        frameSource = nil
        ramPath = nil
        folderURL = nil
        hasShadowContent = false
        forceFullUpload = true
        pendingSourceRebuild = false
        tailCheckInFlight = false
        dirtyConsumer.reset()
        tailValidation.resetForNewGeneration()
        for entry in layers.values {
            entry.needsRedraw = true
        }
        lock.unlock()
    }

    func configureMetalLayer(_ layer: CAMetalLayer, scale: CGFloat) {
        lock.lock()
        let dev = resources?.device ?? preferredDevice
        lock.unlock()
        layer.device = dev
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = EmulatorFramebufferConstants.srgbColorSpace
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.contentsGravity = .resizeAspect
        layer.presentsWithTransaction = false
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.contentsScale = max(1.0, scale)
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    // MARK: Surface attachment & main-thread sync present

    func attachSurface(layer: CAMetalLayer, isVisible: Bool, drawableSize: CGSize) {
        let id = ObjectIdentifier(layer)
        lock.lock()
        let entry = LayerEntry(layer: layer, isVisible: isVisible, drawableSize: drawableSize)
        layers[id] = entry
        lock.unlock()
    }

    func attachDisplayLink(for view: NSView, layer: CAMetalLayer, isVisible: Bool) -> CADisplayLink? {
        guard effectiveTier != .legacyCGImage else { return nil }
        let id = ObjectIdentifier(layer)
        let proxy = DisplayLinkProxy(pipeline: self, layerID: id)
        let link = view.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.isPaused = !isVisible

        lock.lock()
        layers[id]?.displayLink = link
        layers[id]?.isVisible = isVisible
        if isVisible { layers[id]?.needsRedraw = true }
        lock.unlock()

        performOnRenderThread { [weak self, weak link] in
            guard let self, let link else { return }
            self.lock.lock()
            let stillAttached = !self.isStoppingThread && self.layers[id]?.displayLink === link
            self.lock.unlock()
            if stillAttached {
                link.add(to: .current, forMode: .common)
            }
        }
        return link
    }

    func detachSurface(layer: CALayer) {
        let id = ObjectIdentifier(layer)
        lock.lock()
        let entry = layers.removeValue(forKey: id)
        lock.unlock()
        entry?.displayLink?.invalidate()
    }

    func updateVisibility(layer: CALayer, isVisible: Bool, displayLink: CADisplayLink?) {
        let id = ObjectIdentifier(layer)
        lock.lock()
        if let entry = layers[id] {
            entry.isVisible = isVisible
            if isVisible { entry.needsRedraw = true }
        }
        lock.unlock()
        displayLink?.isPaused = !isVisible
    }

    func updateDrawableSize(layer: CAMetalLayer, drawableSize: CGSize, preferredLayerDevice: MTLDevice?) {
        let id = ObjectIdentifier(layer)
        var deviceChanged = false
        lock.lock()
        if let entry = layers[id] {
            entry.drawableSize = drawableSize
            entry.needsRedraw = true
        }
        if let preferredLayerDevice, let current = preferredDevice,
           preferredLayerDevice.registryID != current.registryID {
            preferredDevice = preferredLayerDevice
            pendingDeviceRebuild = true
            deviceChanged = true
        }
        lock.unlock()

        if deviceChanged {
            performOnRenderThread { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let gen = self.generation
                self.lock.unlock()
                self.prewarmOnRenderThread(expectedGeneration: gen)
            }
        }
    }

    /// Main-thread one-off synchronous present on attach/resize inside the active CATransaction.
    func syncPresentIfReady(layer: CAMetalLayer) {
        let id = ObjectIdentifier(layer)
        let nowNs = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        guard activeTier != .legacyCGImage,
              let entry = layers[id],
              !entry.syncPresentPending,
              !entry.renderInProgress,
              entry.drawableSize.width >= 1,
              entry.drawableSize.height >= 1 else {
            if let entry = layers[id] { entry.needsRedraw = true }
            lock.unlock()
            return
        }

        guard let resources, let source = frameSource else {
            entry.needsRedraw = true
            lock.unlock()
            return
        }

        // In Tier 2 (staged), avoid 4.6 MB CPU memcpy on main if shadow hasn't been populated yet.
        if source.tier == .metalStaged && !hasShadowContent {
            entry.needsRedraw = true
            lock.unlock()
            return
        }

        guard entry.inFlight.canAcquire(isVisible: entry.isVisible, nowNs: nowNs) else {
            entry.needsRedraw = true
            lock.unlock()
            return
        }

        entry.syncPresentPending = true
        let token = nextDrawableToken
        nextDrawableToken &+= 1
        let snapshot = MainSyncSnapshot(
            resources: resources,
            frameSource: source,
            hasShadowContent: hasShadowContent,
            drawableSize: entry.drawableSize,
            token: token
        )
        lock.unlock()

        guard let drawable = layer.nextDrawable() else {
            lock.lock()
            if let entry = layers[id] {
                entry.syncPresentPending = false
                entry.needsRedraw = true
            }
            lock.unlock()
            return
        }

        lock.lock()
        guard let entry = layers[id], entry.syncPresentPending else {
            lock.unlock()
            return
        }
        entry.inFlight.add(id: snapshot.token, nowNs: nowNs)
        lock.unlock()

        drawable.addPresentedHandler { [weak self] _ in
            self?.removeInFlightToken(snapshot.token, for: id)
        }

        guard let cb = snapshot.resources.commandQueue.makeCommandBuffer() else {
            removeInFlightToken(snapshot.token, for: id)
            lock.lock()
            if let entry = layers[id] {
                entry.syncPresentPending = false
                entry.needsRedraw = true
            }
            lock.unlock()
            return
        }

        let capturedSource = snapshot.frameSource
        let capturedGen = capturedSource.key.generation
        cb.addCompletedHandler { [weak self, capturedSource] completedCB in
            let _ = capturedSource
            if completedCB.status != .completed {
                self?.removeInFlightToken(snapshot.token, for: id)
                self?.handleCommandBufferError(generation: capturedGen)
            } else {
                self?.handleCommandBufferCompleted(generation: capturedGen)
            }
        }

        if snapshot.frameSource.tier == .metalZeroCopy, let noCopy = snapshot.frameSource.noCopyBuffer {
            snapshot.resources.encodeUpload(
                into: cb,
                source: noCopy,
                y0: 0,
                y1: EmulatorFramebufferConstants.height
            )
            lock.lock()
            hasShadowContent = true
            lock.unlock()
        }

        snapshot.resources.encodeRenderPass(
            into: cb,
            drawableTexture: drawable.texture,
            drawableWidth: Int(snapshot.drawableSize.width),
            drawableHeight: Int(snapshot.drawableSize.height)
        )
        cb.commit()
        cb.waitUntilScheduled()

        layer.presentsWithTransaction = true
        drawable.present()
        layer.presentsWithTransaction = false

        lock.lock()
        if let entry = layers[id] {
            entry.syncPresentPending = false
            // Keep needsRedraw = true so the render thread guarantees a normal off-main present
            // even if a transaction-bound attach/layout present is dropped by Core Animation.
            entry.needsRedraw = true
        }
        lock.unlock()
    }

    // MARK: Render thread execution

    private func prewarmOnRenderThread(expectedGeneration: Int) {
        lock.lock()
        guard generation == expectedGeneration, activeTier != .legacyCGImage, !isStoppingThread else {
            lock.unlock()
            return
        }
        let needDeviceRebuild = pendingDeviceRebuild || resources == nil
        let targetDevice = preferredDevice ?? MTLCreateSystemDefaultDevice()
        let currentRamPath = resolvedRamPathLocked()
        lock.unlock()

        if needDeviceRebuild {
            guard let dev = targetDevice, let built = EmulatorMetalResources(device: dev) else {
                demoteToLegacy(generation: expectedGeneration, reason: "MTLDevice/pipeline creation failed")
                return
            }
            lock.lock()
            guard generation == expectedGeneration else {
                lock.unlock()
                return
            }
            resources = built
            preferredDevice = dev
            pendingDeviceRebuild = false
            frameSource = nil
            hasShadowContent = false
            forceFullUpload = true
            for entry in layers.values { entry.needsRedraw = true }
            lock.unlock()

            let mainLayers: [CAMetalLayer] = {
                lock.lock()
                defer { lock.unlock() }
                return layers.values.compactMap { $0.layer }
            }()
            if !mainLayers.isEmpty {
                DispatchQueue.main.async {
                    for l in mainLayers { l.device = dev }
                }
            }
        }

        if let currentRamPath {
            _ = ensureFrameSourceOnRenderThread(ramPath: currentRamPath, generation: expectedGeneration)
        }
    }

    private func resolvedRamPathLocked() -> String? {
        if let ramPath, !ramPath.isEmpty { return ramPath }
        if let folderURL,
           let reported = try? String(contentsOf: folderURL.appendingPathComponent("ram-path"), encoding: .utf8) {
            let trimmed = reported.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                ramPath = trimmed
                return trimmed
            }
        }
        return nil
    }

    private func ensureFrameSourceOnRenderThread(ramPath: String, generation: Int) -> (EmulatorMetalResources, FrameSource)? {
        lock.lock()
        guard self.generation == generation, activeTier != .legacyCGImage else {
            lock.unlock()
            return nil
        }
        var currentResources = resources
        let targetDevice = preferredDevice ?? MTLCreateSystemDefaultDevice()
        let needDeviceRebuild = pendingDeviceRebuild || currentResources == nil
        let existingSource = frameSource
        let forceSourceRebuild = pendingSourceRebuild
        let requestedTier = activeTier
        lock.unlock()

        if needDeviceRebuild {
            guard let dev = targetDevice, let built = EmulatorMetalResources(device: dev) else {
                demoteToLegacy(generation: generation, reason: "MTLDevice/pipeline creation failed")
                return nil
            }
            currentResources = built
            lock.lock()
            guard self.generation == generation else {
                lock.unlock()
                return nil
            }
            resources = built
            preferredDevice = dev
            pendingDeviceRebuild = false
            frameSource = nil
            hasShadowContent = false
            forceFullUpload = true
            lock.unlock()
        }

        guard let res = currentResources else { return nil }

        let currentInode = FrameSource.statInode(ramPath: ramPath)
        let matchesExisting = existingSource.map {
            !forceSourceRebuild
                && $0.key.generation == generation
                && $0.key.ramPath == ramPath
                && (currentInode == nil || $0.key.inode == currentInode)
                && $0.key.deviceRegistryID == res.device.registryID
                && ($0.tier == requestedTier || (requestedTier == .metalZeroCopy && $0.tier == .metalStaged))
        } ?? false

        if matchesExisting, let existingSource {
            return (res, existingSource)
        }

        guard let opened = FrameSource.open(
            ramPath: ramPath,
            generation: generation,
            device: res.device,
            requestedTier: requestedTier
        ) else {
            return nil
        }

        lock.lock()
        guard self.generation == generation else {
            lock.unlock()
            return nil
        }
        if opened.tier != requestedTier && activeTier == .metalZeroCopy && opened.tier == .metalStaged {
            activeTier = .metalStaged
        }
        frameSource = opened
        pendingSourceRebuild = false
        forceFullUpload = true
        dirtyConsumer.reset()
        for entry in layers.values { entry.needsRedraw = true }
        let shouldLog = (lastLoggedGeneration != generation || lastLoggedTier != opened.tier)
        if shouldLog {
            lastLoggedGeneration = generation
            lastLoggedTier = opened.tier
        }
        lock.unlock()

        if shouldLog {
            NSLog("Violet emulator renderer: tier=%@ (gen=%d)", opened.tier.rawValue, generation)
        }
        return (res, opened)
    }

    private func renderThreadTick(for layerID: ObjectIdentifier) {
        lock.lock()
        guard !isStoppingThread, activeTier != .legacyCGImage else {
            lock.unlock()
            return
        }
        let gen = generation
        let path = resolvedRamPathLocked()
        lock.unlock()

        guard let path, let (res, source) = ensureFrameSourceOnRenderThread(ramPath: path, generation: gen) else {
            return
        }

        let now = Date()
        lock.lock()
        let needFull = forceFullUpload
        forceFullUpload = false
        let supportsTailCheck = (source.tier == .metalZeroCopy && !tailCheckInFlight)
        let action = dirtyConsumer.nextTick(
            tail: source.tailPtr,
            now: now,
            forceFull: needFull,
            supportsTailCheck: supportsTailCheck
        )
        lock.unlock()

        var uploadedPlan: FrameUploadPlan?
        switch action {
        case .idle:
            break
        case .tailCheckOnly:
            encodeAndCommitTailCheckOnly(resources: res, source: source)
        case .upload(let plan):
            uploadedPlan = plan
            if source.tier == .metalStaged {
                source.stageDirtyRows(y0: plan.y0, y1: plan.y1)
            }
            maybeDumpFrameForEnv(source: source, now: now)
        }

        if uploadedPlan != nil {
            lock.lock()
            for entry in layers.values {
                entry.needsRedraw = true
            }
            lock.unlock()
        }

        // Check whether the firing layer needs to draw and passes the HIGH-A gate.
        let nowNs = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard let entry = layers[layerID],
              let metalLayer = entry.layer,
              !entry.syncPresentPending,
              entry.needsRedraw,
              entry.drawableSize.width >= 1,
              entry.drawableSize.height >= 1,
              entry.inFlight.canAcquire(isVisible: entry.isVisible, nowNs: nowNs) else {
            lock.unlock()
            // Still commit the upload (and/or tail check) if pixels changed so shadow & tail[4] stay current.
            if let plan = uploadedPlan {
                commitUploadOnly(resources: res, source: source, plan: plan)
            }
            return
        }

        entry.renderInProgress = true
        let drawableSize = entry.drawableSize
        let token = nextDrawableToken
        nextDrawableToken &+= 1
        lock.unlock()

        guard let drawable = metalLayer.nextDrawable() else {
            lock.lock()
            if let entry = layers[layerID] {
                entry.renderInProgress = false
            }
            lock.unlock()
            if let plan = uploadedPlan {
                commitUploadOnly(resources: res, source: source, plan: plan)
            }
            return
        }

        lock.lock()
        guard let entry = layers[layerID], !entry.syncPresentPending else {
            if let entry = layers[layerID] {
                entry.renderInProgress = false
            }
            lock.unlock()
            if let plan = uploadedPlan {
                commitUploadOnly(resources: res, source: source, plan: plan)
            }
            return
        }
        entry.inFlight.add(id: token, nowNs: nowNs)
        entry.needsRedraw = false
        lock.unlock()

        drawable.addPresentedHandler { [weak self] _ in
            self?.removeInFlightToken(token, for: layerID)
        }

        guard let cb = res.commandQueue.makeCommandBuffer() else {
            removeInFlightToken(token, for: layerID)
            lock.lock()
            if let entry = layers[layerID] {
                entry.renderInProgress = false
                entry.needsRedraw = true
            }
            lock.unlock()
            return
        }

        if let plan = uploadedPlan, let activeBuffer = source.activeBuffer {
            res.encodeUpload(into: cb, source: activeBuffer, y0: plan.y0, y1: plan.y1)
            lock.lock()
            hasShadowContent = true
            lock.unlock()
            if plan.shouldRunTailCheck, source.tier == .metalZeroCopy {
                attachTailCheck(to: cb, resources: res, source: source)
            }
        }

        res.encodeRenderPass(
            into: cb,
            drawableTexture: drawable.texture,
            drawableWidth: Int(drawableSize.width),
            drawableHeight: Int(drawableSize.height)
        )

        cb.addCompletedHandler { [weak self, source] completedCB in
            let _ = source
            if completedCB.status != .completed {
                self?.removeInFlightToken(token, for: layerID)
                self?.handleCommandBufferError(generation: source.key.generation)
            } else {
                self?.handleCommandBufferCompleted(generation: source.key.generation)
            }
        }

        cb.present(drawable)
        cb.commit()

        lock.lock()
        layers[layerID]?.renderInProgress = false
        lock.unlock()
    }

    private func commitUploadOnly(
        resources: EmulatorMetalResources,
        source: FrameSource,
        plan: FrameUploadPlan
    ) {
        guard let activeBuffer = source.activeBuffer,
              let cb = resources.commandQueue.makeCommandBuffer() else { return }
        resources.encodeUpload(into: cb, source: activeBuffer, y0: plan.y0, y1: plan.y1)
        lock.lock()
        hasShadowContent = true
        lock.unlock()
        if plan.shouldRunTailCheck, source.tier == .metalZeroCopy {
            attachTailCheck(to: cb, resources: resources, source: source)
        }
        cb.addCompletedHandler { [weak self, source] completedCB in
            let _ = source
            if completedCB.status != .completed {
                self?.handleCommandBufferError(generation: source.key.generation)
            } else {
                self?.handleCommandBufferCompleted(generation: source.key.generation)
            }
        }
        cb.commit()
    }

    private func encodeAndCommitTailCheckOnly(
        resources: EmulatorMetalResources,
        source: FrameSource
    ) {
        guard let cb = resources.commandQueue.makeCommandBuffer() else { return }
        attachTailCheck(to: cb, resources: resources, source: source)
        cb.addCompletedHandler { [weak self, source] completedCB in
            let _ = source
            if completedCB.status != .completed {
                self?.handleCommandBufferError(generation: source.key.generation)
            } else {
                self?.handleCommandBufferCompleted(generation: source.key.generation)
            }
        }
        cb.commit()
    }

    private func attachTailCheck(
        to cb: MTLCommandBuffer,
        resources: EmulatorMetalResources,
        source: FrameSource
    ) {
        guard let noCopy = source.noCopyBuffer else { return }
        lock.lock()
        if tailCheckInFlight {
            lock.unlock()
            return
        }
        tailCheckInFlight = true
        let isStartup = !tailValidation.hasValidatedStartup
        lock.unlock()

        let cpuMagicBefore = source.loadMagicRelaxed()
        let cpuSeqBefore = source.loadSeqAcquire()
        let hasDirtyMagic = (cpuMagicBefore == EmulatorFramebufferConstants.dirtyMagic)
        let sampleIndices = hasDirtyMagic ? [] : [0, 400 * 720, 800 * 720, 1200 * 720]
        let cpuSamplesBefore = sampleIndices.map { source.loadPixelRelaxed(wordIndex: $0) }

        resources.encodeTailCheck(into: cb, source: noCopy, sampleWordIndices: sampleIndices)
        let tailBuf = resources.tailCheckBuffer

        cb.addCompletedHandler { [weak self, source, tailBuf] completedCB in
            guard let self else { return }
            self.lock.lock()
            self.tailCheckInFlight = false
            self.lock.unlock()

            guard completedCB.status == .completed else { return }
            let gpuTail = tailBuf.contents().assumingMemoryBound(to: UInt32.self)
            let gpuMagic = gpuTail[0]
            let gpuSeq = gpuTail[3]
            let gpuSamples = (0..<sampleIndices.count).map { gpuTail[5 + $0] }

            let cpuSeqAfter = source.loadSeqAcquire()
            let cpuMagicAfter = source.loadMagicRelaxed()
            guard cpuSeqBefore == cpuSeqAfter && cpuMagicBefore == cpuMagicAfter else { return }

            let mismatch: Bool
            if hasDirtyMagic {
                mismatch = (gpuMagic != cpuMagicBefore || gpuSeq != cpuSeqBefore)
            } else {
                let cpuSamplesAfter = sampleIndices.map { source.loadPixelRelaxed(wordIndex: $0) }
                mismatch = zip(gpuSamples, zip(cpuSamplesBefore, cpuSamplesAfter)).contains { gpu, cpu in
                    cpu.0 == cpu.1 && gpu != cpu.0
                }
            }

            self.handleTailValidationResult(sourceKey: source.key, isStartup: isStartup, mismatch: mismatch)
        }
    }

    private func handleTailValidationResult(sourceKey: FrameSourceKey, isStartup: Bool, mismatch: Bool) {
        lock.lock()
        guard frameSource?.key == sourceKey, generation == sourceKey.generation else {
            lock.unlock()
            return
        }
        let outcome = tailValidation.record(isStartup: isStartup, mismatch: mismatch)
        switch outcome {
        case .ok:
            break
        case .rebuildSource:
            NSLog("Violet emulator: zero-copy tail self-check detected stale pages; rebuilding FrameSource")
            pendingSourceRebuild = true
            forceFullUpload = true
            tailValidation.resetForRebuiltSource()
            for entry in layers.values { entry.needsRedraw = true }
        case .demoteToStaged:
            NSLog("Violet emulator: zero-copy tail check failed (startup=%d); demoting generation to staged Metal", isStartup ? 1 : 0)
            activeTier = .metalStaged
            frameSource = nil
            pendingSourceRebuild = true
            forceFullUpload = true
            for entry in layers.values { entry.needsRedraw = true }
        }
        lock.unlock()
    }

    private func handleCommandBufferCompleted(generation gen: Int) {
        lock.lock()
        if generation == gen {
            gpuErrorState.recordCompleted()
        }
        lock.unlock()
    }

    private func handleCommandBufferError(generation gen: Int) {
        lock.lock()
        guard generation == gen, activeTier != .legacyCGImage else {
            lock.unlock()
            return
        }
        let outcome = gpuErrorState.recordError()
        forceFullUpload = true
        for entry in layers.values { entry.needsRedraw = true }
        switch outcome {
        case .retryFullUpload:
            lock.unlock()
        case .rebuildDevice:
            NSLog("Violet emulator: 3 consecutive GPU errors; rebuilding Metal resources")
            pendingDeviceRebuild = true
            lock.unlock()
            performOnRenderThread { [weak self] in
                self?.prewarmOnRenderThread(expectedGeneration: gen)
            }
        case .demoteToLegacy:
            lock.unlock()
            demoteToLegacy(generation: gen, reason: "persistent GPU errors after device rebuild")
        }
    }

    private func demoteToLegacy(generation gen: Int, reason: String) {
        lock.lock()
        guard generation == gen, activeTier != .legacyCGImage else {
            lock.unlock()
            return
        }
        activeTier = .legacyCGImage
        frameSource = nil
        hasShadowContent = false
        let links = layers.values.compactMap { $0.displayLink }
        let callback = onDemoteToLegacy
        lock.unlock()

        for link in links {
            link.invalidate()
        }
        NSLog("Violet emulator: demoting to legacy CGImage renderer (%@)", reason)
        DispatchQueue.main.async {
            callback?(gen)
        }
    }

    private func removeInFlightToken(_ token: UInt64, for layerID: ObjectIdentifier) {
        lock.lock()
        layers[layerID]?.inFlight.remove(id: token)
        lock.unlock()
    }

    private static let frameDumpEnvPath: String? = {
        guard let raw = ProcessInfo.processInfo.environment["VIOLET_EMULATOR_FRAME"], !raw.isEmpty else { return nil }
        return raw
    }()

    private func maybeDumpFrameForEnv(source: FrameSource, now: Date) {
        guard let out = Self.frameDumpEnvPath else { return }
        lock.lock()
        let elapsed = now.timeIntervalSince(lastFrameDumpAt)
        if elapsed <= 3.0 {
            lock.unlock()
            return
        }
        lastFrameDumpAt = now
        lock.unlock()

        let data = Data(bytes: source.mappedPtr, count: EmulatorFramebufferConstants.frameByteCount)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: EmulatorFramebufferConstants.width,
                height: EmulatorFramebufferConstants.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: EmulatorFramebufferConstants.pitch,
                space: EmulatorFramebufferConstants.srgbColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    }
}
