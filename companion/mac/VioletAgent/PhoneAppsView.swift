import SwiftUI

/// Swiss Editorial Light Phone Apps browser + embedded interactive app stage (Mac Native 60 FPS & Phone Live Mirror).
struct PhoneAppsView: View {
    @EnvironmentObject var model: AgentModel
    @ObservedObject var runner: MacAppRunner
    let switchToAgentTab: () -> Void

    @State private var search = ""
    @State private var selectedApp: PhoneApp?
    @State private var mirrorPhoneOnly = false
    @State private var runMode: AppRunMode = .macNative
    @State private var pressedApp: String?
    @State private var confirmUninstall: PhoneApp?

    private var stageOpen: Bool {
        selectedApp != nil || mirrorPhoneOnly
    }

    private var iconDirectory: URL { model.support.appendingPathComponent("app-icons", isDirectory: true) }

    private var sections: [(category: AppShelfCategory, apps: [PhoneApp])] {
        PhoneAppCatalog.sections(for: model.phoneApps, iconDirectory: iconDirectory, search: search)
    }

    var body: some View {
        GeometryReader { geo in
            let sideBySide = geo.size.width >= 880 && stageOpen
            ZStack {
                VioletPalette.bgAlabaster.ignoresSafeArea()

                if model.phone == nil && model.phoneApps.isEmpty {
                    unpairedEmptyState
                } else if sideBySide {
                    HStack(spacing: 0) {
                        shelfBrowser(compact: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Rectangle()
                            .fill(VioletPalette.divider)
                            .frame(width: 1)
                        stagePanel
                            .frame(width: min(max(geo.size.width * 0.42, 340), 430))
                            .frame(maxHeight: .infinity)
                    }
                } else if stageOpen {
                    stagePanel
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    shelfBrowser(compact: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .environment(\.colorScheme, .light)
        .onAppear {
            if model.online && model.phoneApps.isEmpty {
                model.refreshPhoneApps()
            }
        }
        .onChange(of: model.online) { _, isUp in
            if isUp { model.refreshPhoneApps() }
        }
        .alert("Remove \(confirmUninstall.map(PhoneAppCatalog.displayLabel) ?? "app") from phone?",
               isPresented: Binding(
                get: { confirmUninstall != nil },
                set: { if !$0 { confirmUninstall = nil } }
               )) {
            Button("Remove", role: .destructive) {
                if let app = confirmUninstall {
                    if selectedApp?.name == app.name { closeStage() }
                    model.uninstallPhoneApp(app.name) { _, _ in }
                }
                confirmUninstall = nil
            }
            Button("Cancel", role: .cancel) { confirmUninstall = nil }
        } message: {
            Text("This removes \(confirmUninstall?.name ?? "the app") and its data from your paired VioletOS phone.")
        }
    }

    // MARK: - Unpaired State

    private var unpairedEmptyState: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(VioletPalette.cardWhite)
                    .frame(width: 84, height: 84)
                    .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(VioletPalette.cardBorder, lineWidth: 1))
                    .shadow(color: VioletPalette.ink.opacity(0.06), radius: 8, y: 4)
                Image(systemName: "iphone.gen3")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(VioletPalette.cobalt)
            }
            Text("No Phone Paired")
                .font(.title2.bold())
                .foregroundStyle(VioletPalette.ink)
            Text("Pair your VioletOS phone in the Agent tab to browse and use all of your phone's apps right here on your Mac.")
                .font(.callout)
                .foregroundStyle(VioletPalette.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Go to Agent Tab") {
                switchToAgentTab()
            }
            .buttonStyle(VioletEditorialButtonStyle(variant: .primary))
        }
        .padding(32)
    }

    // MARK: - Swiss Editorial Shelf Browser

    private func shelfBrowser(compact: Bool) -> some View {
        VStack(spacing: 0) {
            editorialHeader(compact: compact)
            Rectangle().fill(VioletPalette.divider).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if sections.isEmpty {
                        emptySearchOrLoading
                    } else {
                        ForEach(sections, id: \.category) { section in
                            shelfRow(category: section.category, apps: section.apps)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
    }

    private func editorialHeader(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.phone?.displayName ?? "Violet phone")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(VioletPalette.ink)
                    HStack(spacing: 8) {
                        statusPill
                        if !model.phoneApps.isEmpty {
                            Text(summaryMetaText)
                                .font(.caption)
                                .foregroundStyle(VioletPalette.muted)
                        }
                    }
                }

                Spacer()

                Button {
                    openLivePhoneScreen()
                } label: {
                    Label(compact ? "Screen" : "Live Phone Screen", systemImage: "iphone.and.arrow.forward")
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary))
                .disabled(!model.online)

                Button {
                    model.refreshPhoneApps()
                } label: {
                    if model.phoneAppsSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary))
                .help("Sync installed apps from paired phone")
                .disabled(!model.online || model.phoneAppsSyncing)
            }

            // Editorial Search Field
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(VioletPalette.muted)
                ZStack(alignment: .leading) {
                    if search.isEmpty {
                        Text("Filter phone apps…")
                            .font(.callout)
                            .foregroundStyle(VioletPalette.dim)
                            .allowsHitTesting(false)
                    }
                    TextField("", text: $search)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(VioletPalette.ink)
                }
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(VioletPalette.dim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(VioletPalette.cardWhite, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(VioletPalette.cardBorder, lineWidth: 1))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(VioletPalette.bgAlabaster)
    }

    private var statusPill: some View {
        let dotColor: Color
        let label: String
        if model.online {
            dotColor = VioletPalette.good
            if let direct = model.directPath {
                label = "Direct · \(direct.split(separator: ":").first.map(String.init) ?? direct)"
            } else {
                label = "Connected · Relay"
            }
        } else if model.relayUp {
            dotColor = VioletPalette.amber
            label = "Waiting for phone…"
        } else {
            dotColor = VioletPalette.dim
            label = model.phoneApps.isEmpty ? "Offline" : "Cached · Phone offline"
        }

        return HStack(spacing: 6) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(VioletPalette.inkBody)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(VioletPalette.cardWhite, in: Capsule())
        .overlay(Capsule().stroke(VioletPalette.cardBorder, lineWidth: 1))
    }

    private var summaryMetaText: String {
        var parts = ["\(model.phoneApps.count) apps"]
        if let free = model.phoneAppsFreeBytes, free > 0 {
            let mb = Double(free) / (1024 * 1024)
            parts.append(String(format: "%.1f MB free", mb))
        }
        return parts.joined(separator: " · ")
    }

    private var emptySearchOrLoading: some View {
        VStack(spacing: 10) {
            if model.phoneAppsSyncing {
                ProgressView()
                Text("Syncing apps from \(model.phone?.displayName ?? "Violet phone")…")
                    .font(.callout)
                    .foregroundStyle(VioletPalette.muted)
            } else if !search.isEmpty {
                Text("No apps match \"\(search)\"")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(VioletPalette.muted)
            } else {
                Text(model.online ? "No apps reported yet." : "Connect your phone to load its apps.")
                    .font(.callout)
                    .foregroundStyle(VioletPalette.muted)
                if model.online {
                    Button("Sync Apps Now") { model.refreshPhoneApps() }
                        .buttonStyle(VioletEditorialButtonStyle(variant: .primary))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private func shelfRow(category: AppShelfCategory, apps: [PhoneApp]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(category.label)
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(VioletPalette.muted)
                Spacer()
                Text("\(apps.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(VioletPalette.dim)
            }
            Rectangle()
                .fill(VioletPalette.divider)
                .frame(height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(apps) { app in
                        appTile(app)
                    }
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 2)
            }
        }
    }

    private func appTile(_ app: PhoneApp) -> some View {
        let isSelected = selectedApp?.name == app.name
        let cap = PhoneAppCatalog.capability(for: app.name, repo: model.repo, workspace: model.workspace)
        let label = PhoneAppCatalog.displayLabel(for: app)

        return Button {
            openApp(app)
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    VioletAppIconView(app: app, iconDirectory: iconDirectory, size: 68, pressed: pressedApp == app.name)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(isSelected ? VioletPalette.cobalt : .clear, lineWidth: 2.5)
                        )

                    if cap.defaultMode == .macNative {
                        Text("60fps")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(VioletPalette.heroDark.opacity(0.84), in: Capsule())
                            .offset(x: 3, y: -3)
                    }
                }

                Text(label)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? VioletPalette.cobalt : VioletPalette.ink)
                    .lineLimit(1)
                    .frame(width: 82)

                if app.runningOnPhone || isSelected {
                    Capsule()
                        .fill(VioletPalette.cobalt)
                        .frame(width: 16, height: 3)
                } else {
                    Color.clear.frame(width: 16, height: 3)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { inside in
            pressedApp = inside ? app.name : (pressedApp == app.name ? nil : pressedApp)
        }
        .contextMenu {
            if cap.canRunOnMac {
                Button("Run Natively on Mac (60 FPS)") {
                    openApp(app, forcedMode: .macNative)
                }
            }
            Button("Mirror & Control on Phone") {
                openApp(app, forcedMode: .phoneMirror)
            }
            .disabled(!model.online)
            Button("Open on Phone Only") {
                model.openAppOnPhone(app.name)
            }
            .disabled(!model.online)
            if !app.builtIn && app.name != "agent" {
                Divider()
                Button("Uninstall from Phone", role: .destructive) {
                    confirmUninstall = app
                }
                .disabled(!model.online)
            }
        }
    }

    // MARK: - Interactive Stage Panel

    private var stagePanel: some View {
        VStack(spacing: 12) {
            stageToolbar

            if mirrorPhoneOnly || runMode == .phoneMirror {
                PhoneMirrorView(targetApp: mirrorPhoneOnly ? nil : selectedApp)
                    .environmentObject(model)
            } else if let app = selectedApp {
                macNativeViewport(for: app)
            }
        }
        .padding(16)
        .background(VioletPalette.bgAlabaster)
    }

    private var stageToolbar: some View {
        let app = selectedApp
        let cap = app.map { PhoneAppCatalog.capability(for: $0.name, repo: model.repo, workspace: model.workspace) }

        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    closeStage()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text("Apps")
                    }
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))

                if let app {
                    VioletAppIconView(app: app, iconDirectory: iconDirectory, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(PhoneAppCatalog.displayLabel(for: app))
                            .font(.headline)
                            .foregroundStyle(VioletPalette.ink)
                        if let bytes = app.bytes, bytes > 0 {
                            Text("\(bytes / 1024) KB on phone")
                                .font(.caption2)
                                .foregroundStyle(VioletPalette.muted)
                        } else if app.builtIn {
                            Text("Built-in VioletOS app")
                                .font(.caption2)
                                .foregroundStyle(VioletPalette.muted)
                        }
                    }
                } else {
                    Text("Live Phone Screen")
                        .font(.headline)
                        .foregroundStyle(VioletPalette.ink)
                }

                Spacer()

                if let app, !mirrorPhoneOnly, model.online {
                    Button {
                        model.openAppOnPhone(app.name)
                    } label: {
                        Label("Open on Phone", systemImage: "iphone.radiowaves.left.and.right")
                    }
                    .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                    .help("Also launch this app on the physical phone")
                }

                Button {
                    closeStage()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                .help("Close interactive runner")
            }

            if let app, let backend = model.appBackends[app.name], let url = URL(string: backend.url) {
                HStack(spacing: 8) {
                    Image(systemName: "server.rack")
                        .font(.caption2)
                        .foregroundStyle(VioletPalette.cobalt)
                    Text(backend.url)
                        .font(.caption2.monospaced())
                        .foregroundStyle(VioletPalette.inkBody)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(backend.url, forType: .string)
                    }
                    .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                    Button("Open") {
                        NSWorkspace.shared.open(url)
                    }
                    .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(VioletPalette.cardWhite, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(VioletPalette.cardBorder, lineWidth: 1))
            }

            if let app, let cap, !mirrorPhoneOnly, cap.canRunOnMac {
                HStack(spacing: 3) {
                    modeSegmentButton("Mac Native (60 FPS)", selected: runMode == .macNative) {
                        switchMode(to: .macNative, for: app, capability: cap)
                    }
                    modeSegmentButton("Phone Live", selected: runMode == .phoneMirror) {
                        switchMode(to: .phoneMirror, for: app, capability: cap)
                    }
                }
                .padding(3)
                .background(VioletPalette.openBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func modeSegmentButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? VioletPalette.ink : VioletPalette.muted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected ? VioletPalette.cardWhite : Color.clear)
                        .shadow(color: selected ? VioletPalette.ink.opacity(0.06) : .clear, radius: 2, y: 1)
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func macNativeViewport(for app: PhoneApp) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.08, green: 0.08, blue: 0.09))

            switch runner.state {
            case .idle:
                ProgressView()
                    .tint(.white)
            case .building(_, let detail):
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    Text(detail)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            case .failed(_, let message):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(VioletPalette.amber)
                    Text("Could not start \(PhoneAppCatalog.displayLabel(for: app)) natively")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    ScrollView {
                        Text(message)
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                    .padding(10)
                    .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

                    HStack(spacing: 10) {
                        Button("Retry Mac Build") {
                            openApp(app, forcedMode: .macNative)
                        }
                        .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                        if model.online {
                            Button("Switch to Phone Live") {
                                openApp(app, forcedMode: .phoneMirror)
                            }
                            .buttonStyle(VioletEditorialButtonStyle(variant: .primary, compact: true))
                        }
                    }
                }
                .padding(20)
            case .running:
                MacHostCanvasView(runner: runner)
                    .aspectRatio(9.0 / 20.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(alignment: .top) {
                        trustedNotchBar
                    }
            }
        }
        .aspectRatio(9.0 / 20.0, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .shadow(color: VioletPalette.ink.opacity(0.16), radius: 14, x: 0, y: 6)

        if case .running = runner.state {
            Text("Click & drag like touch · Trackpad scrolls · Keyboard types directly")
                .font(.caption)
                .foregroundStyle(VioletPalette.muted)
        }
    }

    /// Subtle top notch bezel representing VioletOS's 72px trusted system bar (`y = 0..72` out of `1600`).
    private var trustedNotchBar: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            GeometryReader { geo in
                let bandH = geo.size.height * (72.0 / 1600.0)
                HStack {
                    Text(context.date, format: .dateTime.hour().minute())
                        .font(.system(size: max(8, bandH * 0.45), weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Circle()
                        .fill(Color.black)
                        .frame(width: max(6, bandH * 0.56), height: max(6, bandH * 0.56))
                        .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 1))
                    Spacer()
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.online ? VioletPalette.emeraldDot : VioletPalette.dim)
                            .frame(width: max(4, bandH * 0.25), height: max(4, bandH * 0.25))
                        Text("Mac")
                            .font(.system(size: max(8, bandH * 0.42), weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, geo.size.width * 0.05)
                .frame(width: geo.size.width, height: bandH)
                .background(Color.black.opacity(0.88))
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20))
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Actions

    private func openLivePhoneScreen() {
        runner.stop()
        selectedApp = nil
        mirrorPhoneOnly = true
        runMode = .phoneMirror
    }

    private func closeStage() {
        runner.stop()
        selectedApp = nil
        mirrorPhoneOnly = false
    }

    private func openApp(_ app: PhoneApp, forcedMode: AppRunMode? = nil) {
        if app.name == "agent" && forcedMode == nil {
            switchToAgentTab()
            return
        }
        mirrorPhoneOnly = false
        selectedApp = app
        let cap = PhoneAppCatalog.capability(for: app.name, repo: model.repo, workspace: model.workspace)
        let targetMode: AppRunMode = if let forcedMode {
            (forcedMode == .macNative && !cap.canRunOnMac) ? .phoneMirror : forcedMode
        } else {
            cap.defaultMode
        }
        runMode = targetMode
        startSelected(app: app, mode: targetMode, capability: cap)
    }

    private func switchMode(to newMode: AppRunMode, for app: PhoneApp, capability: AppExecutionCapability) {
        runMode = newMode
        startSelected(app: app, mode: newMode, capability: capability)
    }

    private func startSelected(app: PhoneApp, mode: AppRunMode, capability: AppExecutionCapability) {
        if mode == .phoneMirror {
            runner.stop()
            return
        }
        guard let source = capability.source else {
            runMode = .phoneMirror
            return
        }
        runner.onSysCommand = { [weak model] cmd in
            guard let model else { return "ok\n" }
            return handleRunnerSysCommand(cmd, model: model)
        }
        let locomoURLs = model.locomoApp != nil ? LocomoServer.shared.urls : []
        let locomoToken = model.locomoApp != nil ? model.locomoToken : ""
        runner.launch(
            app,
            source: source,
            phoneApps: model.phoneApps,
            agentUI: model.hostAgentUIString(),
            agentLine: model.hostAgentLineString(),
            locomoURLs: locomoURLs,
            locomoToken: locomoToken
        )
    }

    private func handleRunnerSysCommand(_ cmd: String, model: AgentModel) -> String {
        if cmd == "home" {
            closeStage()
            return "ok\n"
        }
        if cmd.hasPrefix("open /apps/") || cmd.hasPrefix("launch /apps/") {
            let pkg = cmd.components(separatedBy: "/apps/").last?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !pkg.isEmpty {
                if let target = model.phoneApps.first(where: { $0.name == pkg }) {
                    openApp(target)
                } else {
                    openApp(PhoneApp(name: pkg, title: pkg.capitalized, bytes: nil, builtIn: false, runningOnPhone: false))
                }
            }
            return "ok\n"
        }
        if cmd.hasPrefix("set agent.cmd ") {
            let payload = String(cmd.dropFirst("set agent.cmd ".count))
            let verb = payload.split(separator: ":", maxSplits: 1).last.map(String.init) ?? payload
            model.triggerHostAgentCommand(verb)
            return "ok\n"
        }
        if cmd.hasPrefix("log ") {
            model.log("host-app: " + String(cmd.dropFirst(4)))
            return "ok\n"
        }
        return "ok\n"
    }
}
