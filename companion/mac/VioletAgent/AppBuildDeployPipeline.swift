// Unified build validation, workspace sync, and target-routed deployment pipeline
// across MacChat, AgentModel.builder, LocalInklingBuilder, installMacApp, and installBuiltFile.
import Foundation

enum AppBuildDeployPipeline {
    struct SyncedWorkspaceArtifact: Sendable {
        let sourceDir: URL?
        let binaryURL: URL
        let isPython: Bool
    }

    struct DeployRequest {
        let name: String
        let title: String
        let binaryData: Data
        let binaryURL: URL?
        let sourceDirectory: URL?
        let manifestText: String?
        let launch: Bool
        let fromBuilder: Bool
        let deployedBackendURL: String?
        let deliveryToken: UUID?

        init(
            name: String,
            title: String,
            binaryData: Data,
            binaryURL: URL? = nil,
            sourceDirectory: URL? = nil,
            manifestText: String? = nil,
            launch: Bool = false,
            fromBuilder: Bool = false,
            deployedBackendURL: String? = nil,
            deliveryToken: UUID? = nil
        ) {
            self.name = name
            self.title = title
            self.binaryData = binaryData
            self.binaryURL = binaryURL
            self.sourceDirectory = sourceDirectory
            self.manifestText = manifestText
            self.launch = launch
            self.fromBuilder = fromBuilder
            self.deployedBackendURL = deployedBackendURL
            self.deliveryToken = deliveryToken
        }
    }

    private static let vbdl1Magic = Data("VBDL1\0\0\0".utf8)
    private static let vmf1Magic = Data("VMF1".utf8)
    private static let elfMagic = Data([0x7F, 0x45, 0x4C, 0x46])
    private static let shebangMagic = Data("#!".utf8)

    // MARK: - Validation (Red-Team #19, #20)

    static func validateProgram(
        _ data: Data,
        name: String,
        sourceDir: URL?,
        expectedArch: String?,
        isEmulator: Bool,
        deployedBackendURL: String? = nil
    ) throws -> String {
        let cleanName = try CapabilityPathValidator.validateAppName(name)
        guard !data.isEmpty else {
            throw CapabilityError.invalidArgument("Program payload for '\(cleanName)' is empty.")
        }

        let isVBDL = data.starts(with: vbdl1Magic)
        if isVBDL {
            guard isEmulator else {
                throw CapabilityError.invalidArgument("VBDL1 archives can only be installed on the VioletOS emulator.")
            }
            return cleanName
        }

        // Manifest verification: check source/manifest.txt when source directory exists,
        // or validate the inline VMF1 envelope for standalone pre-built binaries (Red-Team #19).
        if let sourceDir, FileManager.default.fileExists(atPath: sourceDir.path) {
            do {
                try AppManifest.check(program: data, source: sourceDir)
            } catch {
                throw CapabilityError.invalidArgument(
                    "The install file does not match the app's manifest.txt. Rebuild and install the output printed by the builder."
                )
            }
        } else if data.suffix(4) == vmf1Magic {
            try validateInlineVMF1(data)
        }

        let isPython = data.starts(with: shebangMagic)
        if isPython, data.range(of: Data("@VIOLET_APP_BASE_URL@".utf8)) != nil {
            throw CapabilityError.invalidArgument(
                "The built Python app still contains @VIOLET_APP_BASE_URL@. Set backend_url.txt or embed the HTTPS URL and rebuild."
            )
        }

        if let deployedBackendURL,
           let host = URL(string: deployedBackendURL)?.host,
           data.range(of: Data(host.utf8)) == nil {
            throw CapabilityError.invalidArgument(
                "The built app does not include the deployed backend URL (\(deployedBackendURL)). Embed the URL in the app and rebuild."
            )
        }

        // Validate ELF architecture (aarch64 vs aarch32) before shipping (Red-Team #20).
        let (cleanProgram, _) = EmulatorVBDL1.stripVMF1Trailer(data)
        if cleanProgram.starts(with: elfMagic) {
            try validateELFArchitecture(cleanProgram, expectedArch: expectedArch, isEmulator: isEmulator)
        }

        return cleanName
    }

    static func validateInlineVMF1(_ program: Data) throws {
        guard program.suffix(4) == vmf1Magic else { return }
        guard program.count >= 6 else {
            throw CapabilityError.invalidArgument("Truncated VMF1 manifest trailer.")
        }
        let lenOffset = program.count - 6
        let manifestLen = Int(program[lenOffset]) | (Int(program[lenOffset + 1]) << 8)
        guard manifestLen <= lenOffset, lenOffset - manifestLen > 0 else {
            throw CapabilityError.invalidArgument("Malformed VMF1 manifest length in standalone binary.")
        }
        let manifestSlice = Data(program[(lenOffset - manifestLen)..<lenOffset])
        guard let text = String(data: manifestSlice, encoding: .utf8) else {
            throw CapabilityError.invalidArgument("Standalone VMF1 manifest is not valid UTF-8.")
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let field = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            if field.isEmpty { continue }
            guard let colon = field.firstIndex(of: ":"),
                  !field[..<colon].trimmingCharacters(in: .whitespaces).isEmpty else {
                throw CapabilityError.invalidArgument("Invalid inline VMF1 manifest entry: '\(field)'.")
            }
        }
    }

    static func validateELFArchitecture(_ elf: Data, expectedArch: String?, isEmulator: Bool) throws {
        guard elf.count >= 52 else {
            throw CapabilityError.invalidArgument("Truncated ELF header.")
        }
        guard elf[5] == 1 else {
            throw CapabilityError.invalidArgument("Unsupported ELF endianness (little-endian required).")
        }
        let eClass = elf[4]
        let eMachine = UInt16(elf[18]) | (UInt16(elf[19]) << 8)
        let detectedArch: String
        if eClass == 2 && eMachine == 183 {
            detectedArch = "aarch64"
        } else if eClass == 1 && eMachine == 40 {
            detectedArch = "aarch32"
        } else {
            throw CapabilityError.invalidArgument("Unsupported ELF architecture (EI_CLASS=\(eClass), e_machine=\(eMachine)).")
        }

        if let expected = expectedArch?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expected.isEmpty,
           detectedArch != expected {
            throw CapabilityError.invalidArgument(
                "Binary is compiled for \(detectedArch), but target phone requires \(expected)."
            )
        }

        if isEmulator {
            guard detectedArch == "aarch64" else {
                throw CapabilityError.invalidArgument("VioletOS emulator requires aarch64 binaries, got \(detectedArch).")
            }
            try EmulatorCPIO.validateAArch64ELF(elf)
        } else if detectedArch == "aarch64" {
            // Check header bounds & W^X for aarch64 physical phone binaries without blocking dev non-PIE if configured.
            try validateELFWX(elf, is64Bit: true)
        } else {
            try validateELFWX(elf, is64Bit: false)
        }
    }

    private static func validateELFWX(_ elf: Data, is64Bit: Bool) throws {
        if is64Bit {
            guard elf.count >= 64 else {
                throw CapabilityError.invalidArgument("Truncated ELF64 header.")
            }
            let ePhoff = loadLE64(elf, at: 32)
            let ePhentsize = UInt64(loadLE16(elf, at: 54))
            let ePhnum = UInt64(loadLE16(elf, at: 56))
            guard ePhnum > 0, ePhentsize >= 56 else {
                throw CapabilityError.invalidArgument("Invalid ELF64 program headers.")
            }
            let (tableBytes, mulOverflow) = ePhentsize.multipliedReportingOverflow(by: ePhnum)
            let (tableEnd, addOverflow) = ePhoff.addingReportingOverflow(tableBytes)
            guard !mulOverflow, !addOverflow, tableEnd <= UInt64(elf.count) else {
                throw CapabilityError.invalidArgument("ELF64 program header table out of bounds.")
            }
            for idx in 0..<Int(ePhnum) {
                let off = Int(ePhoff) + idx * Int(ePhentsize)
                let pType = loadLE32(elf, at: off)
                let pFlags = loadLE32(elf, at: off + 4)
                let pMemsz = loadLE64(elf, at: off + 40)
                if pType == 1 && pMemsz > 0 && (pFlags & 2) != 0 && (pFlags & 1) != 0 {
                    throw CPIOError.wxSegment
                }
            }
        } else {
            let ePhoff = UInt64(loadLE32(elf, at: 28))
            let ePhentsize = UInt64(loadLE16(elf, at: 42))
            let ePhnum = UInt64(loadLE16(elf, at: 44))
            guard ePhnum > 0, ePhentsize >= 32 else {
                throw CapabilityError.invalidArgument("Invalid ELF32 program headers.")
            }
            let (tableBytes, mulOverflow) = ePhentsize.multipliedReportingOverflow(by: ePhnum)
            let (tableEnd, addOverflow) = ePhoff.addingReportingOverflow(tableBytes)
            guard !mulOverflow, !addOverflow, tableEnd <= UInt64(elf.count) else {
                throw CapabilityError.invalidArgument("ELF32 program header table out of bounds.")
            }
            for idx in 0..<Int(ePhnum) {
                let off = Int(ePhoff) + idx * Int(ePhentsize)
                let pType = loadLE32(elf, at: off)
                let pMemsz = UInt64(loadLE32(elf, at: off + 20))
                let pFlags = loadLE32(elf, at: off + 24)
                if pType == 1 && pMemsz > 0 && (pFlags & 2) != 0 && (pFlags & 1) != 0 {
                    throw CPIOError.wxSegment
                }
            }
        }
    }

    // MARK: - Workspace Sync (Red-Team #12, #20)

    /// Syncs a built app's sources and raw built artifact from a staging/build folder (e.g. `mac-builds/`)
    /// into the target phone's workspace (`python/<name>`, `target/python/<name>`, `.ppm`).
    /// Never writes `VBDL1`-wrapped bytes into `target/python/`.
    static func syncBuiltAppToWorkspace(
        name: String,
        from sourceFolder: URL,
        to targetWorkspace: URL,
        builtBinaryURL: URL? = nil
    ) async throws -> SyncedWorkspaceArtifact {
        let cleanName = try CapabilityPathValidator.validateAppName(name)
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let srcFolderStd = sourceFolder.standardizedFileURL
            let dstWorkspaceStd = targetWorkspace.standardizedFileURL

            let srcBinary = (builtBinaryURL ?? srcFolderStd.appendingPathComponent("target/python/\(cleanName)")).standardizedFileURL
            guard fm.fileExists(atPath: srcBinary.path) else {
                throw CapabilityError.notFound("Built output for '\(cleanName)' not found at \(srcBinary.path).")
            }
            let binaryHead = (try? Data(contentsOf: srcBinary, options: .mappedIfSafe)) ?? Data()
            guard !binaryHead.isEmpty else {
                throw CapabilityError.invalidArgument("Built output for '\(cleanName)' is empty.")
            }
            // Red-Team #20: NEVER store VBDL1-wrapped bytes inside target/python/ or target/agent-out/.
            guard !binaryHead.starts(with: vbdl1Magic) else {
                throw CapabilityError.invalidArgument("Refusing to store VBDL1-wrapped archive in workspace build output.")
            }

            let isPython = binaryHead.starts(with: shebangMagic)
            let dstSourceDir: URL?
            if isPython {
                let srcPyDir = srcFolderStd.appendingPathComponent("python/\(cleanName)", isDirectory: true)
                let dstPyDir = dstWorkspaceStd.appendingPathComponent("python/\(cleanName)", isDirectory: true)
                if srcFolderStd != dstWorkspaceStd, fm.fileExists(atPath: srcPyDir.path) {
                    try fm.createDirectory(at: dstPyDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dstPyDir.path) {
                        try fm.removeItem(at: dstPyDir)
                    }
                    try fm.copyItem(at: srcPyDir, to: dstPyDir)
                }
                dstSourceDir = fm.fileExists(atPath: dstPyDir.path) ? dstPyDir : nil
            } else {
                let srcRustDir = srcFolderStd.appendingPathComponent("apps/\(cleanName)", isDirectory: true)
                let dstRustDir = dstWorkspaceStd.appendingPathComponent("apps/\(cleanName)", isDirectory: true)
                if srcFolderStd != dstWorkspaceStd, fm.fileExists(atPath: srcRustDir.path) {
                    try fm.createDirectory(at: dstRustDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dstRustDir.path) {
                        try fm.removeItem(at: dstRustDir)
                    }
                    try fm.copyItem(at: srcRustDir, to: dstRustDir)
                }
                dstSourceDir = fm.fileExists(atPath: dstRustDir.path) ? dstRustDir : nil
            }

            let dstBinary = isPython
                ? dstWorkspaceStd.appendingPathComponent("target/python/\(cleanName)")
                : dstWorkspaceStd.appendingPathComponent("target/agent-out/\(cleanName)")
            if srcBinary != dstBinary {
                try fm.createDirectory(at: dstBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dstBinary.path) {
                    try fm.removeItem(at: dstBinary)
                }
                try fm.copyItem(at: srcBinary, to: dstBinary)
            }

            if isPython {
                let srcPPM = srcFolderStd.appendingPathComponent("target/python/\(cleanName).ppm")
                let dstPPM = dstWorkspaceStd.appendingPathComponent("target/python/\(cleanName).ppm")
                if srcPPM != dstPPM, fm.fileExists(atPath: srcPPM.path) {
                    try fm.createDirectory(at: dstPPM.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dstPPM.path) {
                        try fm.removeItem(at: dstPPM)
                    }
                    try fm.copyItem(at: srcPPM, to: dstPPM)
                }
            }

            return SyncedWorkspaceArtifact(sourceDir: dstSourceDir, binaryURL: dstBinary, isPython: isPython)
        }.value
    }

    /// Stages a pre-built standalone binary into a phone's workspace (`target/python/<name>` or `target/agent-out/<name>`).
    /// Never writes VBDL1 bytes into `target/python/`.
    static func stageStandaloneBinary(
        name: String,
        fileURL: URL,
        into workspace: URL,
        expectedArch: String?,
        isEmulator: Bool
    ) async throws -> (url: URL, data: Data, isPython: Bool) {
        let cleanName = try CapabilityPathValidator.validateAppName(name)
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard fm.fileExists(atPath: fileURL.path) else {
                throw CapabilityError.notFound("Could not find the built app file for '\(cleanName)'.")
            }
            let data = try Data(contentsOf: fileURL)
            _ = try validateProgram(
                data,
                name: cleanName,
                sourceDir: nil,
                expectedArch: expectedArch,
                isEmulator: isEmulator
            )
            let isVBDL = data.starts(with: vbdl1Magic)
            let isPython = data.starts(with: shebangMagic)
            // Never place VBDL1 archives into target/python/ (Red-Team #20).
            let subdir = isPython ? "python" : (isVBDL ? "vbdl" : "agent-out")
            let dest = workspace.appendingPathComponent("target/\(subdir)/\(cleanName)").standardizedFileURL
            if fileURL.standardizedFileURL != dest {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.copyItem(at: fileURL, to: dest)
            }
            return (dest, data, isPython)
        }.value
    }

    // MARK: - Unified Target-Routed Deployment

    static func deploy(
        _ request: DeployRequest,
        on tenant: AgentModel,
        completion: @escaping (Bool, String) -> Void
    ) {
        Task { @MainActor in
            await deployOnMain(request, on: tenant, completion: completion)
        }
    }

    @MainActor
    private static func deployOnMain(
        _ request: DeployRequest,
        on tenant: AgentModel,
        completion: @escaping (Bool, String) -> Void
    ) async {
        let isEmulator = tenant.phone?.isEmulator == true
        let cleanName: String
        do {
            cleanName = try validateProgram(
                request.binaryData,
                name: request.name,
                sourceDir: request.sourceDirectory,
                expectedArch: tenant.phoneArch,
                isEmulator: isEmulator,
                deployedBackendURL: request.deployedBackendURL
            )
        } catch {
            completion(false, error.localizedDescription)
            return
        }

        let isVBDL = request.binaryData.starts(with: vbdl1Magic)
        let isPython = request.binaryData.starts(with: shebangMagic)
        let allowRAMBypass = CommandLine.arguments.contains("--wait-direct")

        // Physical Fogona handset: SOLE path is PhoneLink. NEVER touch Emulator or ramInspector.
        guard isEmulator, !allowRAMBypass else {
            Task { @MainActor in
                if isPython {
                    try? await tenant.ensureFontIfPossible()
                }
                let artifact = MissionBuild.Artifact(name: cleanName, title: request.title)
                tenant.installViaPhoneLink(
                    artifact,
                    data: request.binaryData,
                    args: [:],
                    fromBuilder: request.fromBuilder,
                    delivery: request.deliveryToken,
                    launchOnSuccess: request.launch,
                    completion: completion
                )
            }
            return
        }

        // Emulator path: ensure Python + Violet text font once per disk for Python #! apps,
        // then deploy over fast shared-RAM VBDL1 on ramTransferLane when attached.
        Task { @MainActor in
            if isPython {
                do {
                    try await AppDelegate.shared.ensureEmulatorPythonAndFont()
                } catch {
                    completion(false, error.localizedDescription)
                    return
                }
            }

            if Emulator.shared.ramInspector.isAttached {
                tenant.missionDeliversDirectly(request.deliveryToken)
                let context = CapabilityExecutionContext(
                    caller: .ui,
                    supportDirectory: Emulator.shared.supportDirectory,
                    activeWorkspace: tenant.workspace,
                    localRepo: AppDelegate.shared.effectiveLocalRepo,
                    activePhoneKey: tenant.phone?.key,
                    isEmulatorTarget: true
                )

                var bundlePath: String?
                var binaryPath: String?
                var dataBase64: String?
                if let url = request.binaryURL,
                   (try? CapabilityPathValidator.validateReadableFile(
                        at: url.path,
                        maxBytes: 128 * 1024 * 1024,
                        context: context.pathValidatorContext,
                        label: "appBinary"
                    )) != nil {
                    if isVBDL {
                        bundlePath = url.path
                    } else {
                        binaryPath = url.path
                    }
                } else {
                    dataBase64 = request.binaryData.base64EncodedString()
                }

                let shouldLaunch = request.launch && tenant.online
                let input = AppInstallInput(
                    name: cleanName,
                    title: request.title,
                    bundlePath: bundlePath,
                    binaryPath: binaryPath,
                    dataBase64: dataBase64,
                    manifestPath: nil,
                    manifest: request.manifestText,
                    launch: shouldLaunch
                )

                let startedAt = Date()
                do {
                    let argsData = try JSONEncoder().encode(input)
                    let payload = try await Emulator.shared.coordinator.execute(
                        capability: .appsInstall,
                        argumentsData: argsData,
                        context: context
                    )
                    var launched = shouldLaunch
                    var rebooted = false
                    if case .json(let jsonData) = payload,
                       let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
                        launched = (obj["launched"] as? Bool) ?? shouldLaunch
                        rebooted = (obj["rebooted"] as? Bool) ?? false
                    }
                    let secs = Date().timeIntervalSince(startedAt)
                    AppDelegate.shared.syncEmulatorInstalledApp(
                        name: cleanName,
                        title: request.title,
                        workspace: tenant.workspace,
                        artifactURL: request.binaryURL,
                        bytes: request.binaryData.count
                    )
                    tenant.recordPipelineInstallSuccess(
                        name: cleanName,
                        title: request.title,
                        bytes: request.binaryData.count,
                        elapsedSeconds: secs,
                        fromBuilder: request.fromBuilder
                    )
                    let msg: String
                    if rebooted {
                        msg = "Updated \(request.title) in the emulator system image and rebooted."
                    } else {
                        msg = "Installed \(request.title) on the emulator.\(launched ? " Opened on screen." : " It has an icon on the Home screen.")"
                    }
                    completion(true, msg)
                } catch {
                    completion(false, error.localizedDescription)
                }
                return
            }

            // Fallback to PhoneLink only when emulator RAM is not attached.
            let artifact = MissionBuild.Artifact(name: cleanName, title: request.title)
            tenant.installViaPhoneLink(
                artifact,
                data: request.binaryData,
                args: [:],
                fromBuilder: request.fromBuilder,
                delivery: request.deliveryToken,
                launchOnSuccess: request.launch,
                completion: completion
            )
        }
    }

    // MARK: - Little-Endian ELF Helpers

    private static func loadLE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func loadLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func loadLE64(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(loadLE32(data, at: offset)) | (UInt64(loadLE32(data, at: offset + 4)) << 32)
    }
}
