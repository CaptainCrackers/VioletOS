// SimulatorBuildCoordinator: Unified simulator-first build, verification, and promotion engine.
// Shared entry point for Mac Chat, Missions, Studio, and phone-originated requests.
// - Phone-originated user apps: hidden simulator smoke-test -> auto-deliver to physical phone.
// - Mac-originated user apps & ALL OS edits: verify in Preview -> stage in PromotionService.
import Foundation

enum SimulatorBuildOrigin: Equatable, Sendable {
    case mac
    case physical(phoneKey: String)
}

enum SimulatorBuildTarget: Equatable, Sendable {
    case userApp(name: String, title: String, workspace: URL?, artifactURL: URL?)
    case osOverlay(appName: String, title: String, diffSummary: String?)
    case osFull(targetName: String, title: String, diffSummary: String?)

    var promotionKind: PromotionKind {
        switch self {
        case .userApp: return .app
        case .osOverlay: return .osOverlay
        case .osFull: return .osFull
        }
    }

    var targetName: String {
        switch self {
        case .userApp(let name, _, _, _): return name
        case .osOverlay(let appName, _, _): return appName
        case .osFull(let targetName, _, _): return targetName
        }
    }

    var title: String {
        switch self {
        case .userApp(_, let title, _, _): return title
        case .osOverlay(_, let title, _): return title
        case .osFull(_, let title, _): return title
        }
    }

    var diffSummary: String? {
        switch self {
        case .userApp: return nil
        case .osOverlay(_, _, let diff): return diff
        case .osFull(_, _, let diff): return diff
        }
    }
}

struct SimulatorVerificationOutcome: Equatable, Sendable {
    let ok: Bool
    let screenshotPath: String?
    let summary: String
    let stagedPromotion: StagedPromotion?
    let autoDeliveredPhoneKey: String?
}

final class SimulatorBuildCoordinator {
    let promotionService: PromotionService
    private let prebuildLock = NSLock()
    private var prebuiltBinaries: [String: URL] = [:]
    private var inFlightPrebuilds: [String: Task<URL, Error>] = [:]

    /// Pure policy: only phone-originated user apps auto-deliver after a hidden simulator smoke-test.
    /// Mac-originated apps and ALL OS edits always stage in Preview and require explicit promotion.
    static func shouldAutoDeliver(origin: SimulatorBuildOrigin, kind: PromotionKind) -> Bool {
        switch (origin, kind) {
        case (.physical, .app):
            return true
        case (.mac, .app), (_, .osOverlay), (_, .osFull):
            return false
        }
    }

    /// Unified builder audience used by SimulatorBuildCoordinator callers.
    static func capabilityAudience(canModifyOS: Bool) -> CapabilityAudience {
        CapabilityCatalog.builderAudience(canModifyOS: canModifyOS)
    }

    init(promotionService: PromotionService) {
        self.promotionService = promotionService
    }

    /// Ensures the local HVF Preview simulator is running before executing a build or verification.
    @MainActor
    func ensurePreviewRunning() async {
        let emu = Emulator.shared
        if emu.state == .off {
            emu.start()
        }
        // Wait briefly for the simulator to transition out of `.starting` if needed.
        let deadline = Date().addingTimeInterval(15)
        while emu.state == .starting && Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Captures a verification screenshot from Preview if one was not already provided.
    @MainActor
    func captureVerificationScreenshot(targetName: String, supportDirectory: URL) async -> String? {
        let emu = Emulator.shared
        guard emu.state == .running else { return nil }
        let screenshotsDir = supportDirectory.appendingPathComponent("screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: screenshotsDir, withIntermediateDirectories: true)
        let outURL = screenshotsDir.appendingPathComponent("verify-\(targetName)-\(Int(Date().timeIntervalSince1970)).png")
        let ctx = CapabilityExecutionContext(
            caller: .unifiedBuilder,
            supportDirectory: supportDirectory,
            activeWorkspace: AppDelegate.shared.emulatorTenant?.workspace,
            localRepo: AppDelegate.shared.effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL,
            activePhoneKey: AppDelegate.shared.emulatorPhone?.key,
            isEmulatorTarget: true
        )
        let result = await emu.coordinator.executeCodexTool(
            name: "emulator_screenshot",
            arguments: ["format": "json", "outputPath": outURL.path],
            context: ctx
        )
        if (result["success"] as? Bool) == true, FileManager.default.fileExists(atPath: outURL.path) {
            return outURL.path
        }
        return nil
    }

    /// Unified post-build verification and staging/delivery entry point.
    @MainActor
    func finalizeBuild(
        origin: SimulatorBuildOrigin,
        target: SimulatorBuildTarget,
        summary: String,
        screenshotPath: String? = nil,
        host: HostModel
    ) async -> SimulatorVerificationOutcome {
        // Check for hot-swap watchdog rollback on OS edits before staging.
        if (target.promotionKind == .osOverlay || target.promotionKind == .osFull),
           let rollbackNotice = Emulator.shared.hotswapRollbackNotice, !rollbackNotice.isEmpty {
            return SimulatorVerificationOutcome(
                ok: false,
                screenshotPath: screenshotPath,
                summary: "Preview rolled back the OS change: \(rollbackNotice)",
                stagedPromotion: nil,
                autoDeliveredPhoneKey: nil
            )
        }

        let resolvedScreenshot: String?
        if let screenshotPath, !screenshotPath.isEmpty {
            resolvedScreenshot = screenshotPath
        } else {
            resolvedScreenshot = await captureVerificationScreenshot(
                targetName: target.targetName,
                supportDirectory: host.support
            )
        }

        // Phone-originated user apps: hidden simulator smoke-test passed -> auto-deliver to physical phone.
        if case .physical(let phoneKey) = origin,
           Self.shouldAutoDeliver(origin: origin, kind: target.promotionKind),
           case .userApp(let name, let title, let workspace, let artifactURL) = target {
            if let artifactURL {
                do {
                    try PromotionService.validatePhysicalArtifact(url: artifactURL)
                } catch {
                    return SimulatorVerificationOutcome(
                        ok: false,
                        screenshotPath: resolvedScreenshot,
                        summary: error.localizedDescription,
                        stagedPromotion: nil,
                        autoDeliveredPhoneKey: nil
                    )
                }
            }
            let delivered: (Bool, String) = await withCheckedContinuation { cont in
                host.sendAppToPhysicalViolet(
                    name: name,
                    title: title,
                    fileURL: artifactURL,
                    fromWorkspace: workspace
                ) { ok, msg in
                    cont.resume(returning: (ok, msg))
                }
            }
            return SimulatorVerificationOutcome(
                ok: delivered.0,
                screenshotPath: resolvedScreenshot,
                summary: delivered.0 ? "Verified in Preview and delivered to Violet." : delivered.1,
                stagedPromotion: nil,
                autoDeliveredPhoneKey: delivered.0 ? phoneKey : nil
            )
        }

        // Mac-originated apps and ALL OS edits: stage in PromotionService (single-slot latest draft wins).
        let artifactPath: String?
        let workspacePath: String?
        switch target {
        case .userApp(_, _, let workspace, let artifactURL):
            artifactPath = artifactURL?.path
            workspacePath = workspace?.path
        case .osOverlay, .osFull:
            artifactPath = nil
            workspacePath = host.effectiveLocalRepo?.path ?? Emulator.shared.osWorkspaceURL?.path
        }

        let staged = promotionService.stage(
            kind: target.promotionKind,
            targetName: target.targetName,
            title: target.title,
            summary: summary,
            screenshotPath: resolvedScreenshot,
            artifactPath: artifactPath,
            workspacePath: workspacePath,
            diffSummary: target.diffSummary
        )

        return SimulatorVerificationOutcome(
            ok: true,
            screenshotPath: resolvedScreenshot,
            summary: summary,
            stagedPromotion: staged,
            autoDeliveredPhoneKey: nil
        )
    }

    // MARK: - Physical Phone Release Rebuild & Deploy

    /// Rebuilds a built-in OS app with `--profile release` for the physical phone's exact architecture
    /// using `HermeticToolchain.shared.buildEnvironment(...)`. Never ships `emu-fast` or `VBDL1`.
    static func buildReleaseOSApp(
        name: String,
        targetArch: String,
        localRepo: URL,
        supportDirectory: URL
    ) async throws -> URL {
        guard let arch = LocalMacOverlaySigner.buildArch(from: targetArch) else {
            throw PromotionSafetyError.releaseBuildFailed("Unsupported physical phone architecture '\(targetArch)'.")
        }
        let osWS = HermeticToolchain.shared.osWorkspace
        if !osWS.isCheckout && localRepo.standardizedFileURL == osWS.root.standardizedFileURL {
            _ = try? osWS.ensureSeeded()
        }
        let script = localRepo.appendingPathComponent("tools/violet_emu.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw PromotionSafetyError.releaseBuildFailed("tools/violet_emu.py not found in \(localRepo.path).")
        }

        var baseEnv = ProcessInfo.processInfo.environment
        baseEnv["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (baseEnv["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        var env = HermeticToolchain.shared.buildEnvironment(
            base: baseEnv,
            workspace: nil,
            support: supportDirectory
        )
        env["VIOLET_RELEASE"] = "1"
        let hermeticPython = env["VIOLET_HOST_PYTHON"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        let pythonPath = hermeticPython ?? "/usr/bin/python3"

        let result = try await Emulator.runSubprocess(
            executableURL: URL(fileURLWithPath: pythonPath),
            arguments: [script.path, "build-app", name, "--arch", arch, "--profile", "release"],
            currentDirectoryURL: localRepo,
            environment: env
        )

        guard result.exitCode == 0 else {
            let tail = (result.stderr.isEmpty ? result.stdout : result.stderr)
                .split(separator: "\n").suffix(4).joined(separator: " ")
            throw PromotionSafetyError.releaseBuildFailed("Release build for '\(name)' (\(arch)) failed: \(tail)")
        }

        let lines = result.stdout.split(whereSeparator: \.isNewline).reversed()
        for rawLine in lines {
            if let data = String(rawLine).data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let builtPath = json["path"] as? String, !builtPath.isEmpty {
                let builtURL = URL(fileURLWithPath: builtPath)
                try PromotionService.validatePhysicalArtifact(url: builtURL, profile: "release")
                return builtURL
            }
        }
        throw PromotionSafetyError.releaseBuildFailed("Release build for '\(name)' did not return an output artifact path.")
    }

    /// Immediately starts a background target-architecture `--release` build when the user clicks
    /// `Send to Violet`, streaming inline `building` progress ticks to the phone card and flipping
    /// the card to `ready` once the binary is cached (or handing straight off to an already-accepted install).
    func prebuildOSOverlay(
        promotion: StagedPromotion,
        phoneKey: String,
        targetArch: String,
        host: HostModel
    ) {
        guard promotion.kind == .osOverlay else { return }
        let offerId = promotion.id
        guard let buildArch = LocalMacOverlaySigner.buildArch(from: targetArch) else {
            promotionService.overlayBuildFailed(id: offerId, message: "Unsupported physical phone architecture '\(targetArch)'.")
            return
        }

        prebuildLock.lock()
        if let existing = prebuiltBinaries[offerId], FileManager.default.fileExists(atPath: existing.path) {
            prebuildLock.unlock()
            // Published to a phone that pulls: signed, stored and published again.
            if promotionService.isPublished(offerId) {
                return built(existing, offerId: offerId, buildArch: buildArch)
            }
            _ = promotionService.sendPhoneJSON?(phoneKey, [
                "t": "offer_status",
                "offer_id": offerId,
                "state": "ready",
                "pct": 100,
                "message": "Ready · Tap to install",
            ])
            return
        }
        if inFlightPrebuilds[offerId] != nil {
            prebuildLock.unlock()
            return
        }

        let buildTask = Task<URL, Error> { [weak self] in
            guard let localRepo = await MainActor.run(body: { host.effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL }) else {
                throw PromotionSafetyError.releaseBuildFailed("No local VioletOS workspace is available to build '\(promotion.targetName)'.")
            }
            let ticker = Task {
                let steps = [20, 35, 50, 65, 78, 88]
                for pct in steps {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled { break }
                    await MainActor.run {
                        guard let self else { return }
                        if let current = self.promotionService.promotion(id: offerId), current.publishedTo == nil,
                           current.state == .offered || current.state == .promoting {
                            _ = self.promotionService.sendPhoneJSON?(phoneKey, [
                                "t": "offer_status",
                                "offer_id": offerId,
                                "state": "building",
                                "pct": pct,
                            ])
                        }
                    }
                }
            }
            defer { ticker.cancel() }
            return try await Self.buildReleaseOSApp(
                name: promotion.targetName,
                targetArch: buildArch,
                localRepo: localRepo,
                supportDirectory: host.support
            )
        }
        inFlightPrebuilds[offerId] = buildTask
        prebuildLock.unlock()

        Task { [weak self] in
            do {
                let builtURL = try await buildTask.value
                guard let self else { return }
                self.prebuildLock.lock()
                self.prebuiltBinaries[offerId] = builtURL
                self.inFlightPrebuilds.removeValue(forKey: offerId)
                self.prebuildLock.unlock()
                await MainActor.run {
                    if self.promotionService.isPublished(offerId) {
                        self.built(builtURL, offerId: offerId, buildArch: buildArch)
                    } else if self.promotionService.promotion(id: offerId)?.state == .offered {
                        _ = self.promotionService.sendPhoneJSON?(phoneKey, [
                            "t": "offer_status",
                            "offer_id": offerId,
                            "state": "ready",
                            "pct": 100,
                            "message": "Ready · Tap to install",
                        ])
                    }
                }
            } catch {
                guard let self else { return }
                self.prebuildLock.lock()
                self.inFlightPrebuilds.removeValue(forKey: offerId)
                self.prebuildLock.unlock()
                await MainActor.run {
                    if self.promotionService.isPublished(offerId) {
                        self.promotionService.overlayBuildFailed(id: offerId, message: error.localizedDescription)
                    } else if self.promotionService.promotion(id: offerId)?.state == .offered {
                        self.promotionService.markFailed(id: offerId, error: error.localizedDescription)
                        _ = self.promotionService.sendPhoneJSON?(
                            phoneKey, PromotionService.endedPayload(offerId: offerId, reason: error.localizedDescription))
                    }
                }
            }
        }
    }

    /// A published overlay's ELF: checked, then signed for the phone and published with its blob.
    private func built(_ url: URL, offerId: String, buildArch: String) {
        do {
            try PromotionService.validatePhysicalArtifact(url: url, profile: "release")
            let elf = try Data(contentsOf: url)
            promotionService.overlayBuilt(id: offerId, elf: elf, arch: LocalMacOverlaySigner.overlayArch(from: buildArch) ?? buildArch)
        } catch {
            promotionService.overlayBuildFailed(id: offerId, message: error.localizedDescription)
        }
    }

    /// Executes a phone-accepted promotion (`accept_offer`) — NEVER re-sends `staged_offer`.
    /// A phone that pulls an app or overlay never comes here: PromotionService answers its accept itself.
    /// - `.app`: streams & installs live over PhoneLink via `host.sendAppToPhysicalViolet`.
    /// - `.osOverlay`: ensures P-256 key enrollment, builds `--release` ELF, signs canonical `VOVL1\0`
    ///   payload, and streams `overlay_install` + `0x30` chunks + `overlay_install_end`.
    /// - `.osFull`: builds, signs and sends a whole system (OwnerOSInstaller.swift).
    func executeAcceptedOffer(
        promotion: StagedPromotion,
        phoneKey: String,
        targetArch: String,
        host: HostModel,
        done: @escaping (Bool, String) -> Void
    ) {
        switch promotion.kind {
        case .app:
            let fileURL = promotion.artifactPath.map { URL(fileURLWithPath: $0) }
            let workspaceURL = promotion.workspacePath.map { URL(fileURLWithPath: $0) }
            do {
                try PromotionService.validatePhysicalArtifact(url: fileURL)
            } catch {
                done(false, error.localizedDescription)
                return
            }
            DispatchQueue.main.async {
                host.sendAppToPhysicalViolet(
                    name: promotion.targetName,
                    title: promotion.title,
                    fileURL: fileURL,
                    fromWorkspace: workspaceURL,
                    done: done
                )
            }

        case .osOverlay:
            Task {
                guard let localRepo = await MainActor.run(body: { host.effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL }) else {
                    await MainActor.run {
                        done(false, "No local VioletOS workspace is available to build a release overlay for '\(promotion.targetName)'.")
                    }
                    return
                }
                guard let buildArch = LocalMacOverlaySigner.buildArch(from: targetArch),
                      let overlayArch = LocalMacOverlaySigner.overlayArch(from: targetArch) else {
                    await MainActor.run {
                        done(false, "Unsupported physical phone architecture '\(targetArch)'.")
                    }
                    return
                }
                do {
                    // 1. Load or create dedicated LocalMac P-256 signing key (<support>/local-mac-overlay.key, 0600).
                    let signer = try LocalMacOverlaySigner(supportDirectory: host.support)
                    let macName = Host.current().localizedName ?? "Your Mac"

                    // 2. Ensure the phone is online and has enrolled this Mac's overlay signing key.
                    let (enrolledOK, enrollErr, baseHex): (Bool, String?, String?) = await MainActor.run {
                        guard let tenant = host.tenants[phoneKey], tenant.online else {
                            return (false, "Violet phone went offline before the signed overlay could be prepared.", nil)
                        }
                        return (tenant.overlayEnrolled, nil, tenant.overlayBaseHex)
                    }
                    if let enrollErr {
                        await MainActor.run { done(false, enrollErr) }
                        return
                    }

                    var resolvedBaseHex = baseHex
                    if !enrolledOK {
                        guard let tenant = await MainActor.run(body: { host.tenants[phoneKey] }) else {
                            await MainActor.run { done(false, "Violet phone is no longer connected.") }
                            return
                        }
                        let (didEnroll, err) = await tenant.ensureOverlayEnrolled(
                            pubkeyHex: signer.publicKeyHex,
                            macName: macName,
                            timeout: 20
                        )
                        guard didEnroll else {
                            await MainActor.run {
                                done(false, err ?? "Overlay key enrollment was not approved on Violet phone.")
                            }
                            return
                        }
                        resolvedBaseHex = await MainActor.run { tenant.overlayBaseHex }
                    }

                    guard let overlayBaseHex = resolvedBaseHex,
                          LocalMacOverlaySigner.decodeHex(overlayBaseHex)?.count == 32 else {
                        await MainActor.run {
                            done(false, "Violet phone did not report a valid overlay_base OS digest.")
                        }
                        return
                    }

                    // 3. Reuse cached/in-flight prebuild if available; otherwise build target-architecture --release PIE ELF.
                    self.prebuildLock.lock()
                    let cachedURL = self.prebuiltBinaries[promotion.id]
                    let activePrebuild = self.inFlightPrebuilds[promotion.id]
                    self.prebuildLock.unlock()

                    let releaseBinary: URL
                    if let cachedURL, FileManager.default.fileExists(atPath: cachedURL.path) {
                        releaseBinary = cachedURL
                    } else if let activePrebuild {
                        releaseBinary = try await activePrebuild.value
                    } else {
                        await MainActor.run {
                            _ = self.promotionService.sendPhoneJSON?(phoneKey, [
                                "t": "offer_status",
                                "offer_id": promotion.id,
                                "state": "building",
                                "pct": 15,
                            ])
                        }
                        let ticker = Task {
                            for pct in [30, 48, 65, 80, 90] {
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                if Task.isCancelled { break }
                                await MainActor.run {
                                    // (not for an overlay removed, failed or ended on the phone meanwhile)
                                    guard self.promotionService.stillSending(promotion.id) else { return }
                                    _ = self.promotionService.sendPhoneJSON?(phoneKey, [
                                        "t": "offer_status",
                                        "offer_id": promotion.id,
                                        "state": "building",
                                        "pct": pct,
                                    ])
                                }
                            }
                        }
                        defer { ticker.cancel() }
                        releaseBinary = try await Self.buildReleaseOSApp(
                            name: promotion.targetName,
                            targetArch: buildArch,
                            localRepo: localRepo,
                            supportDirectory: host.support
                        )
                    }
                    try PromotionService.validatePhysicalArtifact(url: releaseBinary, profile: "release")

                    // 4. Compute SHA-256 and sign canonical VOVL1\0 payload with LocalMac P-256 key.
                    let elfData = try Data(contentsOf: releaseBinary)
                    guard !elfData.isEmpty else {
                        throw PromotionSafetyError.releaseBuildFailed("Built release ELF for '\(promotion.targetName)' is empty.")
                    }
                    let sha256Data = LocalMacOverlaySigner.sha256Data(of: elfData)
                    let sha256Hex = LocalMacOverlaySigner.encodeHex(sha256Data)
                    let sigHex = try signer.signOverlay(
                        appName: promotion.targetName,
                        arch: overlayArch,
                        baseOSHex: overlayBaseHex,
                        localSeq: UInt64(max(1, promotion.localSeq)),
                        sha256: sha256Data
                    )

                    // 5. Transition phone card inline to Installing and stream overlay_install -> 0x30 chunks -> overlay_install_end.
                    await MainActor.run {
                        // Removed on the phone, or ended here, while it was built: none of it goes.
                        guard self.promotionService.stillSending(promotion.id) else {
                            done(false, self.promotionService.promotion(id: promotion.id)?.lastError ?? "Stopped on your phone.")
                            return
                        }
                        guard let tenant = host.tenants[phoneKey], tenant.online else {
                            done(false, "Violet phone went offline before the signed overlay could be streamed.")
                            return
                        }
                        _ = self.promotionService.sendPhoneJSON?(phoneKey, [
                            "t": "offer_status",
                            "offer_id": promotion.id,
                            "state": "installing",
                            "pct": 25,
                        ])
                        let streamed = tenant.streamSignedOverlay(
                            offerId: promotion.id,
                            name: promotion.targetName,
                            arch: overlayArch,
                            baseHex: overlayBaseHex,
                            localSeq: max(1, promotion.localSeq),
                            sha256Hex: sha256Hex,
                            sigHex: sigHex,
                            data: elfData
                        )
                        if streamed {
                            done(true, "Streamed signed \(overlayArch) overlay for \(promotion.title) to Violet.")
                        } else {
                            done(false, "Failed to stream signed overlay to Violet phone.")
                        }
                    }
                } catch {
                    await MainActor.run {
                        done(false, error.localizedDescription)
                    }
                }
            }

        case .osFull:
            host.ownerOS.start(promotion, phoneKey: phoneKey, done: done)
        }
    }

    /// Legacy entry point retained for compatibility; forwards to `executeAcceptedOffer`.
    func deployPromotionToPhysicalPhone(
        promotion: StagedPromotion,
        phoneKey: String,
        targetArch: String,
        host: HostModel,
        done: @escaping (Bool, String) -> Void
    ) {
        executeAcceptedOffer(
            promotion: promotion,
            phoneKey: phoneKey,
            targetArch: targetArch,
            host: host,
            done: done
        )
    }
}
