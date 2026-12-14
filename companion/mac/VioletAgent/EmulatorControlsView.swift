// Studio-styled emulator controls integrated into PhonePanel + the Controls inspector sheet
// (OS layer badge & swap, stock reset, factory disk reset, tabbed live logs, and control socket info).
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct EmulatorLayerBadge: View {
    let status: EmulatorOSStatus

    private var label: String {
        switch status.layer {
        case .stock: return "Stock OS"
        case .override: return "Custom OS"
        case .checkout: return "Checkout"
        }
    }

    private var fill: Color {
        switch status.layer {
        case .stock: return Violet.fill
        case .override: return Violet.chosenTile
        case .checkout: return Violet.fill
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if status.stockUpdateAvailable {
                Circle()
                    .fill(Violet.live)
                    .frame(width: 5, height: 5)
            }
            Text(label)
                .font(Violet.text(10.5).weight(.medium))
                .foregroundStyle(status.layer == .override ? Violet.onChosenTile : Violet.inkSoft)
        }
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Violet.pill.fill(fill))
        .help(status.stockUpdateAvailable ? "A newer bundled Stock OS is available in this app." : label)
    }
}

struct EmulatorTwinBadge: View {
    let generation: UInt64

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Violet.live)
                .frame(width: 5, height: 5)
            Text("Mirrored")
                .font(Violet.text(10.5).weight(.medium))
                .foregroundStyle(Violet.onChosenTile)
        }
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Violet.pill.fill(Violet.chosenTile))
        .help("Preview is mirroring your physical Violet phone (generation \(generation)).")
        .accessibilityLabel("Mirrored, generation \(generation)")
        .accessibilityIdentifier("phone_twin.mode_badge")
    }
}

struct EmulatorAccelBadge: View {
    let accel: EmulatorAccelerator
    let degraded: Bool
    let reason: String?

    private var label: String {
        switch accel {
        case .hvf: return "HVF"
        case .tcg: return degraded ? "TCG Fallback" : "TCG"
        }
    }

    private var fill: Color {
        if degraded && accel == .tcg {
            return Violet.problemTile
        }
        switch accel {
        case .hvf: return Violet.chosenTile
        case .tcg: return Violet.fill
        }
    }

    private var foreground: Color {
        if degraded && accel == .tcg {
            return Violet.problemInk
        }
        switch accel {
        case .hvf: return Violet.onChosenTile
        case .tcg: return Violet.inkSoft
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(accel == .hvf ? Color.green : (degraded ? Violet.problemInk : Violet.inkFaint))
                .frame(width: 5, height: 5)
            Text(label)
                .font(Violet.text(10.5).weight(.medium))
                .foregroundStyle(foreground)
        }
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Violet.pill.fill(fill))
        .help(reason ?? accel.description)
    }
}

struct EmulatorAccelFallbackBanner: View {
    let reason: String
    let busy: Bool
    let retryHVF: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "bolt.slash.fill")
                .font(.system(size: 12))
                .foregroundStyle(Violet.problemInk)
            VStack(alignment: .leading, spacing: 2) {
                Text("HVF Unavailable — Running TCG")
                    .font(Violet.text(11.5).weight(.medium))
                    .foregroundStyle(Violet.problemInk)
                Text(reason)
                    .font(Violet.text(11))
                    .foregroundStyle(Violet.ink)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button("Retry HVF", action: retryHVF)
                .buttonStyle(Pill(kind: .raised, height: 24))
                .disabled(busy)
                .accessibilityIdentifier("emulator.controls.hvf.retry")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Violet.problemTile)
        )
    }
}

struct EmulatorFallbackBanner: View {
    let reason: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Violet.problemInk)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Reverted to Safe OS")
                    .font(Violet.text(11.5).weight(.medium))
                    .foregroundStyle(Violet.problemInk)
                Text(reason)
                    .font(Violet.text(11))
                    .foregroundStyle(Violet.ink)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Violet.problemInk)
            }
            .buttonStyle(.plain)
            .help("Dismiss notice")
            .accessibilityIdentifier("emulator.fallback_banner.dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Violet.problemTile)
        )
        .accessibilityIdentifier("emulator.fallback_banner")
    }
}

struct EmulatorQuickControlsRow: View {
    @ObservedObject var emulator: Emulator
    @Binding var typing: Bool
    @Binding var problem: String?
    @State private var text = ""
    @State private var copied = false
    @State private var inserting = false
    @State private var screenshotOptions = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 8) {
            if typing {
                HStack(spacing: 6) {
                    TextField("Type in Preview", text: $text)
                        .textFieldStyle(.plain).font(Violet.text(13))
                        .focused($focused)
                        // Wait for the field to join the window before transferring focus from chat.
                        .task { await Task.yield(); if typing && !Task.isCancelled { focused = true } }
                        .disabled(inserting)
                        .onSubmit { insert() }
                        .onExitCommand { typing = false }
                        .accessibilityIdentifier("phone_panel.quick_text")
                    Button(action: insert) {
                        Text(text.isEmpty ? "Enter" : "Insert").font(Violet.text(12).weight(.medium)).frame(height: 26)
                    }
                    .buttonStyle(.plain)
                    .help(text.isEmpty ? "Press Return in Preview" : "Insert text in Preview")
                    .accessibilityIdentifier("phone_panel.quick_text_send")
                    .disabled(inserting)
                    Button { typing = false } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("Close text entry")
                    .disabled(inserting)
                }
                .foregroundStyle(Violet.ink)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 10).fill(Violet.fill))
            }
            HStack(spacing: 2) {
                Button {
                    Task {
                        do { _ = try await emulator.runUICapability(.inputHome); typing = false }
                        catch { problem = "Couldn’t open Home. Try restarting Preview." }
                    }
                } label: { tool("Home", "house") }
                .help("Go to Home in Preview")
                .accessibilityIdentifier("emulator.quick.home")
                Button { screenshotOptions = true } label: {
                    tool(copied ? "Copied" : "Screenshot", copied ? "checkmark" : "camera")
                }
                .popover(isPresented: $screenshotOptions) {
                    VStack(alignment: .leading, spacing: 6) {
                        Button { screenshotOptions = false; copyScreenshot() } label: {
                            Label("Copy Screenshot", systemImage: "doc.on.doc")
                        }
                        Button { screenshotOptions = false; saveScreenshot() } label: {
                            Label("Save Screenshot…", systemImage: "arrow.down.to.line")
                        }
                    }
                    .buttonStyle(Pill(height: 30)).padding(10)
                }
                .accessibilityIdentifier("phone_panel.screenshot")
                .help("Copy or save a screenshot of Preview")
            }
            .buttonStyle(.plain)
        }
    }

    private func tool(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).frame(height: 19)
            Text(title).font(Violet.text(12).weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(Violet.inkSoft)
        .frame(maxWidth: .infinity, minHeight: 34)
        .contentShape(Rectangle())
    }

    private func insert() {
        guard !inserting else { return }
        let draft = text
        inserting = true
        Task { @MainActor in
            defer { inserting = false; focused = true }
            do {
                let result = try await (draft.isEmpty
                    ? emulator.sendKey(code: EmulatorShmRing.keyHidBase | 0x28)
                    : emulator.sendText(draft))
                if result.ok {
                    if draft == text { text = "" }
                } else { problem = "Preview couldn’t accept the input. Check the selected field." }
            } catch { problem = "Preview isn’t ready for typing yet. Try again in a moment." }
        }
    }

    private func copyScreenshot() {
        guard let png = emulator.captureScreenshotPNG() else { problem = "No screen available yet."; return }
        let pb = NSPasteboard.general
        pb.clearContents()
        guard pb.setData(png, forType: .png) else { problem = "Couldn’t copy the screenshot."; return }
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func saveScreenshot() {
        guard let png = emulator.captureScreenshotPNG() else { problem = "No screen available yet."; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Violet Preview.png"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do { try png.write(to: dest, options: .atomic) }
        catch { problem = error.localizedDescription }
    }
}

struct EmulatorControlsView: View {
    enum LogTab: String, CaseIterable, Identifiable {
        case serial, runtime, qemu, host, agent
        var id: String { rawValue }
        var label: String {
            switch self {
            case .serial: return "Serial"
            case .runtime: return "Runtime"
            case .qemu: return "QEMU"
            case .host: return "Host"
            case .agent: return "Agent"
            }
        }
    }

    @ObservedObject var emulator: Emulator
    @ObservedObject var diagnostics: EmulatorDiagnostics
    let close: () -> Void

    init(emulator: Emulator, close: @escaping () -> Void) {
        self.emulator = emulator
        self.diagnostics = emulator.diagnostics
        self.close = close
    }

    @State private var selectedLog: LogTab = .serial
    @State private var logText = ""
    @State private var actionStatus: String?
    @State private var actionIsError = false
    @State private var busy = false
    @State private var confirmFactoryReset = false
    @State private var copiedSocket = false
    @State private var autoRefreshLogs = true
    @State private var injectText = ""
    @State private var installedAppNames: [String] = []
    @State private var hotswapApps: [String] = []
    @State private var hotswapTargetApp = "home"
    @State private var hotswapWatchedURL: URL?
    @State private var autoSwapEnabled = false
    @State private var watchedLastMtime: Date?
    @State private var watchedLastSize: Int?
    @State private var hotswapInFlight = false
    @State private var toolchainStatusText = HermeticToolchain.shared.statusLine
    @State private var osComponents: [String] = []
    @State private var selectedComponent = "home"
    @State private var osFiles: [String] = []
    @State private var selectedFile = "src/main.rs"
    @State private var componentSource = ""
    @State private var loadedComponentSource = ""
    @State private var workspaceHasDirtySources = false
    @State private var hotswapTargetHasDirtySource = false
    private let logTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()
    private let watchTimer = Timer.publish(every: 0.35, on: .main, in: .common).autoconnect()

    private var status: EmulatorOSStatus { emulator.osStatus }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            if let fallback = status.bootState.lastFallbackReason, !emulator.watchdogBannerDismissed {
                EmulatorFallbackBanner(reason: fallback) {
                    emulator.watchdogBannerDismissed = true
                }
            }
            if let rollbackNotice = emulator.hotswapRollbackNotice {
                EmulatorFallbackBanner(reason: rollbackNotice) {
                    emulator.clearHotSwapNotice()
                }
            }

            if let hvfReason = emulator.accelFallbackReason {
                EmulatorAccelFallbackBanner(reason: hvfReason, busy: busy) {
                    runAction {
                        try await emulator.retryWithHVF()
                        return "Retrying emulator boot with HVF..."
                    }
                }
            }

            if let bannerText = actionStatus ?? emulator.lastActionError {
                let isErr = actionStatus != nil ? actionIsError : true
                HStack(spacing: 8) {
                    Image(systemName: isErr ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isErr ? Violet.problemInk : Violet.live)
                    Text(bannerText)
                        .font(Violet.text(12.5))
                        .foregroundStyle(isErr ? Violet.problemInk : Violet.ink)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isErr ? Violet.problemTile : Violet.fill)
                )
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    shmControlCard
                    audioControlCard
                    hotSwapCard
                    osLayerCard
                    osComponentStudioCard
                    logsCard
                    developerSocketCard
                }
                .padding(.bottom, 4)
            }
        }
        .padding(22)
        .frame(width: 680, height: min(690, (NSScreen.main?.visibleFrame.height ?? 820) - 130))
        .background(Violet.ground)
        .onAppear {
            emulator.refreshOSStatus()
            reloadHotSwapApps()
            toolchainStatusText = HermeticToolchain.shared.statusLine
            loadOSStudio()
            refreshWorkspaceDirtyState()
            reloadLogs()
            refreshShmApps()
            emulator.beginObservingDiagnostics()
        }
        .onDisappear {
            emulator.endObservingDiagnostics()
        }
        .onChange(of: hotswapTargetApp) { _, _ in refreshWorkspaceDirtyState() }
        .onChange(of: selectedComponent) { _, _ in loadFilesForSelectedComponent() }
        .onChange(of: selectedFile) { _, _ in loadSelectedFileSource() }
        .onChange(of: selectedLog) { _, _ in reloadLogs() }
        .onReceive(logTimer) { _ in
            if autoRefreshLogs { reloadLogs() }
        }
        .onReceive(watchTimer) { _ in
            checkWatchedBinaryRebuild()
        }
        .alert("Factory Reset Emulator Disk?", isPresented: $confirmFactoryReset) {
            Button("Factory Reset Disk", role: .destructive) {
                runAction {
                    let data = try JSONEncoder().encode(DiskResetInput(confirm: true, reboot: false))
                    _ = try await emulator.runUICapability(.diskReset, inputData: data)
                    return "Emulator disk, installed apps, and /data were reset. Start the emulator to re-provision."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently erases emulator.disk, installed user apps, /data, and emulator pairing keys. Custom OS overrides in os/override are kept.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("Developer Tools")
                        .font(Violet.display(22))
                        .foregroundStyle(Violet.ink)
                    EmulatorLayerBadge(status: status)
                    EmulatorAccelBadge(
                        accel: emulator.activeAccelerator,
                        degraded: emulator.accelFallbackReason != nil,
                        reason: emulator.accelFallbackReason
                    )
                }
                HStack(spacing: 8) {
                    Circle()
                        .fill(emulator.state == .running ? Color.green : (emulator.on ? Violet.live : Violet.inkFaint))
                        .frame(width: 7, height: 7)
                    Text("State: \(emulator.stateName)")
                        .font(Violet.text(12))
                        .foregroundStyle(Violet.inkSoft)
                    if let pw = diagnostics.powerState {
                        Text("· Battery \(pw.batteryPercent)%")
                            .font(Violet.text(12).monospacedDigit())
                            .foregroundStyle(Violet.inkSoft)
                    }
                    if let cmps = diagnostics.compositorTelemetry, cmps.frames > 0 {
                        let fpsSuffix = emulator.pollFPS >= 1 ? " · \(Int(emulator.pollFPS.rounded())) fps" : ""
                        Text(String(format: "· %u frames (avg %.1f ms, max %.1f ms)%@", cmps.frames, cmps.avgFrameMs, cmps.maxFrameMs, fpsSuffix))
                            .font(Violet.text(12).monospacedDigit())
                            .foregroundStyle(Violet.inkSoft)
                    } else if emulator.pollFPS >= 1 {
                        Text("· \(Int(emulator.pollFPS.rounded())) fps")
                            .font(Violet.text(12).monospacedDigit())
                            .foregroundStyle(Violet.inkSoft)
                    }
                }
            }
            Spacer()
            if busy {
                ProgressView().controlSize(.small)
            }
            Button("Done", action: close)
                .buttonStyle(Pill(kind: .dark, height: 30))
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("emulator.controls.done")
        }
    }

    private var shmControlCard: some View {
        let shm = emulator.ramInspector.shmRing
        let t = diagnostics.shmTelemetry
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Caps("UNIFIED SHARED-MEMORY RING (VSHM)")
                Spacer()
                Text(shm.isGuestReady ? "Ready · Epoch \(t?.bootEpoch ?? 1)" : (shm.isDisplayReady ? "Display ready" : "Inactive"))
                    .font(Violet.text(11.5).monospacedDigit())
                    .foregroundStyle(shm.isGuestReady ? Violet.live : Violet.inkSoft)
            }

            if let t {
                HStack(spacing: 8) {
                    shmBadge(t.locked ? "Locked" : "Unlocked", active: t.locked)
                    shmBadge(t.asleep ? "Asleep" : "Awake", active: t.asleep)
                    shmBadge(t.agentPaired ? "Paired" : "Unpaired", active: !t.agentPaired)
                    shmBadge("Mode: \(t.modeName.isEmpty ? "boot" : t.modeName)", active: false)
                    if !t.fgApp.isEmpty {
                        shmBadge("App: \(t.fgApp)", active: true)
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("Inject text into phone app (VSHM)…", text: $injectText)
                    .textFieldStyle(.roundedBorder)
                    .font(Violet.text(12))
                    .onSubmit { sendTextFromControls(newline: true) }
                    .accessibilityIdentifier("emulator.controls.shm.text_input")

                Button("Send") { sendTextFromControls(newline: false) }
                    .buttonStyle(Pill(kind: .dark, height: 26))
                    .disabled(busy || !shm.isGuestReady || injectText.isEmpty)
                    .accessibilityIdentifier("emulator.controls.shm.send")

                Button("⏎") { sendKeyFromControls(EmulatorShmRing.keyHidBase | 0x28, label: "Enter") }
                    .buttonStyle(Pill(kind: .plain, height: 26))
                    .disabled(busy || !shm.isGuestReady)

                Button("⌫") { sendKeyFromControls(EmulatorShmRing.keyHidBase | 0x2a, label: "Backspace") }
                    .buttonStyle(Pill(kind: .plain, height: 26))
                    .disabled(busy || !shm.isGuestReady)
            }

            HStack(spacing: 6) {
                ForEach(["home", "calculator", "settings", "notes", "store"], id: \.self) { app in
                    Button(app.capitalized) {
                        runAction {
                            let res = try await emulator.launchApp(name: app)
                            return "Launched \(res ?? app) via VSHM"
                        }
                    }
                    .buttonStyle(Pill(kind: .plain, height: 26))
                    .disabled(busy || !shm.isGuestReady)
                }

                Spacer()

                Button("Sleep/Lock") {
                    runAction {
                        _ = emulator.pressPowerKey(holdMs: 120)
                        return "Toggled power/lock via VSHM"
                    }
                }
                .buttonStyle(Pill(kind: .plain, height: 26))
                .disabled(busy || !shm.isGuestReady)
                .accessibilityIdentifier("emulator.controls.shm.lock")

                Button("Wake") {
                    runAction {
                        _ = emulator.wake()
                        return "Woke screen via VSHM"
                    }
                }
                .buttonStyle(Pill(kind: .plain, height: 26))
                .disabled(busy || !emulator.on)
                .accessibilityIdentifier("emulator.controls.shm.wake")
            }

            if !installedAppNames.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("Apps:")
                            .font(Violet.text(11))
                            .foregroundStyle(Violet.inkSoft)
                        ForEach(installedAppNames, id: \.self) { app in
                            Button(app) {
                                runAction {
                                    let res = try await emulator.launchApp(name: app)
                                    return "Launched \(res ?? app) via VSHM"
                                }
                            }
                            .buttonStyle(Pill(kind: .plain, height: 22))
                            .disabled(busy || !shm.isGuestReady)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var audioControlCard: some View {
        let t = emulator.audioTelemetry
        let statusLabel: String = {
            switch t.state {
            case .playing: return "Playing · 48 kHz"
            case .idlePaused: return "Idle (0% CPU)"
            case .mutedDrain: return "Muted · Draining"
            case .vmPaused: return "VM Paused"
            case .waitingForGuest: return "Waiting for Guest"
            case .detached: return "Detached"
            }
        }()
        let statusColor = (t.state == .playing) ? Violet.live : (t.muted ? Violet.problemInk : Violet.inkSoft)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Caps("SHARED-MEMORY AUDIO (VAUD)")
                Spacer()
                Text(statusLabel)
                    .font(Violet.text(11.5).monospacedDigit())
                    .foregroundStyle(statusColor)
            }

            HStack(spacing: 10) {
                Button {
                    emulator.toggleAudioMuted()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: emulator.audioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(emulator.audioMuted ? "Unmute" : "Mute")
                    }
                }
                .buttonStyle(Pill(kind: emulator.audioMuted ? .dark : .plain, height: 26))
                .accessibilityIdentifier("emulator.controls.audio.mute")

                Image(systemName: "speaker.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Violet.inkSoft)

                Slider(
                    value: Binding(
                        get: { Double(emulator.audioVolume) },
                        set: { emulator.setAudioVolume(Float($0)) }
                    ),
                    in: 0.0...1.0
                )
                .disabled(emulator.audioMuted)
                .accessibilityIdentifier("emulator.controls.audio.volume")

                Text("\(Int((emulator.audioVolume * 100.0).rounded()))%")
                    .font(Violet.text(11.5).monospacedDigit())
                    .foregroundStyle(Violet.inkSoft)
                    .frame(width: 36, alignment: .trailing)
            }

            HStack(spacing: 8) {
                shmBadge(t.guestOutputOn ? "Guest On (Vol \(t.guestVolume))" : "Guest Off", active: t.guestOutputOn)
                shmBadge(t.guestStreamActive ? "Stream Active" : "Stream Idle", active: t.guestStreamActive)
                shmBadge("Lead: \(t.unreadFrames) fr", active: t.unreadFrames > 0)
                shmBadge("UR \(t.underruns) · OR \(t.overruns)", active: t.underruns > 0 || t.overruns > 0)
                Spacer()
                ProgressView(value: Double(min(1.0, max(0.0, t.rmsLevel))), total: 1.0)
                    .frame(width: 72)
                    .help("Output RMS level")
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var hotSwapCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Caps("LIVE RAM HOT-SWAP (VHSP)")
                Spacer()
                Text(diagnostics.vhspReady ? "VHSP Ready" : (emulator.on ? "Waiting for Guest VHSP" : "Emulator Off"))
                    .font(Violet.text(11.5))
                    .foregroundStyle(diagnostics.vhspReady ? Violet.live : Violet.inkSoft)
            }

            HStack(spacing: 10) {
                Text("Target App")
                    .font(Violet.text(12))
                    .foregroundStyle(Violet.inkSoft)
                    .frame(width: 96, alignment: .leading)
                Picker("Target App", selection: $hotswapTargetApp) {
                    ForEach(availableHotSwapApps, id: \.self) { app in
                        Text(app).tag(app)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 180, alignment: .leading)
                .accessibilityIdentifier("emulator.controls.hotswap.target")
                Spacer()
                Toggle("Auto-Swap on Rebuild", isOn: $autoSwapEnabled)
                    .toggleStyle(.switch)
                    .font(Violet.text(12))
                    .foregroundStyle(Violet.inkSoft)
                    .accessibilityIdentifier("emulator.controls.hotswap.autoswap")
                    .onChange(of: autoSwapEnabled) { _, enabled in
                        if enabled && hotswapWatchedURL == nil {
                            pickHotSwapELF(triggerSwapImmediately: false)
                            if hotswapWatchedURL == nil {
                                autoSwapEnabled = false
                            }
                        }
                    }
            }

            if let watched = hotswapWatchedURL {
                kvRow("Watched ELF", watched.path)
            }
            if let last = emulator.lastHotSwap {
                let outcome = last.rolledBack ? "Rolled Back" : (last.ok ? "Live" : last.statusLabel)
                kvRow("Last Swap", "\(last.appName) · \(outcome) · PID \(last.newPID)")
                kvRow(
                    "Timing",
                    String(
                        format: "Host %.2f ms · Swap %.2f ms · Frame %.2f ms%@",
                        last.hostMs,
                        last.guestSwapMs,
                        last.guestFirstFrameMs,
                        last.persisted ? " · Persisted" : ""
                    )
                )
                if !last.detail.isEmpty {
                    kvRow("Detail", last.detail)
                }
            }

            HStack(spacing: 8) {
                Button("Hot-Swap ELF…") {
                    pickHotSwapELF(triggerSwapImmediately: true)
                }
                .buttonStyle(Pill(kind: .raised, height: 28))
                .disabled(busy || hotswapInFlight || !diagnostics.vhspReady)
                .accessibilityIdentifier("emulator.controls.hotswap.apply")

                Button(hotswapWatchedURL == nil ? "Watch ELF…" : "Change Watched ELF…") {
                    pickHotSwapELF(triggerSwapImmediately: false)
                }
                .buttonStyle(Pill(kind: .plain, height: 28))
                .disabled(busy)
                .accessibilityIdentifier("emulator.controls.hotswap.watch")

                Button("Revert to Stock") {
                    let target = hotswapTargetApp
                    runAction {
                        let res = try await emulator.rollbackHotSwap(name: target, toStock: true)
                        reloadHotSwapApps()
                        loadOSStudio()
                        return "Reverted '\(res.appName)' to stock (\(res.detail.isEmpty ? res.statusLabel : res.detail))."
                    }
                }
                .buttonStyle(Pill(kind: .plain, height: 28))
                .disabled(busy || hotswapInFlight || (!diagnostics.vhspReady && status.layer != .override && !hotswapTargetHasDirtySource))

                .accessibilityIdentifier("emulator.controls.hotswap.rollback")

                Spacer()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private func shmBadge(_ text: String, active: Bool) -> some View {
        Text(text)
            .font(Violet.text(11).monospacedDigit())
            .foregroundStyle(active ? Violet.ink : Violet.inkSoft)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Violet.pill.fill(Violet.fill))
    }

    private func sendTextFromControls(newline: Bool) {
        let payload = injectText + (newline ? "\n" : "")
        guard !payload.isEmpty else { return }
        injectText = ""
        runAction {
            let res = try await emulator.sendText(payload)
            return String(format: "Injected %u input event(s) in %.2f ms", res.arg0, res.roundTripUs / 1000.0)
        }
    }

    private func sendKeyFromControls(_ code: UInt16, label: String) {
        runAction {
            let res = try await emulator.sendKey(code: code, action: 2)
            return String(format: "Sent %@ in %.2f ms", label, res.roundTripUs / 1000.0)
        }
    }

    private func refreshShmApps() {
        let inv = emulator.listAppsSync()
        installedAppNames = inv.apps.map(\.name).sorted()
    }

    private var availableHotSwapApps: [String] {
        var list = hotswapApps.isEmpty ? ["home"] : hotswapApps
        if !list.contains(hotswapTargetApp) {
            list.append(hotswapTargetApp)
        }
        return list
    }

    private var osLayerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Caps("OS LAYER & FIRMWARE")
                Spacer()
                Text(verificationBadge)
                    .font(Violet.text(11.5))
                    .foregroundStyle(Violet.inkSoft)
            }

            VStack(alignment: .leading, spacing: 6) {
                kvRow("Active Layer", layerDescription)
                kvRow("Accelerator", acceleratorDescription)
                if let timing = bootTimingDescription {
                    kvRow("Boot Timing", timing)
                }
                HStack(spacing: 10) {
                    Text("Accel Policy")
                        .font(Violet.text(12))
                        .foregroundStyle(Violet.inkSoft)
                        .frame(width: 96, alignment: .leading)
                    Picker("Accelerator Policy", selection: accelPolicyBinding) {
                        ForEach(EmulatorAccelPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                    .disabled(busy)
                    .accessibilityIdentifier("emulator.controls.hvf.policy")
                    Spacer()
                }
                .padding(.vertical, 2)
                if let ver = status.stockVersion, !ver.isEmpty {
                    kvRow("Stock Version", ver)
                }
                if let initPath = status.activeInitfsPath {
                    kvRow(
                        "initfs.cpio",
                        "\(URL(fileURLWithPath: initPath).lastPathComponent) · \(formatBytes(status.activeInitfsBytes)) · \(shortHash(status.activeInitfsSha256))"
                    )
                }
                if let imgPath = status.activeImagePath {
                    kvRow(
                        "qemu64.bin",
                        "\(URL(fileURLWithPath: imgPath).lastPathComponent) · \(formatBytes(status.activeImageBytes)) · \(shortHash(status.activeImageSha256))"
                    )
                }
                if let desc = status.overrideDescription, !desc.isEmpty {
                    kvRow("Override", desc)
                }
                if status.appsBound {
                    kvRow("Verified Boot", "/apps hash bound in VBM1")
                }
                HStack(alignment: .center, spacing: 8) {
                    Text("Toolchain")
                        .font(Violet.text(12))
                        .foregroundStyle(Violet.inkSoft)
                        .frame(width: 96, alignment: .leading)
                    Text(toolchainStatusText)
                        .font(Violet.text(12).monospacedDigit())
                        .foregroundStyle(Violet.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("toolchainStatusText")
                    Spacer()
                    Button("Verify") { verifyToolchain() }
                        .buttonStyle(Pill(kind: .plain, height: 24))
                        .disabled(busy)
                        .accessibilityLabel("Verify Toolchain")
                        .accessibilityIdentifier("verifyToolchainButton")
                }
                if status.stockUpdateAvailable {
                    Text("A newer Stock OS version is bundled in this app. Reset OS to Stock when ready to switch.")
                        .font(Violet.text(11.5))
                        .foregroundStyle(Violet.live)
                        .padding(.top, 2)
                }
            }

            HStack(spacing: 8) {
                Button("Apply initfs.cpio / OS Image…") { pickAndApplyOS() }
                    .buttonStyle(Pill(kind: .raised, height: 28))
                    .disabled(busy)
                    .accessibilityIdentifier("emulator.controls.apply_os")

                Button("Reset OS to Stock") {
                    runAction {
                        let data = try JSONEncoder().encode(OSResetInput(reboot: true))
                        let payload = try await emulator.runUICapability(.osReset, inputData: data)
                        let rebooted = Self.boolField("rebooted", in: payload) ?? false
                        loadOSStudio()
                        return rebooted ? "Reset OS to Stock and rebooted emulator." : "Reset OS to Stock (kept /data and user apps)."
                    }
                }
                .buttonStyle(Pill(kind: .plain, height: 28))
                .disabled(busy || (!status.overrideActive && status.layer == .stock && !workspaceHasDirtySources))
                .accessibilityIdentifier("emulator.controls.reset_stock")

                Button("Hard Reset") {
                    runAction {
                        _ = try await emulator.runUICapability(.hardReset)
                        return "Issued QMP system_reset."
                    }
                }
                .buttonStyle(Pill(kind: .plain, height: 28))
                .disabled(busy || !emulator.on)
                .accessibilityIdentifier("emulator.controls.hard_reset")

                Spacer()

                Button("Factory Reset Disk…") { confirmFactoryReset = true }
                    .buttonStyle(Pill(kind: .plain, height: 28))
                    .disabled(busy)
                    .accessibilityIdentifier("emulator.controls.factory_reset")
            }
            .padding(.top, 2)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var componentSourceDirty: Bool {
        componentSource != loadedComponentSource
    }

    private var osComponentStudioCard: some View {
        let canEdit = HermeticToolchain.shared.osWorkspace.canModify
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Caps("OS COMPONENT STUDIO")
                if componentSourceDirty {
                    Text("Edited")
                        .font(Violet.text(11).weight(.medium))
                        .foregroundStyle(Violet.live)
                }
                Spacer()
                if !osComponents.isEmpty, !selectedComponent.isEmpty, !selectedFile.isEmpty {
                    Text("\(selectedComponent)/\(selectedFile)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Violet.inkSoft)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if !canEdit || osComponents.isEmpty {
                Text("No editable VioletOS component sources are available here. Attach a VioletOS checkout or use a full Violet Agent bundle.")
                    .font(Violet.text(12))
                    .foregroundStyle(Violet.inkSoft)
            } else {
                HStack(spacing: 10) {
                    Picker("Component", selection: $selectedComponent) {
                        ForEach(osComponents, id: \.self) { comp in
                            Text(comp).tag(comp)
                        }
                    }
                    .frame(maxWidth: 220)
                    .accessibilityLabel("OS Component")
                    .accessibilityIdentifier("osStudioComponentPicker")

                    Picker("File", selection: $selectedFile) {
                        ForEach(osFiles, id: \.self) { file in
                            Text(file).tag(file)
                        }
                    }
                    .frame(maxWidth: 300)
                    .accessibilityLabel("OS Component File")
                    .accessibilityIdentifier("osStudioFilePicker")

                    Spacer()
                }

                TextEditor(text: $componentSource)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Violet.ink)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 200)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Violet.fill))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
                    .accessibilityLabel("OS Component Source")
                    .accessibilityIdentifier("osStudioSourceEditor")

                HStack(spacing: 8) {
                    Button("Rebuild & Apply") { rebuildAndApplyComponent() }
                        .buttonStyle(Pill(kind: .dark, height: 28))
                        .disabled(busy || selectedComponent.isEmpty || selectedFile.isEmpty)
                        .accessibilityLabel("Rebuild & Apply")
                        .accessibilityIdentifier("osStudioRebuildButton")

                    Button("Save Source") { saveComponentSource() }
                        .buttonStyle(Pill(kind: .raised, height: 28))
                        .disabled(busy || !componentSourceDirty || selectedComponent.isEmpty || selectedFile.isEmpty)
                        .accessibilityLabel("Save Source")
                        .accessibilityIdentifier("osStudioSaveButton")

                    Spacer()

                    Button("Reset Source") { resetComponentSource() }
                        .buttonStyle(Pill(kind: .plain, height: 28))
                        .disabled(busy || selectedComponent.isEmpty)
                        .accessibilityLabel("Reset Source")
                        .accessibilityIdentifier("osStudioResetButton")
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var logsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Caps("LIVE LOGS")
                Picker("Log source", selection: $selectedLog) {
                    ForEach(LogTab.allCases) { tab in
                        Text(tab.label).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)

                Spacer()

                Toggle("Live", isOn: $autoRefreshLogs)
                    .toggleStyle(.checkbox)
                    .font(Violet.text(11.5))
                    .foregroundStyle(Violet.inkSoft)

                Button { reloadLogs() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(RoundKey(dark: false, size: 24))
                .help("Refresh log")

                Button("Copy") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(logText, forType: .string)
                    actionStatus = "Copied \(selectedLog.label) log to clipboard."
                    actionIsError = false
                }
                .buttonStyle(Pill(kind: .plain, height: 24))
                .disabled(logText.isEmpty)
            }

            ScrollView {
                Text(logText.isEmpty ? "No \(selectedLog.label.lowercased()) output yet." : logText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(logText.isEmpty ? Violet.inkFaint : Violet.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(height: 190)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Violet.fill))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var developerSocketCard: some View {
        let sockPath = EmulatorControlServer.shared.socketPath ?? emulator.controlSocketURL.path
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Caps("DEVELOPER & AGENT CONTROL SOCKET")
                Spacer()
                let glass = VioletGlassDaemon.shared.statusSnapshot
                Text(glass.ready ? "Glass :\(glass.port)" : (glass.running ? "Glass starting" : "Glass off"))
                    .font(Violet.text(11).monospacedDigit())
                    .foregroundStyle(Violet.inkSoft)
            }
            Text(sockPath)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Violet.ink)
                .textSelection(.enabled)
                .lineLimit(2)
            HStack(spacing: 8) {
                Button(copiedSocket ? "Copied" : "Copy Socket Path") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(sockPath, forType: .string)
                    copiedSocket = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copiedSocket = false }
                }
                .buttonStyle(Pill(kind: .plain, height: 26))

                Button("Reveal in Finder") {
                    let target = FileManager.default.fileExists(atPath: sockPath)
                        ? URL(fileURLWithPath: sockPath)
                        : emulator.supportDirectory.appendingPathComponent("emulator", isDirectory: true)
                    NSWorkspace.shared.activateFileViewerSelecting([target])
                }
                .buttonStyle(Pill(kind: .plain, height: 26))

                Spacer()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).strokeBorder(Violet.edge, lineWidth: 1))
    }

    private var verificationBadge: String {
        if status.bootState.pendingVerify {
            return "Pending boot verify (attempt \(status.bootState.attempts + 1))"
        }
        return status.bootState.verified ? "Boot verified" : "Unverified"
    }

    private var layerDescription: String {
        switch status.layer {
        case .stock: return "Stock bundled OS"
        case .override: return "Custom OS override (os/override)"
        case .checkout: return status.checkoutRoot.map { "Local checkout (\($0))" } ?? "Local checkout"
        }
    }

    private var acceleratorDescription: String {
        var parts = [emulator.activeAccelerator.description]
        if let reason = emulator.accelFallbackReason, !reason.isEmpty {
            parts.append("Fallback: \(reason)")
        }
        return parts.joined(separator: " · ")
    }

    private var bootTimingDescription: String? {
        guard let bm = emulator.bootMetrics else { return nil }
        var parts: [String] = []
        if let ms = bm.firstFrameMs { parts.append("1st frame \(ms) ms") }
        if let ms = bm.homeStartedMs { parts.append("home \(ms) ms") }
        if let ms = bm.bootHealthyMs { parts.append("ready \(ms) ms") }
        guard !parts.isEmpty else { return nil }
        return "\(bm.accel.uppercased()): " + parts.joined(separator: " · ")
    }

    private var accelPolicyBinding: Binding<EmulatorAccelPolicy> {
        Binding(
            get: { emulator.configuredAccelPolicy },
            set: { newPolicy in
                guard newPolicy != emulator.configuredAccelPolicy else { return }
                let wasRunning = emulator.on
                emulator.setAccelPolicy(newPolicy, clearFallbackCache: true)
                if wasRunning {
                    runAction {
                        try await emulator.reboot(accelOverride: newPolicy)
                        return "Switched accelerator policy to \(newPolicy.displayName) and rebooted."
                    }
                } else {
                    actionStatus = "Accelerator policy set to \(newPolicy.displayName)."
                    actionIsError = false
                }
            }
        )
    }

    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key)
                .font(Violet.text(12))
                .foregroundStyle(Violet.inkSoft)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(Violet.text(12).monospacedDigit())
                .foregroundStyle(Violet.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }

    private func formatBytes(_ count: Int?) -> String {
        guard let count else { return "—" }
        let mb = Double(count) / (1024.0 * 1024.0)
        return String(format: "%.2f MiB", mb)
    }

    private func shortHash(_ hex: String?) -> String {
        guard let hex, !hex.isEmpty else { return "—" }
        return String(hex.prefix(12))
    }

    private func reloadHotSwapApps() {
        let apps = emulator.listInitfsAppNames()
        hotswapApps = apps.isEmpty ? ["home"] : apps
        if !hotswapApps.contains(hotswapTargetApp) {
            hotswapTargetApp = hotswapApps.contains("home") ? "home" : (hotswapApps.first ?? "home")
        }
    }

    private func pickHotSwapELF(triggerSwapImmediately: Bool) {
        let panel = NSOpenPanel()
        panel.title = triggerSwapImmediately ? "Select App ELF for Live Hot-Swap" : "Select ELF to Watch"
        panel.message = "Choose a built AArch64 PIE ELF binary for '\(hotswapTargetApp)'."
        panel.prompt = triggerSwapImmediately ? "Hot-Swap" : "Watch"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        hotswapWatchedURL = url
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            watchedLastMtime = attrs[.modificationDate] as? Date
            watchedLastSize = (attrs[.size] as? NSNumber)?.intValue
        }
        guard triggerSwapImmediately else { return }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            performHotSwap(appName: hotswapTargetApp, data: data, sourceLabel: url.lastPathComponent)
        } catch {
            actionStatus = error.localizedDescription
            actionIsError = true
        }
    }

    private func checkWatchedBinaryRebuild() {
        guard autoSwapEnabled,
              let url = hotswapWatchedURL,
              !busy,
              !hotswapInFlight,
              emulator.vhspReady else {
            return
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 64 else {
            return
        }
        guard mtime != watchedLastMtime || size != watchedLastSize else {
            return
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              (try? EmulatorCPIO.validateAArch64PIEELF(data)) != nil else {
            return
        }
        watchedLastMtime = mtime
        watchedLastSize = size
        performHotSwap(appName: hotswapTargetApp, data: data, sourceLabel: url.lastPathComponent)
    }

    private func performHotSwap(appName: String, data: Data, sourceLabel: String) {
        hotswapInFlight = true
        runAction {
            defer { hotswapInFlight = false }
            let res = try await emulator.hotSwapApp(
                name: appName,
                binaryData: data,
                title: nil,
                launch: true,
                persist: true
            )
            reloadHotSwapApps()
            if res.rolledBack || !res.ok {
                let why = res.detail.isEmpty ? res.statusLabel : res.detail
                throw EmulatorControlError.internalError("Hot-swap rolled back for '\(appName)': \(why)")
            }
            return String(
                format: "Hot-swapped '\(appName)' from \(sourceLabel) in %.2f ms (PID %u).",
                res.hostMs,
                res.newPID
            )
        }
    }

    private func reloadLogs() {
        if let res = try? emulator.readLogsSync(source: selectedLog.rawValue, tail: 300) {
            logText = res.text
        }
    }

    private func verifyToolchain() {
        toolchainStatusText = HermeticToolchain.shared.statusLine
        let check = HermeticToolchain.shared.verify()
        if check.ok, let root = check.root {
            actionStatus = "Toolchain verified (\(root.path))."
            actionIsError = false
        } else {
            actionStatus = "Toolchain check failed: missing \(check.missing.joined(separator: ", "))."
            actionIsError = true
        }
    }

    private func loadOSStudio() {
        let components = HermeticToolchain.shared.osWorkspace.components()
        osComponents = components
        if !components.contains(selectedComponent) {
            selectedComponent = components.contains("home") ? "home" : (components.first ?? "")
        }
        loadFilesForSelectedComponent()
    }

    private func loadFilesForSelectedComponent() {
        guard !selectedComponent.isEmpty else {
            osFiles = []
            selectedFile = ""
            componentSource = ""
            loadedComponentSource = ""
            return
        }
        let files = HermeticToolchain.shared.osWorkspace.sourceFiles(component: selectedComponent)
        osFiles = files
        if !files.contains(selectedFile) {
            selectedFile = files.contains("src/main.rs") ? "src/main.rs" : (files.first ?? "")
        }
        loadSelectedFileSource()
    }

    private func loadSelectedFileSource() {
        guard !selectedComponent.isEmpty, !selectedFile.isEmpty else {
            componentSource = ""
            loadedComponentSource = ""
            return
        }
        do {
            let text = try HermeticToolchain.shared.osWorkspace.read(component: selectedComponent, file: selectedFile)
            loadedComponentSource = text
            componentSource = text
        } catch {
            loadedComponentSource = ""
            componentSource = ""
            actionStatus = error.localizedDescription
            actionIsError = true
        }
    }

    private func saveComponentSource() {
        guard !selectedComponent.isEmpty, !selectedFile.isEmpty else { return }
        do {
            try HermeticToolchain.shared.osWorkspace.write(
                component: selectedComponent,
                file: selectedFile,
                contents: componentSource
            )
            loadedComponentSource = componentSource
            refreshWorkspaceDirtyState()
            actionStatus = "Saved \(selectedComponent)/\(selectedFile)."
            actionIsError = false
        } catch {
            actionStatus = error.localizedDescription
            actionIsError = true
        }
    }

    private func rebuildAndApplyComponent() {
        let comp = selectedComponent
        let file = selectedFile
        let source = componentSource
        let dirty = componentSourceDirty
        runAction {
            if dirty, !file.isEmpty {
                try HermeticToolchain.shared.osWorkspace.write(component: comp, file: file, contents: source)
                loadedComponentSource = source
            }
            let res = try await emulator.rebuildAndApplyOSComponent(name: comp)
            let secs = String(format: "%.1fs", res.build.seconds)
            return res.rebooted
                ? "Rebuilt and applied \(comp) in \(secs) — emulator rebooted."
                : "Rebuilt and applied \(comp) in \(secs) to active OS override."
        }
    }

    private func resetComponentSource() {
        let comp = selectedComponent
        guard !comp.isEmpty else { return }
        runAction {
            try await Task.detached(priority: .userInitiated) {
                try HermeticToolchain.shared.osWorkspace.reset(component: comp)
            }.value
            loadFilesForSelectedComponent()
            return "Reset \(comp) back to stock source."
        }
    }

    private func pickAndApplyOS() {
        let panel = NSOpenPanel()
        panel.title = "Apply initfs.cpio or OS Image"
        panel.message = "Select initfs.cpio, qemu64.bin, qemu64.json, and/or rollback-floor."
        panel.prompt = "Apply"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        var initfsURL: URL?
        var imageURL: URL?
        var planURL: URL?
        var floorURL: URL?

        for url in panel.urls {
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix(".cpio") {
                initfsURL = url
            } else if name.hasSuffix(".bin") {
                imageURL = url
            } else if name.hasSuffix(".json") {
                planURL = url
            } else if name == "rollback-floor" || name.contains("rollback-floor") {
                floorURL = url
            } else if name.contains("initfs") {
                initfsURL = url
            } else if name.contains("qemu64") {
                imageURL = url
            }
        }

        guard initfsURL != nil || imageURL != nil || planURL != nil || floorURL != nil else {
            actionStatus = "No recognized OS artifact selected (expected .cpio, .bin, .json, or rollback-floor)."
            actionIsError = true
            return
        }

        let summaryNames = [initfsURL, imageURL, planURL, floorURL].compactMap { $0?.lastPathComponent }.joined(separator: ", ")
        runAction {
            let input = ApplyOSInput(
                initfsPath: initfsURL?.path,
                imagePath: imageURL?.path,
                planPath: planURL?.path,
                rollbackFloorPath: floorURL?.path,
                description: "Applied \(summaryNames)",
                reboot: true
            )
            let data = try JSONEncoder().encode(input)
            let payload = try await emulator.runUICapability(.osApply, inputData: data)
            let rebooted = Self.boolField("rebooted", in: payload) ?? false
            return rebooted
                ? "Applied \(summaryNames) and rebooted emulator."
                : "Applied \(summaryNames) to Custom OS override."
        }
    }

    private static func boolField(_ key: String, in payload: CapabilityResponsePayload) -> Bool? {
        guard case .json(let data) = payload,
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict[key] as? Bool
    }

    private func refreshWorkspaceDirtyState() {
        let target = hotswapTargetApp
        Task.detached(priority: .utility) {
            let ws = HermeticToolchain.shared.osWorkspace
            let anyDirty = ws.hasDirtyManagedSources()
            let targetDirty = ws.hasDirtyComponentInManagedWorkspace(target)
            await MainActor.run {
                workspaceHasDirtySources = anyDirty
                hotswapTargetHasDirtySource = targetDirty
            }
        }
    }

    private func runAction(_ work: @escaping () async throws -> String) {
        busy = true
        actionStatus = nil
        actionIsError = false
        Task { @MainActor in
            defer {
                busy = false
                reloadLogs()
                refreshWorkspaceDirtyState()
            }
            do {
                let message = try await work()
                actionStatus = message
                actionIsError = false
            } catch {
                actionStatus = error.localizedDescription
                actionIsError = true
            }
        }
    }
}
