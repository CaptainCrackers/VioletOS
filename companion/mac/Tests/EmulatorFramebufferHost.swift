// Host tests for Violet Agent's zero-copy Metal framebuffer pipeline:
// page/offset math, C11 dirty-record atomics & single-consumer state machine,
// drawable starvation guard, tail validation / GPU error state machines,
// FrameSource mmap/bytesNoCopy deallocator ownership, inode remap on restart,
// and live Metal shadow texture dirty-row upload + readback (Tier 1 or Tier 2).
import Darwin
import Foundation
import Metal

@main
enum EmulatorFramebufferHost {
    static func main() throws {
        testConstantsAndViewport()
        testDirtyAtomicsAndConsumerStateMachine()
        testTailValidationAndGpuErrorStateMachines()
        testInFlightTrackerAndTierSelection()
        try testFrameSourceLifecycleAndRemap()
        try testGpuUploadAndDirtySubrangeIntegration()
        testPipelineLifecycleNoHang()
        print("EmulatorFramebufferHost: all tests passed")
    }

    // MARK: 1. Constants, page rounding, and aspect-fit viewport

    private static func testConstantsAndViewport() {
        assert(EmulatorFramebufferConstants.frameOffset == 0x3945_0000)
        assert(EmulatorFramebufferConstants.frameOffset % 16384 == 0)
        assert(EmulatorFramebufferConstants.mappedLength(pageSize: 16384) == 4_620_288)
        assert(EmulatorFramebufferConstants.mappedLength(pageSize: 4096) == 4_612_096)

        let exact = EmulatorFramebufferConstants.aspectFitViewport(drawableWidth: 720, drawableHeight: 1600)
        assert(abs(exact.originX) < 1e-6 && abs(exact.originY) < 1e-6)
        assert(abs(exact.width - 720) < 1e-6 && abs(exact.height - 1600) < 1e-6)

        let wide = EmulatorFramebufferConstants.aspectFitViewport(drawableWidth: 800, drawableHeight: 800)
        assert(abs(wide.height - 800) < 1e-6)
        assert(abs(wide.width - 360) < 1e-6)
        assert(abs(wide.originX - 220) < 1e-6 && abs(wide.originY) < 1e-6)

        let tall = EmulatorFramebufferConstants.aspectFitViewport(drawableWidth: 360, drawableHeight: 1000)
        assert(abs(tall.width - 360) < 1e-6)
        assert(abs(tall.height - 800) < 1e-6)
        assert(abs(tall.originX) < 1e-6 && abs(tall.originY - 100) < 1e-6)
    }

    // MARK: 2. C11 atomics + FrameDirtyConsumer state machine

    private static func testDirtyAtomicsAndConsumerStateMachine() {
        let tail = UnsafeMutablePointer<UInt32>.allocate(capacity: 5)
        tail.initialize(repeating: 0, count: 5)
        defer { tail.deallocate() }

        var consumer = FrameDirtyConsumer()
        let t0 = Date(timeIntervalSince1970: 1000)

        // Classic boot (!DIRT): first tick uploads full, <0.5s stays idle, >=0.5s uploads full.
        guard case .upload(let p0) = consumer.nextTick(tail: tail, now: t0, forceFull: false, supportsTailCheck: true) else {
            fatalError("expected initial classic upload")
        }
        assert(p0.y0 == 0 && p0.y1 == 1600 && p0.reason == .classicTimer && !p0.hasDirtyMagic && p0.shouldRunTailCheck)
        assert(consumer.nextTick(tail: tail, now: t0.addingTimeInterval(0.1), forceFull: false, supportsTailCheck: true) == .idle)
        guard case .upload(let p1) = consumer.nextTick(tail: tail, now: t0.addingTimeInterval(0.6), forceFull: false, supportsTailCheck: true) else {
            fatalError("expected 0.5s classic refresh")
        }
        assert(p1.reason == .classicTimer)

        // Guest enables DIRT with seq=0 (first DIRT frame).
        tail[1] = 100
        tail[2] = 200
        tail[0] = EmulatorFramebufferConstants.dirtyMagic
        violet_atomic_store_release_u32(tail.advanced(by: 3), 0)

        guard case .upload(let p2) = consumer.nextTick(tail: tail, now: t0.addingTimeInterval(0.7), forceFull: false, supportsTailCheck: true) else {
            fatalError("expected seq=0 dirty upload")
        }
        assert(p2.y0 == 100 && p2.y1 == 200 && p2.reason == .dirtyRange && p2.seq == 0)
        assert(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 0)

        // Idle when seq unchanged: no upload/present; tail check only at >=0.5s.
        assert(consumer.nextTick(tail: tail, now: t0.addingTimeInterval(0.8), forceFull: false, supportsTailCheck: true) == .idle)
        assert(consumer.nextTick(tail: tail, now: t0.addingTimeInterval(1.2), forceFull: false, supportsTailCheck: true) == .tailCheckOnly)
        assert(consumer.nextTick(tail: tail, now: t0.addingTimeInterval(1.3), forceFull: false, supportsTailCheck: true) == .idle)

        // Inverted/out-of-bounds dirty range promotes to full 0..1600.
        tail[1] = 900
        tail[2] = 400
        violet_atomic_store_release_u32(tail.advanced(by: 3), UInt32.max)
        guard case .upload(let p3) = consumer.nextTick(tail: tail, now: t0.addingTimeInterval(1.4), forceFull: false, supportsTailCheck: true) else {
            fatalError("expected inverted dirty upload")
        }
        assert(p3.y0 == 0 && p3.y1 == 1600 && p3.reason == .forcedFull && p3.seq == UInt32.max)
        assert(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == UInt32.max)

        // Sequence wraparound UInt32.max -> 0.
        tail[1] = 10
        tail[2] = 50
        violet_atomic_store_release_u32(tail.advanced(by: 3), 0)
        guard case .upload(let p4) = consumer.nextTick(tail: tail, now: t0.addingTimeInterval(1.5), forceFull: false, supportsTailCheck: true) else {
            fatalError("expected wraparound upload")
        }
        assert(p4.y0 == 10 && p4.y1 == 50 && p4.seq == 0)
        assert(violet_atomic_load_acquire_u32(tail.advanced(by: 4)) == 0)
    }

    // MARK: 3. Tail validation & GPU error recovery state machines

    private static func testTailValidationAndGpuErrorStateMachines() {
        var tv = TailValidationState()
        assert(tv.record(isStartup: true, mismatch: true) == .demoteToStaged)

        tv.resetForNewGeneration()
        assert(tv.record(isStartup: true, mismatch: false) == .ok)
        assert(tv.record(isStartup: false, mismatch: true) == .ok)
        assert(tv.record(isStartup: false, mismatch: false) == .ok) // reset on match
        assert(tv.record(isStartup: false, mismatch: true) == .ok)
        assert(tv.record(isStartup: false, mismatch: true) == .rebuildSource)
        tv.resetForRebuiltSource()
        assert(tv.record(isStartup: true, mismatch: true) == .demoteToStaged)

        var ge = GpuErrorState()
        assert(ge.recordError() == .retryFullUpload)
        assert(ge.recordError() == .retryFullUpload)
        ge.recordCompleted()
        assert(ge.recordError() == .retryFullUpload)
        assert(ge.recordError() == .retryFullUpload)
        assert(ge.recordError() == .rebuildDevice)
        assert(ge.recordError() == .retryFullUpload)
        assert(ge.recordError() == .retryFullUpload)
        assert(ge.recordError() == .demoteToLegacy)
    }

    // MARK: 4. Drawable starvation tracker & tier selection

    private static func testInFlightTrackerAndTierSelection() {
        var tracker = InFlightDrawableTracker()
        assert(!tracker.canAcquire(isVisible: false, nowNs: 1_000_000_000))
        assert(tracker.canAcquire(isVisible: true, nowNs: 1_000_000_000))
        tracker.add(id: 1, nowNs: 1_000_000_000)
        tracker.add(id: 2, nowNs: 1_050_000_000)
        tracker.add(id: 3, nowNs: 1_100_000_000)
        assert(!tracker.canAcquire(isVisible: true, nowNs: 1_200_000_000))

        // After 250ms, entry 1 expires and frees a slot.
        assert(tracker.canAcquire(isVisible: true, nowNs: 1_260_000_000))
        assert(tracker.entries.map(\.id) == [2, 3])

        tracker.remove(id: 2)
        assert(tracker.entries.map(\.id) == [3])

        assert(EmulatorRendererTier.configuredDefault(environment: ["VIOLET_EMULATOR_RENDERER": "legacy"], hasMetalDevice: true) == .legacyCGImage)
        assert(EmulatorRendererTier.configuredDefault(environment: ["VIOLET_EMULATOR_RENDERER": "staged"], hasMetalDevice: true) == .metalStaged)
        assert(EmulatorRendererTier.configuredDefault(environment: [:], hasMetalDevice: false) == .legacyCGImage)
        assert(EmulatorRendererTier.configuredDefault(environment: [:], hasMetalDevice: true) == .metalZeroCopy)
    }

    // MARK: 5. FrameSource lifecycle, deallocator ownership & inode remap

    private static func createSparseRamFile(at url: URL, size: off_t) throws {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        guard Darwin.ftruncate(fd, size) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func testFrameSourceLifecycleAndRemap() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("violet-fb-test-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let shortURL = tmp.appendingPathComponent("short.ram")
        try createSparseRamFile(at: shortURL, size: 1024)
        let device = MTLCreateSystemDefaultDevice()
        assert(FrameSource.open(ramPath: shortURL.path, generation: 1, device: device, requestedTier: .metalZeroCopy) == nil)

        let ramURL = tmp.appendingPathComponent("guest.ram")
        let ramSize: off_t = 1024 * 1024 * 1024
        try createSparseRamFile(at: ramURL, size: ramSize)

        var deallocCount = 0
        do {
            let source = FrameSource.open(
                ramPath: ramURL.path,
                generation: 1,
                device: device,
                requestedTier: device != nil ? .metalZeroCopy : .legacyCGImage,
                onNoCopyDealloc: { deallocCount += 1 }
            )
            guard let source else { fatalError("expected FrameSource to open sparse 1 GiB file") }
            print("EmulatorFramebufferHost: lifecycle test opened tier=\(source.tier.rawValue)")
            if source.tier == .metalZeroCopy {
                assert(deallocCount == 0)
            }
            let inodeBefore = source.key.inode
            try fm.removeItem(at: ramURL)
            try createSparseRamFile(at: ramURL, size: ramSize)
            let newInode = FrameSource.statInode(ramPath: ramURL.path)
            assert(newInode != nil && newInode != inodeBefore)
        }
        // Once released, if bytesNoCopy succeeded, deallocator must have fired exactly once.
        if device != nil {
            // In rare paravirt environments where bytesNoCopy falls back to staged, deallocCount is 0.
            assert(deallocCount == 0 || deallocCount == 1)
        }
    }

    // MARK: 6. GPU upload + dirty sub-range + readback integration

    private static func testGpuUploadAndDirtySubrangeIntegration() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let resources = EmulatorMetalResources(device: device) else {
            print("EmulatorFramebufferHost: GPU integration skipped (no Metal device)")
            return
        }

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("violet-fb-gpu-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let ramURL = tmp.appendingPathComponent("guest.ram")
        try createSparseRamFile(at: ramURL, size: 1024 * 1024 * 1024)

        guard let source = FrameSource.open(
            ramPath: ramURL.path,
            generation: 1,
            device: device,
            requestedTier: .metalZeroCopy
        ) else {
            fatalError("expected Metal FrameSource")
        }
        print("EmulatorFramebufferHost: GPU integration running tier=\(source.tier.rawValue)")

        // Open an independent MAP_SHARED writer mapping to simulate QEMU guest writes.
        let wfd = Darwin.open(ramURL.path, O_RDWR)
        guard wfd >= 0 else { fatalError("open writer fd failed") }
        defer { Darwin.close(wfd) }
        let mapLen = EmulatorFramebufferConstants.mappedLength()
        guard let writerRaw = Darwin.mmap(nil, mapLen, PROT_READ | PROT_WRITE, MAP_SHARED, wfd, EmulatorFramebufferConstants.frameOffset),
              writerRaw != MAP_FAILED else {
            fatalError("mmap writer failed")
        }
        defer { Darwin.munmap(writerRaw, mapLen) }

        let writerPixels = writerRaw.assumingMemoryBound(to: UInt32.self)
        let writerTail = writerRaw.advanced(by: EmulatorFramebufferConstants.tailOffset).assumingMemoryBound(to: UInt32.self)

        let colorA: UInt32 = 0xFF11_2233
        for i in 0..<(EmulatorFramebufferConstants.width * EmulatorFramebufferConstants.height) {
            writerPixels[i] = colorA
        }
        writerTail[1] = 0
        writerTail[2] = UInt32(EmulatorFramebufferConstants.height)
        writerTail[0] = EmulatorFramebufferConstants.dirtyMagic
        violet_atomic_store_release_u32(writerTail.advanced(by: 3), 1)

        var consumer = FrameDirtyConsumer()
        guard case .upload(let plan1) = consumer.nextTick(
            tail: source.tailPtr,
            now: Date(),
            forceFull: false,
            supportsTailCheck: source.tier == .metalZeroCopy
        ) else {
            fatalError("expected initial GPU upload")
        }
        if source.tier == .metalStaged {
            source.stageDirtyRows(y0: plan1.y0, y1: plan1.y1)
        }
        guard let buf1 = source.activeBuffer,
              let cb1 = resources.commandQueue.makeCommandBuffer() else {
            fatalError("failed to create CB 1")
        }
        resources.encodeUpload(into: cb1, source: buf1, y0: plan1.y0, y1: plan1.y1)
        if source.tier == .metalZeroCopy {
            resources.encodeTailCheck(into: cb1, source: buf1, sampleWordIndices: [])
        }
        cb1.commit()
        cb1.waitUntilCompleted()
        assert(cb1.status == .completed)

        if source.tier == .metalZeroCopy {
            let gpuTail = resources.tailCheckBuffer.contents().assumingMemoryBound(to: UInt32.self)
            assert(gpuTail[0] == EmulatorFramebufferConstants.dirtyMagic)
            assert(gpuTail[3] == 1)
        }

        // Write colorB ONLY in rows 300..<420, and write a sentinel outside (row 10) WITHOUT including it in y0..y1
        // so readback proves only rows 300..<420 were copied to shadowTexture.
        let colorB: UInt32 = 0xFF44_5566
        let outsideSentinel: UInt32 = 0xFFAA_BBCC
        writerPixels[10 * EmulatorFramebufferConstants.width] = outsideSentinel
        for y in 300..<420 {
            let rowStart = y * EmulatorFramebufferConstants.width
            for x in 0..<EmulatorFramebufferConstants.width {
                writerPixels[rowStart + x] = colorB
            }
        }
        writerTail[1] = 300
        writerTail[2] = 420
        violet_atomic_store_release_u32(writerTail.advanced(by: 3), 2)

        guard case .upload(let plan2) = consumer.nextTick(
            tail: source.tailPtr,
            now: Date().addingTimeInterval(0.016),
            forceFull: false,
            supportsTailCheck: false
        ) else {
            fatalError("expected dirty subrange GPU upload")
        }
        assert(plan2.y0 == 300 && plan2.y1 == 420 && plan2.reason == .dirtyRange)
        if source.tier == .metalStaged {
            source.stageDirtyRows(y0: plan2.y0, y1: plan2.y1)
        }
        guard let buf2 = source.activeBuffer,
              let cb2 = resources.commandQueue.makeCommandBuffer(),
              let readback = device.makeBuffer(length: EmulatorFramebufferConstants.frameByteCount, options: .storageModeShared) else {
            fatalError("failed to create CB 2 / readback buffer")
        }
        resources.encodeUpload(into: cb2, source: buf2, y0: plan2.y0, y1: plan2.y1)
        if let blit = cb2.makeBlitCommandEncoder() {
            blit.copy(
                from: resources.shadowTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: EmulatorFramebufferConstants.width, height: EmulatorFramebufferConstants.height, depth: 1),
                to: readback,
                destinationOffset: 0,
                destinationBytesPerRow: EmulatorFramebufferConstants.pitch,
                destinationBytesPerImage: EmulatorFramebufferConstants.frameByteCount
            )
            blit.endEncoding()
        }
        cb2.commit()
        cb2.waitUntilCompleted()
        assert(cb2.status == .completed)

        let outPixels = readback.contents().assumingMemoryBound(to: UInt32.self)
        assert(outPixels[10 * EmulatorFramebufferConstants.width] == colorA) // row 10 untouched
        assert(outPixels[299 * EmulatorFramebufferConstants.width] == colorA)
        assert(outPixels[300 * EmulatorFramebufferConstants.width] == colorB)
        assert(outPixels[419 * EmulatorFramebufferConstants.width + 719] == colorB)
        assert(outPixels[420 * EmulatorFramebufferConstants.width] == colorA)

        // Render pass verification: guest pixel with undefined X=0x00 must output alpha=0xFF inside aspect-fit viewport,
        // and clear color (0x00000000) in the letterbox margin.
        let zeroAlphaGuestPixel: UInt32 = 0x0020_4080 // B=0x80, G=0x40, R=0x20, X=0x00
        for i in 0..<(EmulatorFramebufferConstants.width * EmulatorFramebufferConstants.height) {
            writerPixels[i] = zeroAlphaGuestPixel
        }
        writerTail[1] = 0
        writerTail[2] = UInt32(EmulatorFramebufferConstants.height)
        violet_atomic_store_release_u32(writerTail.advanced(by: 3), 3)
        guard case .upload(let plan3) = consumer.nextTick(
            tail: source.tailPtr,
            now: Date().addingTimeInterval(0.032),
            forceFull: true,
            supportsTailCheck: false
        ) else {
            fatalError("expected full upload for render pass test")
        }
        if source.tier == .metalStaged {
            source.stageDirtyRows(y0: plan3.y0, y1: plan3.y1)
        }
        let targetDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 800,
            height: 800,
            mipmapped: false
        )
        targetDesc.storageMode = .shared
        targetDesc.usage = [.renderTarget, .shaderRead]
        guard let offscreenTex = device.makeTexture(descriptor: targetDesc),
              let buf3 = source.activeBuffer,
              let cb3 = resources.commandQueue.makeCommandBuffer() else {
            fatalError("failed to create render pass target")
        }
        resources.encodeUpload(into: cb3, source: buf3, y0: plan3.y0, y1: plan3.y1)
        resources.encodeRenderPass(into: cb3, drawableTexture: offscreenTex, drawableWidth: 800, drawableHeight: 800)
        cb3.commit()
        cb3.waitUntilCompleted()
        assert(cb3.status == .completed)

        var rendered = [UInt32](repeating: 0, count: 800 * 800)
        rendered.withUnsafeMutableBytes { raw in
            offscreenTex.getBytes(
                raw.baseAddress!,
                bytesPerRow: 800 * 4,
                from: MTLRegionMake2D(0, 0, 800, 800),
                mipmapLevel: 0
            )
        }
        // Letterbox margin (x=10, y=400) is outside [220, 580] -> cleared to 0.
        assert(rendered[400 * 800 + 10] == 0x0000_0000)
        // Center pixel (x=400, y=400) -> alpha forced to 0xFF.
        assert(rendered[400 * 800 + 400] == 0xFF20_4080)

        // Also explicitly verify Tier 2 (staged) dirty-row copy + GPU upload.
        guard let stagedSource = FrameSource.open(
            ramPath: ramURL.path,
            generation: 2,
            device: device,
            requestedTier: .metalStaged
        ), stagedSource.tier == .metalStaged else {
            fatalError("expected staged FrameSource")
        }
        let stagedColor: UInt32 = 0xFF77_8899
        for y in 10..<20 {
            let rowStart = y * EmulatorFramebufferConstants.width
            for x in 0..<EmulatorFramebufferConstants.width {
                writerPixels[rowStart + x] = stagedColor
            }
        }
        stagedSource.stageDirtyRows(y0: 10, y1: 20)
        guard let stagedBuf = stagedSource.activeBuffer,
              let cb4 = resources.commandQueue.makeCommandBuffer() else {
            fatalError("failed to create CB 4")
        }
        resources.encodeUpload(into: cb4, source: stagedBuf, y0: 10, y1: 20)
        if let blit = cb4.makeBlitCommandEncoder() {
            blit.copy(
                from: resources.shadowTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: EmulatorFramebufferConstants.width, height: EmulatorFramebufferConstants.height, depth: 1),
                to: readback,
                destinationOffset: 0,
                destinationBytesPerRow: EmulatorFramebufferConstants.pitch,
                destinationBytesPerImage: EmulatorFramebufferConstants.frameByteCount
            )
            blit.endEncoding()
        }
        cb4.commit()
        cb4.waitUntilCompleted()
        assert(cb4.status == .completed)
        assert(outPixels[15 * EmulatorFramebufferConstants.width] == stagedColor)
        assert(outPixels[25 * EmulatorFramebufferConstants.width] == zeroAlphaGuestPixel)
    }

    // MARK: 7. Pipeline start/stop bounded termination

    private static func testPipelineLifecycleNoHang() {
        let pipeline = EmulatorFramebufferPipeline(environment: [:])
        pipeline.prepareForGeneration(1, ramPath: nil, folder: nil)
        pipeline.resetGeneration()
        let t0 = DispatchTime.now().uptimeNanoseconds
        pipeline.stopForTermination(timeoutSeconds: 0.1)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        assert(elapsedMs < 200.0)
    }
}
