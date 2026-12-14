import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation
import SwiftUI

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ msg: String) { self.description = msg }
}

private func expect(_ cond: @autoclosure () -> Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) throws {
    if !cond() {
        throw TestFailure("FAIL [\(file):\(line)]: \(msg)")
    }
}

// MARK: - Simulated Phone (Contract #48)

private final class SimulatedPhone: PhoneTwinTransport, @unchecked Sendable {
    let phoneKey: String
    init(key: String = "deadbeef01020304") { phoneKey = key }
    var injectUnrelatedResponses = false
    weak var engine: PhoneTwinSyncEngine?

    private let lock = NSLock()
    var baseCommit = "94e87cde"
    var generation: UInt64 = 1
    var apps: [String: Data] = [:] // "/apps/<name>" -> bytes
    var prefs: Data? = nil

    // Fault injection knobs
    var dropOfflineMidFetchForPath: String? = nil
    var corruptChunkForPath: String? = nil
    var deliverOutOfOrder = false
    var driftGenerationOnceForPath: String? = nil
    var fetchCount = 0
    var fetchedPaths: [String] = []
    var chunkSize = 12288
    var manifestDelayMs = 0

    func sendTwinJSON(phoneKey: String, payload: [String: Any]) -> Bool {
        guard phoneKey == self.phoneKey, let t = payload["t"] as? String else { return false }
        let reqID = PhoneTwinSyncEngine.parseUInt32(payload["id"]) ?? 1

        switch t {
        case "twin_manifest":
            let resp = buildManifestJSON(reqID: reqID)
            if injectUnrelatedResponses {
                engine?.handleManifestResponse(phoneKey: "old", json: ["id": Int(reqID)])
                engine?.handleManifestResponse(phoneKey: phoneKey, json: ["id": Int(reqID) + 77])
            }
            let delayMs = lock.withLock { manifestDelayMs }
            if delayMs > 0 {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    guard let self else { return }
                    self.engine?.handleManifestResponse(phoneKey: self.phoneKey, json: resp)
                }
            } else {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    self.engine?.handleManifestResponse(phoneKey: self.phoneKey, json: resp)
                }
            }
            return true

        case "twin_fetch":
            if injectUnrelatedResponses {
                engine?.handleFetchEnd(phoneKey: "old", json: ["id": Int(reqID)])
            }
            let path = payload["path"] as? String
            let kind = payload["kind"] as? String
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serveFetch(reqID: reqID, path: path, kind: kind)
            }
            return true

        default:
            return false
        }
    }

    private func buildManifestJSON(reqID: UInt32) -> [String: Any] {
        lock.lock()
        let commit = baseCommit
        let gen = generation
        let appRows: [[String: Any]] = apps.keys.sorted().compactMap { path in
            guard let data = apps[path] else { return nil }
            return [
                "path": path,
                "size": UInt64(data.count),
                "sha256": PhoneTwinStore.sha256Hex(of: data)
            ]
        }
        let prefsSha: Any = prefs.map { PhoneTwinStore.sha256Hex(of: $0) } ?? NSNull()
        lock.unlock()

        return [
            "t": "twin_manifest",
            "id": Int(reqID),
            "base_commit": commit,
            "state_generation": gen,
            "apps": appRows,
            "prefs_sha256": prefsSha
        ]
    }

    private func serveFetch(reqID: UInt32, path: String?, kind: String?) {
        lock.lock()
        fetchCount += 1
        fetchedPaths.append(path ?? (kind ?? "unknown"))
        let gen = generation
        let data: Data?
        let respKind: String
        if let path {
            data = apps[path]
            respKind = "app"
        } else if kind == "prefs" {
            data = prefs
            respKind = "prefs"
        } else {
            data = nil
            respKind = "unknown"
        }
        let dropMid = (path != nil && dropOfflineMidFetchForPath == path)
        let corrupt = (path != nil && corruptChunkForPath == path)
        let outOfOrder = deliverOutOfOrder
        let shouldDrift = (path != nil && driftGenerationOnceForPath == path)
        if shouldDrift {
            driftGenerationOnceForPath = nil
            generation += 1
        }
        let driftedGen = generation
        let cSize = chunkSize
        lock.unlock()

        guard let bytes = data else {
            engine?.handleFetchEnd(phoneKey: phoneKey, json: [
                "t": "twin_fetch_end",
                "id": Int(reqID),
                "ok": false,
                "error": "Not found"
            ])
            return
        }

        let sha = PhoneTwinStore.sha256Hex(of: bytes)
        let startGen = shouldDrift ? driftedGen : gen
        var startMsg: [String: Any] = [
            "t": "twin_fetch_start",
            "id": Int(reqID),
            "kind": respKind,
            "size": UInt64(bytes.count),
            "sha256": sha,
            "state_generation": startGen
        ]
        if let path { startMsg["path"] = path }
        engine?.handleFetchStart(phoneKey: phoneKey, json: startMsg)
        if shouldDrift {
            return
        }

        var chunks: [(UInt32, Data)] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + cSize)
            var slice = Data(bytes[offset..<end])
            if corrupt && offset == 0 && !slice.isEmpty {
                slice[0] ^= 0xFF
            }
            chunks.append((UInt32(offset), slice))
            offset = end
        }
        if outOfOrder && chunks.count >= 2 {
            chunks.swapAt(0, 1)
        }

        for (idx, (off, chunk)) in chunks.enumerated() {
            if dropMid && idx >= max(1, chunks.count / 2) {
                engine?.handlePhoneOffline(phoneKey: phoneKey)
                return
            }
            engine?.handleFetchChunk(phoneKey: phoneKey, reqID: reqID, offset: off, data: chunk)
        }

        engine?.handleFetchEnd(phoneKey: phoneKey, json: [
            "t": "twin_fetch_end",
            "id": Int(reqID),
            "ok": true,
            "size": UInt64(bytes.count),
            "sha256": sha,
            "state_generation": gen
        ])
    }
}

// MARK: - Mock Preview Applier

private final class MockPreviewApplier: PhoneTwinPreviewApplier, @unchecked Sendable {
    private let lock = NSLock()
    var installedApps: [String: Data] = [:]
    var prefsBlob: Data? = nil
    var resetCalls: [[String]] = []
    var failNextApply = false
    var applyCount = 0
    var diskState: TwinDiskState? = nil

    var beforeDiskRead: (() -> Void)?
    /// Runs while the guest is being written, when its Home shows a half-installed phone.
    var duringApply: (() -> Void)?
    var ready = true
    var whileWaitingForGuest: (() -> Void)?
    func waitUntilPreviewReady() async -> Bool {
        whileWaitingForGuest?()
        return ready
    }
    func readPersistedTwinDiskState() async -> TwinDiskState? {
        beforeDiskRead?()
        return lock.withLock { diskState }
    }

    func writePersistedTwinDiskState(_ state: TwinDiskState?) async {
        lock.withLock { diskState = state }
    }

    func applyTwinDelta(
        addedOrUpdatedApps: [TwinAppApplyItem],
        removedAppNames: [String],
        preservingDrafts: Set<String>,
        prefsFileURL: URL?,
        clearPrefs: Bool
    ) async throws {
        duringApply?()
        let shouldFail: Bool = lock.withLock {
            let f = failNextApply
            failNextApply = false
            return f
        }

        if shouldFail {
            throw PhoneTwinError.applyFailed("Simulated HVF Preview apply failure")
        }

        var loadedApps: [String: Data] = [:]
        for item in addedOrUpdatedApps {
            let raw = try Data(contentsOf: item.fileURL)
            let titles = Dictionary(uniqueKeysWithValues: preservingDrafts.filter { installedApps[$0] != nil }.map { ($0, $0) })
            loadedApps[item.name] = item.name == ".home" ? try TwinPreviewDirtyScope.homeCatalog(raw, installedDrafts: titles) : raw
        }
        let loadedPrefs = try prefsFileURL.map { try Data(contentsOf: $0) }

        lock.withLock {
            applyCount += 1
            for name in removedAppNames {
                installedApps.removeValue(forKey: name)
            }
            for (name, data) in loadedApps {
                installedApps[name] = data
            }
            if let loadedPrefs {
                prefsBlob = loadedPrefs
            } else if clearPrefs {
                prefsBlob = nil
            }
        }
    }

    func resetPreviewToStock(mirroredAppNames: [String]) async throws {
        lock.withLock {
            resetCalls.append(mirroredAppNames.sorted())
            for name in mirroredAppNames {
                installedApps.removeValue(forKey: name)
            }
            prefsBlob = nil
            diskState = nil
        }
    }
}

// MARK: - Mock Control Server Backend for Zero-Mouse-Hijack Eval Hooks

private final class MockEvalBackend: CapabilityControlBackend, @unchecked Sendable {
    let supportDirectory: URL
    var socketPath: String? { nil }
    var imageWidth: Int { 720 }
    var imageHeight: Int { 1600 }
    let twinEngine: PhoneTwinSyncEngine
    let phoneKey: String
    var sentChats: [(text: String, newChat: Bool)] = []

    // Minimal valid 1x1 PNG
    static let samplePNG = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
        0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82
    ])

    init(supportDirectory: URL, twinEngine: PhoneTwinSyncEngine, phoneKey: String) {
        self.supportDirectory = supportDirectory
        self.twinEngine = twinEngine
        self.phoneKey = phoneKey
    }

    func acquireInstanceLock() throws -> Bool { true }
    func statusSnapshot() async throws -> CapabilityStatusSnapshot {
        CapabilityStatusSnapshot(
            pid: getpid(),
            supportDir: supportDirectory.path,
            socketPath: "",
            state: "running",
            on: true,
            running: true,
            ramAttached: true,
            emulatorPaired: true,
            emulatorOnline: true,
            physicalPhonePaired: true,
            osJSON: Data("{\"layer\":\"stock\"}".utf8),
            glass: CapabilityGlassSnapshot(running: false, ready: false, port: 0, baseURL: nil, pid: nil)
        )
    }
    func osStatusJSON() async throws -> Data { Data("{\"layer\":\"stock\"}".utf8) }
    func captureScreenshotPNG(source: String) async throws -> Data { Self.samplePNG }
    func readLogs(source: String, tail: Int) async throws -> CapabilityLogsSnapshot {
        CapabilityLogsSnapshot(source: source, path: "", tail: tail, lines: [], text: "")
    }
    func listInitfs(base: String) async throws -> CapabilityInitfsSnapshot {
        CapabilityInitfsSnapshot(path: "", entries: [])
    }
    func listApps() async throws -> CapabilityAppsSnapshot {
        CapabilityAppsSnapshot(online: true, freeBytes: nil, pythonInstalled: false, apps: [], initfsApps: [])
    }
    func glassStatus() async throws -> CapabilityGlassSnapshot {
        CapabilityGlassSnapshot(running: false, ready: false, port: 0, baseURL: nil, pid: nil)
    }
    func captureMacWindowScreenshotPNG() async throws -> Data { Self.samplePNG }
    func twinStatusJSON() async throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try enc.encode(twinEngine.statusSnapshot())
    }

    func execute(capability: CapabilityID, argumentsData: Data, context: CapabilityExecutionContext) async throws -> CapabilityResponsePayload {
        switch capability {
        case .uiMacSendChat:
            guard let obj = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
                  let text = obj["text"] as? String else {
                throw CapabilityError.invalidArgument("Missing text")
            }
            let newChat = (obj["newChat"] as? Bool) ?? false
            sentChats.append((text, newChat))
            let resp = try JSONSerialization.data(withJSONObject: [
                "ok": true, "sent": true, "provider": "mac_chat", "text": text
            ], options: [.sortedKeys])
            return .json(resp)
        case .twinSync:
            let obj = (try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any]) ?? [:]
            let force = (obj["force"] as? Bool) ?? false
            let status = try await twinEngine.syncNow(phoneKey: phoneKey, force: force)
            return .json(try JSONEncoder().encode(status))
        case .twinResetStock:
            let status = try await twinEngine.resetToStock()
            return .json(try JSONEncoder().encode(status))
        default:
            throw CapabilityError.unavailable("Unused in test")
        }
    }
}

// MARK: - Raw Unix Socket HTTP Client

private func httpRequest(socketPath: String, method: String, path: String, token: String, body: Data? = nil) throws -> (status: Int, contentType: String, body: Data) {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TestFailure("socket() failed") }
    defer { Darwin.close(fd) }

    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.initializeMemory(as: UInt8.self, repeating: 0)
        for (i, b) in pathBytes.enumerated() { raw[i] = b }
    }
    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard res == 0 else { throw TestFailure("connect(\(socketPath)) failed errno=\(errno)") }

    let payload = body ?? Data()
    var req = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n"
    if !payload.isEmpty { req += "Content-Type: application/json\r\n" }
    req += "\r\n"
    var wire = Data(req.utf8)
    wire.append(payload)
    _ = wire.withUnsafeBytes { ptr in
        Darwin.send(fd, ptr.baseAddress, wire.count, 0)
    }

    var respData = Data()
    var buf = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        if n <= 0 { break }
        respData.append(contentsOf: buf[0..<n])
    }
    let sep = Data("\r\n\r\n".utf8)
    guard let range = respData.range(of: sep) else {
        throw TestFailure("Malformed HTTP response")
    }
    let headerStr = String(decoding: respData[..<range.lowerBound], as: UTF8.self)
    let respBody = Data(respData[range.upperBound...])
    let lines = headerStr.components(separatedBy: "\r\n")
    let statusCode = Int(lines.first?.split(separator: " ").dropFirst().first ?? "0") ?? 0
    var contentType = ""
    for line in lines.dropFirst() {
        if line.lowercased().hasPrefix("content-type:") {
            contentType = line.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces)
        }
    }
    return (statusCode, contentType, respBody)
}

// MARK: - SwiftUI AX Identifier Shadowing Test View

private struct TestPhonePanelAXView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Phone changed")
                Button("Refresh") {}
                    .accessibilityIdentifier("phone_twin.refresh")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("phone_twin.banner")

            HStack {
                Button("Reset Preview to stock VioletOS") {}
                    .accessibilityIdentifier("phone_twin.reset_stock")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("phone_twin.status_row")

            HStack {
                Button("Send") {}
                    .accessibilityIdentifier("promotion.send")
                Button("Revert") {}
                    .accessibilityIdentifier("promotion.revert")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("promotion.bar")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone_panel")
    }
}

private func collectAXIdentifiers(from element: AXUIElement) -> [String] {
    var ids: [String] = []
    var idRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &idRef) == .success,
       let id = idRef as? String, !id.isEmpty {
        ids.append(id)
    }
    var kidsRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &kidsRef) == .success,
       let kids = kidsRef as? [AXUIElement] {
        for child in kids {
            ids.append(contentsOf: collectAXIdentifiers(from: child))
        }
    }
    return ids
}

private func deterministicBytes(seed: UInt8, count: Int) -> Data {
    var out = Data(count: count)
    out.withUnsafeMutableBytes { raw in
        let ptr = raw.bindMemory(to: UInt8.self)
        for i in 0..<count {
            ptr[i] = UInt8((Int(seed) &* 31 &+ i &* 17) & 0xFF)
        }
    }
    return out
}

private func expectEventually(timeoutMs: Int = 2000, _ msg: String, file: StaticString = #file, line: UInt = #line, _ cond: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
    while ContinuousClock.now < deadline {
        if cond() { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    if !cond() {
        throw TestFailure("FAIL [\(file):\(line)]: \(msg)")
    }
}

// MARK: - Test Runner

@main
struct PhoneTwinSyncHost {
    static func main() async {
        do {
            let tmpRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("violet-twin-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpRoot) }

            // Phones can have identical generation counters and OS versions.
            // Only the selected key may supply a response or restore a cached Home.
            do {
                let old = SimulatedPhone(key: "old")
                let next = SimulatedPhone(key: "new")
                let mirror = PhoneTwinSyncEngine(supportDirectory: tmpRoot.appendingPathComponent("replacement"))
                let guest = MockPreviewApplier()
                mirror.applier = guest
                mirror.requestTimeoutSeconds = 1
                old.engine = mirror
                next.engine = mirror
                old.apps = ["/apps/old": Data("only A".utf8)]
                old.prefs = Data("prefs A".utf8)
                next.apps = ["/apps/new": Data("only B".utf8)]
                next.injectUnrelatedResponses = true
                mirror.transport = old
                mirror.selectHandset(old.phoneKey)
                try await mirror.syncNow(phoneKey: old.phoneKey)
                let before = guest.applyCount
                guest.diskState = nil
                guest.beforeDiskRead = { mirror.selectHandset(next.phoneKey) }
                await mirror.reapplyCachedMirrorIfNeeded()
                guest.beforeDiskRead = nil
                try expect(guest.applyCount == before && guest.diskState == nil, "stale cache replay canceled during disk read")
                try expect(mirror.awaitingHandsetMirror, "old frame hidden until replacement is applied")
                mirror.transport = next
                try await mirror.syncNow(phoneKey: next.phoneKey)
                try expect(!mirror.awaitingHandsetMirror && guest.prefsBlob == nil, "replacement clears prior preferences")
                try expect(Set(guest.installedApps.keys) == ["new"], "replacement removes only prior mirror apps")
                next.manifestDelayMs = 300
                let pending = Task { try? await mirror.syncNow(phoneKey: next.phoneKey) }
                try await expectEventually("manifest request in progress") { mirror.statusSnapshot().syncing }
                mirror.selectHandset(nil)
                _ = await pending.value
                mirror.handlePhoneHello(phoneKey: old.phoneKey, baseCommit: old.baseCommit, stateGeneration: 2, twinSupported: true)
                await mirror.reapplyCachedMirrorIfNeeded()
                do {
                    try await mirror.syncNow(phoneKey: next.phoneKey, force: true)
                    throw TestFailure("unpaired handset sync succeeded")
                } catch is CancellationError {}
                try expect(mirror.statusSnapshot().phoneKey == nil && guest.applyCount == before + 1, "no replay after unpair")
            }

            // First pairing: the running Preview gets the phone's apps one at a time under their raw names, then its
            // Home, then its layout and theme. None of that may be seen: the panel waits until the guest has redrawn.
            do {
                let phone = SimulatedPhone(key: "first")
                let mirror = PhoneTwinSyncEngine(supportDirectory: tmpRoot.appendingPathComponent("first-pairing"))
                let guest = MockPreviewApplier()
                mirror.applier = guest
                mirror.transport = phone
                mirror.requestTimeoutSeconds = 1
                phone.engine = mirror
                phone.generation = 1
                phone.apps = ["/apps/ascii": Data("app".utf8), "/apps/.home": Data("ascii\tText Art\n".utf8)]
                phone.prefs = Data("fp.theme=studio\n".utf8)
                mirror.selectHandset(phone.phoneKey)
                try expect(!mirror.awaitingHandsetMirror, "Preview stays usable until the phone's apps are written into it")

                var hidden: [Bool] = []
                guest.duringApply = { hidden.append(mirror.awaitingHandsetMirror) }
                guest.failNextApply = true
                _ = try? await mirror.syncNow(phoneKey: phone.phoneKey)
                try expect(hidden == [true], "first mirror hidden while it is applied")
                try expect(!mirror.awaitingHandsetMirror, "a failed first mirror does not leave Preview hidden")

                hidden = []
                let first = Task { try await mirror.syncNow(phoneKey: phone.phoneKey) }
                try await expectEventually("first mirror committed") { guest.diskState != nil }
                try expect(mirror.awaitingHandsetMirror && mirror.statusSnapshot().syncing,
                           "hidden until Home has redrawn, not only until the last write")
                _ = try await first.value
                try expect(hidden == [true] && !mirror.awaitingHandsetMirror, "the finished mirror is shown")

                hidden = []
                phone.generation = 2
                phone.apps["/apps/dots"] = Data("another".utf8)
                _ = try await mirror.syncNow(phoneKey: phone.phoneKey)
                try expect(hidden == [false], "later changes do not take Preview away")

                // Preview is off: its own screen (Start Preview) stays, and nothing is written.
                let off = PhoneTwinSyncEngine(supportDirectory: tmpRoot.appendingPathComponent("first-pairing-off"))
                off.applier = guest
                off.transport = phone
                phone.engine = off
                off.selectHandset(phone.phoneKey)
                hidden = []
                guest.whileWaitingForGuest = { hidden.append(off.awaitingHandsetMirror) }
                guest.ready = false
                _ = try? await off.syncNow(phoneKey: phone.phoneKey)
                try expect(hidden == [false] && !off.awaitingHandsetMirror, "an emulator that is off is not hidden")
            }

            let supportDir = tmpRoot.appendingPathComponent("support", isDirectory: true)
            let phone = SimulatedPhone()
            let applier = MockPreviewApplier()
            let promotions = PromotionService(supportDirectory: supportDir)
            let engine = PhoneTwinSyncEngine(supportDirectory: supportDir)
            engine.selectHandset(phone.phoneKey)
            engine.transport = phone
            engine.applier = applier
            engine.isPreviewDirty = { !promotions.activePromotions.isEmpty }
            engine.requestTimeoutSeconds = 3.0
            phone.engine = engine

            // 1. Cold Sync (Gen 1): 3 opaque apps + opaque prefs + out-of-order chunks
            let alphaV1 = deterministicBytes(seed: 1, count: 40_000)
            let betaV1 = deterministicBytes(seed: 2, count: 35_000)
            let gammaV1 = deterministicBytes(seed: 3, count: 28_000)
            let prefsV1 = Data("{\"opaque\":true,\"v\":1}".utf8)
            phone.generation = 1
            phone.baseCommit = "94e87cde"
            phone.apps = [
                "/apps/alpha": alphaV1,
                "/apps/beta": betaV1,
                "/apps/gamma": gammaV1
            ]
            phone.prefs = prefsV1
            phone.deliverOutOfOrder = true

            let s1 = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            try expect(s1.mode == .mirrored, "Gen 1 mode should be mirrored")
            try expect(s1.appliedGeneration == 1, "Gen 1 appliedGeneration == 1")
            try expect(s1.appliedAppCount == 3, "Gen 1 appliedAppCount == 3")
            try expect(s1.hasPrefsBlob == true, "Gen 1 hasPrefsBlob == true")
            try expect(s1.lastMetrics?.filesFetched == 4, "Gen 1 should fetch 3 apps + 1 prefs")
            try expect(applier.installedApps["alpha"] == alphaV1, "alpha installed")
            try expect(applier.installedApps["beta"] == betaV1, "beta installed")
            try expect(applier.installedApps["gamma"] == gammaV1, "gamma installed")
            try expect(applier.prefsBlob == prefsV1, "prefs installed")
            phone.deliverOutOfOrder = false

            // 2. Delta Sync + Hash Dedup (Gen 2): alpha unchanged, beta updated, gamma removed, delta added, prefs unchanged
            phone.fetchedPaths.removeAll()
            let betaV2 = deterministicBytes(seed: 22, count: 36_000)
            let deltaV1 = deterministicBytes(seed: 4, count: 18_000)
            phone.generation = 2
            phone.apps = [
                "/apps/alpha": alphaV1,
                "/apps/beta": betaV2,
                "/apps/delta": deltaV1
            ]
            let s2 = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            try expect(s2.appliedGeneration == 2, "Gen 2 appliedGeneration == 2")
            try expect(s2.lastMetrics?.filesFetched == 2, "Gen 2 should fetch only beta + delta (got \(s2.lastMetrics?.filesFetched ?? -1))")
            try expect(s2.lastMetrics?.filesDeduplicated == 2, "Gen 2 should dedup alpha + prefs")
            try expect(phone.fetchedPaths.sorted() == ["/apps/beta", "/apps/delta"], "Only changed/new apps fetched")
            try expect(applier.installedApps["gamma"] == nil, "gamma removed from Preview")
            try expect(applier.installedApps["beta"] == betaV2, "beta updated in Preview")
            try expect(applier.installedApps["delta"] == deltaV1, "delta installed in Preview")

            // 3. 100% Cache-Hit Dedup (Gen 3): beta reverts to betaV1 (already in blobs/<sha256>!)
            phone.fetchedPaths.removeAll()
            phone.generation = 3
            phone.apps["/apps/beta"] = betaV1
            let s3 = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            try expect(s3.appliedGeneration == 3, "Gen 3 appliedGeneration == 3")
            try expect(s3.lastMetrics?.filesFetched == 0, "Gen 3 should fetch 0 blobs (100% SHA-256 cache hit)")
            try expect(phone.fetchedPaths.isEmpty, "Gen 3 should make zero twin_fetch requests")
            try expect(applier.installedApps["beta"] == betaV1, "beta reverted to betaV1 from cache")

            // 4. Dirty-State Protection ("N ready for Violet")
            promotions.stage(kind: .app, targetName: "local_draft", title: "Local Draft", summary: "Unpromoted edit")
            try expect(!promotions.activePromotions.isEmpty, "Preview must now be dirty")
            phone.generation = 4
            let epsilonV1 = deterministicBytes(seed: 5, count: 16_000)
            phone.apps["/apps/epsilon"] = epsilonV1
            engine.handleStateChanged(phoneKey: phone.phoneKey, generation: 4, baseCommit: "94e87cde")
            // Auto-sync runs on a detached utility task. Wait for its observable result under load.
            try await expectEventually("Dirty Preview must report the pending generation") {
                engine.statusSnapshot().pendingChange?.generation == 4
            }

            let dirtySnap = engine.statusSnapshot()
            try expect(dirtySnap.appliedGeneration == 3, "Dirty Preview MUST NOT auto-clobber (stayed at gen 3)")
            try expect(dirtySnap.pendingChange?.generation == 4, "Dirty Preview MUST surface pending banner for gen 4")
            try expect(applier.installedApps["epsilon"] == nil, "epsilon MUST NOT be installed while dirty")

            var blockedDirty = false
            do {
                _ = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            } catch PhoneTwinError.dirtyPreviewBlocked {
                blockedDirty = true
            }
            try expect(blockedDirty, "Non-forced syncNow must fail with dirtyPreviewBlocked")

            // User clicks [Refresh] -> force: true succeeds and clears pending banner
            let s4 = try await engine.syncNow(phoneKey: phone.phoneKey, force: true)
            try expect(s4.appliedGeneration == 4, "Explicit Refresh applies gen 4")
            try expect(s4.pendingChange == nil, "Explicit Refresh clears pending banner")
            try expect(applier.installedApps["epsilon"] == epsilonV1, "epsilon installed after Refresh")
            promotions.revertAllActive()

            // 5. Atomic Rollback on Interrupted Fetch (phone goes offline mid-transfer)
            phone.generation = 5
            let zetaV1 = deterministicBytes(seed: 6, count: 60_000)
            phone.apps["/apps/zeta"] = zetaV1
            phone.dropOfflineMidFetchForPath = "/apps/zeta"
            var gotOffline = false
            do {
                _ = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            } catch PhoneTwinError.phoneOffline {
                gotOffline = true
            }
            phone.dropOfflineMidFetchForPath = nil
            try expect(gotOffline, "Interrupted fetch must fail fast with phoneOffline")
            try expect(engine.statusSnapshot().appliedGeneration == 4, "Active snapshot remains at gen 4 after interrupted fetch")
            try expect(applier.installedApps["zeta"] == nil, "zeta not installed after interrupted fetch")

            // 6. Atomic Rollback on SHA-256 Hash Mismatch
            phone.corruptChunkForPath = "/apps/zeta"
            var gotHashMismatch = false
            do {
                _ = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            } catch PhoneTwinError.hashMismatch {
                gotHashMismatch = true
            }
            phone.corruptChunkForPath = nil
            try expect(gotHashMismatch, "Corrupted chunk must fail with hashMismatch")
            try expect(!engine.store.hasVerifiedBlob(sha256: PhoneTwinStore.sha256Hex(of: zetaV1)), "Corrupted blob must not enter cache")
            try expect(engine.statusSnapshot().appliedGeneration == 4, "Active snapshot remains at gen 4 after hash mismatch")

            // 7. Generation Drift Mid-Fetch -> Automatic Clean Retry
            phone.driftGenerationOnceForPath = "/apps/zeta"
            let sDrift = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            try expect(sDrift.appliedGeneration == 6, "Generation drift retry should converge cleanly to gen 6")
            try expect(applier.installedApps["zeta"] == zetaV1, "zeta installed after drift retry")

            // 8. Atomic Rollback on Preview Applier Failure
            phone.generation = 7
            let etaV1 = deterministicBytes(seed: 7, count: 14_000)
            phone.apps["/apps/eta"] = etaV1
            applier.failNextApply = true
            var gotApplyFail = false
            do {
                _ = try await engine.syncNow(phoneKey: phone.phoneKey, force: false)
            } catch PhoneTwinError.applyFailed {
                gotApplyFail = true
            }
            try expect(gotApplyFail, "Applier failure must propagate")
            try expect(engine.statusSnapshot().appliedGeneration == 6, "Active snapshot must stay at gen 6 when applier fails")
            let staleStaging = (try? FileManager.default.contentsOfDirectory(atPath: engine.store.twinDirectory.path))?
                .filter { $0.hasPrefix(".staging-") } ?? []
            try expect(staleStaging.isEmpty, "Failed apply must discard staging directory cleanly")

            // 9. Red-Team Path Validation
            try expect(PhoneTwinStore.validateAppPath("/apps/valid_app") == "valid_app", "Valid app path accepted")
            try expect(PhoneTwinStore.validateAppPath("/apps/.home") == ".home", "/apps/.home metadata accepted")
            try expect(PhoneTwinStore.validateAppPath("/apps/.manifests") == ".manifests", "/apps/.manifests metadata accepted")
            try expect(PhoneTwinStore.validateAppPath("/apps/../etc/passwd") == nil, "Path traversal rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/sub/dir") == nil, "Nested path rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/.hidden") == nil, "Unknown dotfile rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/.agent-install") == nil, "Staging dotfile rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/.home.part") == nil, ".home.part rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/.homex") == nil, ".homex rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/.home/x") == nil, ".home/x rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/stage.tmp") == nil, ".tmp staging file rejected")
            try expect(PhoneTwinStore.validateAppPath("/apps/agent.key") == nil, "Key file rejected")
            try expect(PhoneTwinStore.validateAppPath("/data/agent") == nil, "Non-/apps/ path rejected")

            // 9b. Disk-persistence fast-path: reapplyCachedMirrorIfNeeded skips VSHM re-push when diskState matches
            let countBeforeMatch = applier.applyCount
            await engine.reapplyCachedMirrorIfNeeded()
            try expect(applier.applyCount == countBeforeMatch, "Matching diskState must skip redundant VSHM re-push (0 applies)")

            // When diskState is missing (e.g. fresh emulator.disk), reapplyCachedMirrorIfNeeded MUST re-apply
            applier.diskState = nil
            await engine.reapplyCachedMirrorIfNeeded()
            try expect(applier.applyCount == countBeforeMatch + 1, "Missing diskState must trigger cached mirror re-apply")
            try expect(applier.diskState?.generation == 6, "Re-apply must restore diskState generation")

            // 10. One-Click Reset Preview to Stock VioletOS
            let sReset = try await engine.resetToStock()
            try expect(sReset.mode == .stock, "Mode returns to stock")
            try expect(sReset.appliedGeneration == 0, "Applied generation cleared on stock reset")
            try expect(!FileManager.default.fileExists(atPath: engine.store.activeDirectory.path), "active/ removed on stock reset")
            try expect(applier.installedApps.isEmpty, "All mirrored apps removed on stock reset")
            try expect(applier.prefsBlob == nil, "Prefs cleared on stock reset")
            // Reconnect at same generation (6) stays on stock and shows banner instead of clobbering stock reset
            engine.handlePhoneHello(phoneKey: phone.phoneKey, baseCommit: "94e87cde", stateGeneration: 6, twinSupported: true)
            try await Task.sleep(nanoseconds: 100_000_000)
            try expect(engine.statusSnapshot().mode == .stock, "Reconnect at paused stock-reset gen stays stock")
            try expect(engine.statusSnapshot().pendingChange?.generation == 6, "Reconnect at paused gen surfaces Refresh banner")

            // 11. Zero-Mouse-Hijack Eval Hooks over Control Socket
            let evalSupport = tmpRoot.appendingPathComponent("eval-support", isDirectory: true)
            let evalBackend = MockEvalBackend(supportDirectory: evalSupport, twinEngine: engine, phoneKey: phone.phoneKey)
            let coord = CapabilityCoordinator(backend: evalBackend)
            let server = EmulatorControlServer.shared
            server.start(coordinator: coord, backend: evalBackend, authRequired: true)
            defer { server.stop() }
            guard let sockPath = server.socketPath, let token = server.currentAuthToken else {
                throw TestFailure("EmulatorControlServer failed to start")
            }

            let chatBody = try JSONSerialization.data(withJSONObject: ["text": "Hello without mouse hijack", "newChat": true])
            let chatResp = try httpRequest(socketPath: sockPath, method: "POST", path: "/v1/ui/mac/send-chat", token: token, body: chatBody)
            try expect(chatResp.status == 200, "POST /v1/ui/mac/send-chat -> 200 (got \(chatResp.status))")
            try expect(evalBackend.sentChats.count == 1 && evalBackend.sentChats[0].text == "Hello without mouse hijack", "send-chat routed cleanly")

            let shotResp = try httpRequest(socketPath: sockPath, method: "GET", path: "/v1/ui/mac/window-screenshot", token: token)
            try expect(shotResp.status == 200, "GET /v1/ui/mac/window-screenshot -> 200 (got \(shotResp.status))")
            try expect(shotResp.contentType == "image/png", "window-screenshot returns image/png")
            try expect(shotResp.body.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]), "window-screenshot returns valid PNG bytes")

            let twinStatusResp = try httpRequest(socketPath: sockPath, method: "GET", path: "/v1/twin/status", token: token)
            try expect(twinStatusResp.status == 200, "GET /v1/twin/status -> 200")

            let twinSyncResp = try httpRequest(socketPath: sockPath, method: "POST", path: "/v1/twin/sync", token: token, body: Data("{\"force\":true}".utf8))
            try expect(twinSyncResp.status == 200, "POST /v1/twin/sync -> 200")
            try expect(engine.statusSnapshot().mode == .mirrored, "POST /v1/twin/sync mirrored Preview")

            let twinResetResp = try httpRequest(socketPath: sockPath, method: "POST", path: "/v1/twin/reset-stock", token: token)
            try expect(twinResetResp.status == 200, "POST /v1/twin/reset-stock -> 200")
            try expect(engine.statusSnapshot().mode == .stock, "POST /v1/twin/reset-stock returned to stock")

            // 12. SwiftUI AX Identifier Shadowing Regression Check (phone_panel + promotion.bar)
            let axIDs: Set<String> = await MainActor.run {
                let app = NSApplication.shared
                app.setActivationPolicy(.accessory)
                app.finishLaunching()
                let hosting = NSHostingView(rootView: TestPhonePanelAXView())
                hosting.frame = NSRect(x: 0, y: 0, width: 340, height: 400)
                let window = NSWindow(
                    contentRect: NSRect(x: -12000, y: -12000, width: 340, height: 400),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                window.orderBack(nil)
                hosting.display()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
                let found = Set(collectAXIdentifiers(from: AXUIElementCreateApplication(getpid())))
                window.close()
                return found
            }
            for requiredID in ["phone_panel", "promotion.send", "promotion.revert", "phone_twin.refresh", "phone_twin.reset_stock"] {
                try expect(axIDs.contains(requiredID), "AX tree must expose '\(requiredID)' without shadowing (found: \(axIDs.sorted()))")
            }

            // 13. Latency & Dedup Benchmarks (2 MiB total across 5 opaque apps)
            let benchSupport = tmpRoot.appendingPathComponent("bench-support", isDirectory: true)
            let benchPhone = SimulatedPhone()
            let benchApplier = MockPreviewApplier()
            let benchEngine = PhoneTwinSyncEngine(supportDirectory: benchSupport)
            benchEngine.selectHandset(benchPhone.phoneKey)
            benchEngine.transport = benchPhone
            benchEngine.applier = benchApplier
            benchPhone.engine = benchEngine

            benchPhone.generation = 1
            for i in 0..<5 {
                benchPhone.apps["/apps/bench\(i)"] = deterministicBytes(seed: UInt8(50 + i), count: 400_000) // 400 KB x 5 = 2 MB
            }
            benchPhone.prefs = deterministicBytes(seed: 99, count: 4096)

            let coldStatus = try await benchEngine.syncNow(phoneKey: benchPhone.phoneKey, force: false)
            let coldMs = coldStatus.lastMetrics?.durationMs ?? -1

            benchPhone.generation = 2
            benchPhone.apps["/apps/bench2"] = deterministicBytes(seed: 77, count: 400_000)
            let deltaStatus = try await benchEngine.syncNow(phoneKey: benchPhone.phoneKey, force: false)
            let deltaMs = deltaStatus.lastMetrics?.durationMs ?? -1

            benchPhone.generation = 3
            benchPhone.apps["/apps/bench2"] = deterministicBytes(seed: 52, count: 400_000) // back to cached gen 1 blob
            let cacheStatus = try await benchEngine.syncNow(phoneKey: benchPhone.phoneKey, force: false)
            let cacheMs = cacheStatus.lastMetrics?.durationMs ?? -1

            print(String(format: "BENCH cold_2MB_5apps=%.2fms (fetched=%d, bytes=%llu)", coldMs, coldStatus.lastMetrics?.filesFetched ?? 0, coldStatus.lastMetrics?.bytesFetched ?? 0))
            print(String(format: "BENCH delta_1of5_400KB=%.2fms (fetched=%d, deduped=%d, savedBytes=%llu)", deltaMs, deltaStatus.lastMetrics?.filesFetched ?? 0, deltaStatus.lastMetrics?.filesDeduplicated ?? 0, deltaStatus.lastMetrics?.bytesSavedByDedup ?? 0))
            print(String(format: "BENCH cache_hit_100pct=%.2fms (fetched=%d, deduped=%d)", cacheMs, cacheStatus.lastMetrics?.filesFetched ?? 0, cacheStatus.lastMetrics?.filesDeduplicated ?? 0))

            // 14. Scoped Dirty Protection: Unrelated OS edit never freezes home.layout / fp.names.* / user apps,
            //     and conflicting OS overlay still lets prefs.blob sync while protecting the edited OS binary.
            let scopedSupport = tmpRoot.appendingPathComponent("scoped-support", isDirectory: true)
            let scopedPhone = SimulatedPhone()
            let scopedApplier = MockPreviewApplier()
            let scopedPromos = PromotionService(supportDirectory: scopedSupport)
            let scopedEngine = PhoneTwinSyncEngine(supportDirectory: scopedSupport)
            scopedEngine.selectHandset(scopedPhone.phoneKey)
            scopedEngine.transport = scopedPhone
            scopedEngine.applier = scopedApplier
            scopedPhone.engine = scopedEngine

            var osOverrideActive = true
            var scopedReverts = 0
            scopedPromos.onRevertOSEdit = { _ in scopedReverts += 1 }
            scopedEngine.previewDirtyScope = {
                let t = scopedPromos.previewDirtyTargets(
                    osOverrideActive: osOverrideActive,
                    isCheckout: false
                )
                return TwinPreviewDirtyScope(
                    dirtyUserApps: t.userApps,
                    dirtyOSApps: t.osApps,
                    hasFullOSOverride: t.hasFullOS
                )
            }
            scopedEngine.onResetToStock = { mirroredNames in
                scopedPromos.dismissOSEditsOnStockReset()
                if !mirroredNames.isEmpty {
                    scopedPromos.dismissAppEdits(named: Set(mirroredNames))
                }
            }

            let draftCatalog = try TwinPreviewDirtyScope.homeCatalog(Data("dots\tDots\n".utf8),
                installedDrafts: ["dotcount": "Dot Count", "dots": "My Dots"])
            try expect(draftCatalog == Data("dots\tMy Dots\ndotcount\tDot Count\n".utf8), "Keep draft titles, avoid duplicate name prefixes")
            let homeMetaV1 = Data("home\tHome\nweather\tWeather\n".utf8)
            let manifestsV1 = Data("@home\ncaps: display\n".utf8)
            let prefsLayoutV1 = Data("fp.names.notes=Notes\ntwin.home_layout={\"order\":[\"home\",\"notes\"]}\n".utf8)
            scopedPhone.generation = 1
            scopedPhone.apps = [
                "/apps/.home": homeMetaV1,
                "/apps/.manifests": manifestsV1
            ]
            scopedPhone.prefs = prefsLayoutV1
            _ = try await scopedEngine.syncNow(phoneKey: scopedPhone.phoneKey, force: false)

            // Stage an unrelated OS edit (`music`) while Preview has an OS override.
            let musicOS = scopedPromos.stage(kind: .osOverlay, targetName: "music", title: "Music", summary: "Yellow theme")

            // Gen 2: ONLY prefs.blob changes (tile reorder + rename) -> MUST auto-sync immediately!
            let prefsLayoutV2 = Data("fp.names.notes=Scratchpad\ntwin.home_layout={\"order\":[\"notes\",\"home\"],\"sizes\":{\"notes\":\"wide\"}}\n".utf8)
            scopedPhone.generation = 2
            scopedPhone.prefs = prefsLayoutV2
            scopedEngine.handleStateChanged(phoneKey: scopedPhone.phoneKey, generation: 2, baseCommit: scopedPhone.baseCommit)
            try await expectEventually("Unrelated OS edit must NOT freeze prefs.blob/home.layout sync") {
                let status = scopedEngine.statusSnapshot()
                return status.appliedGeneration == 2 && !status.syncing
            }
            try expect(scopedApplier.prefsBlob == prefsLayoutV2, "Preview must receive updated twin.home_layout + fp.names.*")
            try expect(scopedEngine.statusSnapshot().pendingChange == nil, "Non-conflicting prefs sync must not show pending banner")

            // Gen 3: Phone installs unrelated user app `/apps/weather` + `.home` + prefs -> MUST auto-sync!
            let weatherBin = deterministicBytes(seed: 19, count: 12_000)
            let prefsLayoutV3 = Data("fp.names.notes=Pads\ntwin.home_layout={\"order\":[\"weather\",\"notes\",\"home\"]}\n".utf8)
            scopedPhone.generation = 3
            scopedPhone.apps["/apps/weather"] = weatherBin
            scopedPhone.prefs = prefsLayoutV3
            scopedEngine.handleStateChanged(phoneKey: scopedPhone.phoneKey, generation: 3, baseCommit: scopedPhone.baseCommit)
            try await expectEventually("Unrelated OS edit must NOT block non-conflicting user apps") {
                let status = scopedEngine.statusSnapshot()
                return status.appliedGeneration == 3 && !status.syncing
            }
            try expect(scopedApplier.installedApps["weather"] == weatherBin, "weather must be installed")
            try expect(scopedApplier.prefsBlob == prefsLayoutV3, "prefsLayoutV3 must be applied")

            // Gen 4: Phone updates `/apps/music` (conflicts with `.osOverlay("music")`) AND updates prefs.blob ->
            // `/apps/music` MUST be deferred to banner, while `prefs.blob` STILL syncs live!
            let phoneMusicBin = deterministicBytes(seed: 29, count: 14_000)
            let prefsLayoutV4 = Data("fp.names.notes=Journal\ntwin.home_layout={\"order\":[\"home\",\"weather\",\"notes\"]}\n".utf8)
            scopedPhone.generation = 4
            scopedPhone.apps["/apps/music"] = phoneMusicBin
            scopedPhone.prefs = prefsLayoutV4
            scopedEngine.handleStateChanged(phoneKey: scopedPhone.phoneKey, generation: 4, baseCommit: scopedPhone.baseCommit)
            try await expectEventually("Conflicting /apps/music must surface pending banner for gen 4") {
                scopedEngine.statusSnapshot().pendingChange?.generation == 4
            }
            try expect(scopedEngine.statusSnapshot().appliedGeneration == 3, "Conflicting gen 4 must keep appliedGeneration at 3")
            try expect(scopedEngine.statusSnapshot().lastError == nil, "Auto-sync dirty deferral must not set scary lastError")
            try expect(scopedApplier.installedApps["music"] == nil, "Conflicting /apps/music must NOT overwrite Preview OS edit")
            try expect(scopedApplier.prefsBlob == prefsLayoutV4, "prefs.blob (home.layout + fp.names.*) MUST still apply even when /apps/music is deferred")
            try expect(scopedApplier.diskState?.generation == 3, "diskState generation must remain at 3 while gen 4 apps are deferred")

            // Dismissing the conflicting OS edit + retryPendingSyncIfClean converges to gen 4 automatically.
            scopedPromos.dismissOSEditIfActive(targetName: musicOS.targetName)
            scopedEngine.retryPendingSyncIfClean()
            try await expectEventually("retryPendingSyncIfClean must apply deferred gen 4 once clean") {
                let status = scopedEngine.statusSnapshot()
                return status.appliedGeneration == 4 && !status.syncing
            }
            try expect(scopedApplier.installedApps["music"] == phoneMusicBin, "music must sync once draft is dismissed")
            try expect(scopedEngine.statusSnapshot().pendingChange == nil, "pendingChange must clear after convergence")

            // 15. Active user .app draft allows prefs-only & partial prefs sync, protects /apps/.home, and restores partial prefs on reboot.
            let localDraftApp = scopedPromos.stage(kind: .app, targetName: "local_draft", title: "Local Draft", summary: "Preview app")

            // Gen 5: Prefs-only change -> auto-syncs immediately even with active .app draft!
            let prefsLayoutV5 = Data("fp.names.notes=Diary\ntwin.home_layout={\"order\":[\"notes\",\"weather\",\"home\"]}\n".utf8)
            scopedPhone.generation = 5
            scopedPhone.prefs = prefsLayoutV5
            let s5Direct = try await scopedEngine.syncNow(phoneKey: scopedPhone.phoneKey, force: false)
            try expect(s5Direct.appliedGeneration == 5, "syncNow(force: false) must allow prefs-only sync even with active .app draft")
            try expect(scopedApplier.prefsBlob == prefsLayoutV5, "prefsLayoutV5 must apply with active .app draft")

            // A true conflict still defers app writes, while layout preferences apply.
            let competingDraft = scopedPromos.stage(kind: .app, targetName: "theta", title: "Theta", summary: "Local edit")
            let draftBytes = Data("local".utf8)
            scopedApplier.installedApps[localDraftApp.targetName] = draftBytes
            let thetaBin = deterministicBytes(seed: 33, count: 10_000)
            let prefsLayoutV6 = Data("fp.names.notes=Memo\ntwin.home_layout={\"order\":[\"home\",\"notes\"]}\n".utf8)
            scopedPhone.generation = 6
            scopedPhone.apps["/apps/theta"] = thetaBin
            scopedPhone.prefs = prefsLayoutV6
            var blockedTheta = false
            do {
                _ = try await scopedEngine.syncNow(phoneKey: scopedPhone.phoneKey, force: false)
            } catch PhoneTwinError.dirtyPreviewBlocked {
                blockedTheta = true
            }
            try expect(blockedTheta, "syncNow(force: false) with app delta must throw dirtyPreviewBlocked when .app draft active")
            try expect(scopedEngine.statusSnapshot().pendingChange?.generation == 6, "App delta with active .app draft must surface pending gen 6")
            try expect(scopedEngine.statusSnapshot().appliedGeneration == 5, "appliedGeneration must stay at 5 while /apps/theta is deferred")
            try expect(scopedApplier.installedApps["theta"] == nil, "theta must NOT install while .app draft is active")
            try expect(scopedApplier.prefsBlob == prefsLayoutV6, "prefsLayoutV6 MUST still apply while /apps/theta is deferred")

            // Reboot while .app draft active and partial prefs override present -> reapplyCachedMirrorIfNeeded restores prefsLayoutV6 without clobbering /apps/.home
            scopedApplier.diskState = nil
            scopedApplier.prefsBlob = nil
            await scopedEngine.reapplyCachedMirrorIfNeeded()
            try expect(scopedApplier.prefsBlob == prefsLayoutV6, "Reboot reapply must restore partial prefs override")

            // Wait for sync to finish before simulating a reboot. The generation is
            // published before the engine releases its in-flight guard.
            // Reconnect with a different draft still unsent, as after installing one of two apps.
            scopedPromos.dismissAppEdits(named: [competingDraft.targetName])
            scopedEngine.handlePhoneHello(phoneKey: scopedPhone.phoneKey, baseCommit: scopedPhone.baseCommit,
                                          stateGeneration: 6, twinSupported: true)
            try await expectEventually("Unrelated draft must not prevent reconnect sync") {
                let status = scopedEngine.statusSnapshot()
                return status.appliedGeneration == 6 && !status.syncing
            }
            let mergedHome = homeMetaV1 + Data("local_draft\tlocal_draft\n".utf8)
            try expect(scopedApplier.installedApps["theta"] == thetaBin, "Unrelated app must install")
            try expect(scopedApplier.installedApps[".home"] == mergedHome, "Draft remains in Home catalog")
            try expect(scopedEngine.statusSnapshot().pendingChange == nil, "No stale review banner")
            scopedApplier.diskState = nil
            scopedApplier.installedApps.removeValue(forKey: "theta")
            await scopedEngine.reapplyCachedMirrorIfNeeded()
            try expect(scopedApplier.installedApps["theta"] == thetaBin, "Reapply restores unrelated app")
            try expect(scopedApplier.installedApps[".home"] == mergedHome, "Reapply retains draft once")
            try expect(scopedApplier.installedApps[localDraftApp.targetName] == draftBytes, "Preserve draft bytes")
            scopedPromos.dismissAppEdits(named: [localDraftApp.targetName])

            // 16. Ghost OS drafts when Preview is on Stock OS (osOverrideActive = false) do NOT block even /apps/home
            osOverrideActive = false
            _ = scopedPromos.stage(kind: .osOverlay, targetName: "home", title: "Home", summary: "Ghost OS edit")
            _ = scopedPromos.stage(kind: .osFull, targetName: "os", title: "OS", summary: "Ghost full edit")
            let phoneHomeBin = deterministicBytes(seed: 44, count: 9_000)
            scopedPhone.generation = 7
            scopedPhone.apps["/apps/home"] = phoneHomeBin
            scopedEngine.handleStateChanged(phoneKey: scopedPhone.phoneKey, generation: 7, baseCommit: scopedPhone.baseCommit)
            try await expectEventually("Ghost OS drafts on Stock OS must not block sync") {
                let status = scopedEngine.statusSnapshot()
                return status.appliedGeneration == 7 && !status.syncing
            }
            try expect(scopedApplier.installedApps["home"] == phoneHomeBin, "phoneHomeBin installed when no real OS override exists")

            // 17. force: true (Refresh) heals .home, .manifests, prefs, and clearPrefs even when manifest hashes are unchanged.
            scopedApplier.installedApps.removeValue(forKey: ".home")
            scopedApplier.installedApps.removeValue(forKey: ".manifests")
            scopedApplier.prefsBlob = nil
            _ = try await scopedEngine.syncNow(phoneKey: scopedPhone.phoneKey, force: true)
            try expect(scopedApplier.installedApps[".home"] == homeMetaV1, "force: true must heal /apps/.home even when hashes unchanged")
            try expect(scopedApplier.installedApps[".manifests"] == manifestsV1, "force: true must heal /apps/.manifests even when hashes unchanged")
            try expect(scopedApplier.prefsBlob == prefsLayoutV6, "force: true must heal prefs.blob even when hashes unchanged")

            scopedPhone.generation = 8
            scopedPhone.prefs = nil
            _ = try await scopedEngine.syncNow(phoneKey: scopedPhone.phoneKey, force: true)
            try expect(scopedApplier.prefsBlob == nil, "clearPrefs must clear Preview prefs when phone prefs_sha256 is nil")

            // 18. resetToStock invokes onResetToStock quietly (dismissing OS drafts without onRevertOSEdit) + fences concurrent syncNow + preserves legacy state.json decoding.
            osOverrideActive = true
            _ = scopedPromos.stage(kind: .osOverlay, targetName: "settings", title: "Settings", summary: "Staged OS")
            let unmirroredApp = scopedPromos.stage(kind: .app, targetName: "local_only", title: "Local Only", summary: "Keep app draft")
            let revertsBeforeReset = scopedReverts
            _ = try await scopedEngine.resetToStock()
            try expect(scopedReverts == revertsBeforeReset, "resetToStock must dismiss OS edits quietly without invoking onRevertOSEdit")
            try expect(scopedPromos.activePromotions.map(\.id) == [unmirroredApp.id], "resetToStock must dismiss OS edits while preserving unmirrored local .app drafts")

            // Concurrent in-flight syncNow preempted by resetToStock must never flip mode back to .mirrored.
            scopedPromos.dismissAllOnFactoryReset()
            scopedPhone.generation = 9
            scopedPhone.manifestDelayMs = 120
            let inflightTask = Task { try? await scopedEngine.syncNow(phoneKey: scopedPhone.phoneKey, force: true) }
            try? await Task.sleep(nanoseconds: 25_000_000)
            let afterConcurrentReset = try await scopedEngine.resetToStock()
            _ = await inflightTask.value
            scopedPhone.manifestDelayMs = 0
            try expect(afterConcurrentReset.mode == .stock && scopedEngine.statusSnapshot().mode == .stock, "Preempted syncNow must never revert stock reset back to .mirrored")

            // Legacy v1 state.json (missing appliedPrefsSha256Override / appliedPrefsClearedOverride keys) must decode cleanly.
            let legacyStateJSON = """
            {
              "appliedBaseCommit": "deadbeef",
              "appliedGeneration": 12,
              "mode": "mirrored",
              "phoneKey": "phone-legacy",
              "schemaVersion": 1
            }
            """
            let legacyStore = PhoneTwinStore(supportDirectory: tmpRoot.appendingPathComponent("legacy-state", isDirectory: true))
            try FileManager.default.createDirectory(at: legacyStore.twinDirectory, withIntermediateDirectories: true)
            try Data(legacyStateJSON.utf8).write(to: legacyStore.stateURL)
            let decodedLegacy = legacyStore.loadState()
            try expect(decodedLegacy.mode == .mirrored && decodedLegacy.appliedGeneration == 12, "Legacy state.json without new keys must decode cleanly")
            try expect(decodedLegacy.appliedPrefsSha256Override == nil && decodedLegacy.appliedPrefsClearedOverride == false, "Legacy state defaults new override fields cleanly")

            print("PhoneTwinSyncHost: ALL PASSED")
        } catch {
            fputs("PhoneTwinSyncHost FAILED: \(error)\n", stderr)
            exit(1)
        }
    }
}
