// Native macOS Settings → Models UI and accessibility for Violet Agent.
// One row per thing you can use: what it is, what it does, its measured Disk and RAM, and one
// trailing slot that holds either its state or the one action it needs. The five speech models
// install and run as one unit, so they are one row with one Disk and RAM total; the models
// themselves sit behind its disclosure. A row's Disk and RAM come from the resource snapshot by
// model id, so a model that gains measurements later shows them with no change here.
// An installed model, and each model listed under Speech, shows a small Remove beside its description
// while the pointer or the keyboard is on it (ModelRowItem.removal decides); it asks first.
import AppKit
import SwiftUI

// MARK: - LocalModelState Visual Helpers

extension LocalModelState {
    var dotColor: Color {
        switch self {
        case .running: return .green
        case .ready: return Color(red: 0.25, green: 0.56, blue: 0.34)
        case .starting, .downloading: return TileWall.signal
        case .unavailable: return .red
        case .paused, .off: return TileWall.muted.opacity(0.45)
        }
    }
}

// MARK: - VoiceOver Announcements

private enum LocalModelsAccessibilityAnnouncer {
    @MainActor
    static func announce(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target: Any = NSApp.mainWindow ?? (NSApp as Any)
        NSAccessibility.post(
            element: target,
            notification: .announcementRequested,
            userInfo: [
                .announcement: trimmed,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }
}

// MARK: - Inline Progress Bar

private struct LocalModelProgressBar: View {
    let progress: ModelInstallProgress?
    let indeterminate: Bool
    let accessibilityLabel: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fraction: Double? {
        guard !indeterminate else { return nil }
        return progress?.fraction
    }

    private var metricsText: String? {
        guard let progress else { return nil }
        var parts: [String] = []
        if let percent = progress.percent {
            parts.append("\(percent)%")
        }
        if let bytes = progress.formattedBytes {
            parts.append(bytes)
        }
        if let speed = progress.formattedSpeed {
            parts.append(speed)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction {
                GeometryReader { geo in
                    Capsule()
                        .fill(Violet.ink.opacity(0.10))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(Violet.live)
                                .frame(width: max(4, geo.size.width * min(max(fraction, 0), 1)))
                                .animation(reduceMotion ? nil : Violet.spring, value: fraction)
                        }
                }
                .frame(height: 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(metricsText ?? "\(Int((fraction * 100).rounded()))%")
            } else if reduceMotion {
                Capsule()
                    .fill(Violet.ink.opacity(0.12))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Violet.inkSoft.opacity(0.45))
                            .frame(width: 48)
                    }
                    .frame(height: 4)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityValue("In progress")
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(Violet.live)
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityValue("In progress")
            }

            if let metricsText {
                Text(metricsText)
                    .font(Violet.text(11.5).monospacedDigit())
                    .foregroundStyle(Violet.inkSoft)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Shared Pieces (also used by the ChatGPT row in Settings)

enum ModelsLayout {
    /// below this width a row stacks its Disk and RAM under its text
    static let compactBelow: CGFloat = 500
    static let inset: CGFloat = 14
    static var radius: CGFloat { Look.current == .violet ? 8 : 14 }
}

extension View {
    /// The tile a set of model rows stands on.
    func modelsTile() -> some View {
        background(Violet.fill, in: RoundedRectangle(cornerRadius: ModelsLayout.radius, style: .continuous))
    }
}

/// A section's name on the Models page: "ChatGPT account", "On this Mac".
struct ModelsSectionHeading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title)
            .font(Violet.text(13).weight(.medium))
            .foregroundStyle(Violet.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A state said in the trailing slot: a word, with a green dot when the thing can be used now.
struct ModelsStateWord: View {
    let text: String
    var ready = false
    var body: some View {
        HStack(spacing: 6) {
            if ready {
                Circle().fill(LocalModelState.ready.dotColor).frame(width: 7, height: 7)
            }
            Text(text)
                .font(Violet.text(13))
                .foregroundStyle(Violet.inkSoft)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

/// The ChatGPT account: connected, or the key that connects it. It is an account, not a model on this Mac,
/// so it stands in a section of its own.
struct ModelsAccountRow: View {
    // The phone connection and the Mac profile's ChatGPT login are independent.
    // Both surfaces observe the same owner, including its active browser handoff.
    @ObservedObject private var chat = MacChat.shared
    @State private var confirming = false
    @AppStorage("chatGPT.wasConnected") private var wasConnected = false
    var inPhone = false

    private var preview: Bool { PreviewScreen.requested != nil }
    private var connected: Bool { preview || chat.status == .ready }
    private var waiting: Bool { chat.signInPhase == .waiting }
    private var status: String {
        if preview { return "Connected" }
        if chat.signingOut { return "Disconnecting…" }
        if waiting { return "Waiting for your browser" }
        switch chat.status {
        case .ready: return "Connected"
        case .off, .starting: return "Checking connection…"
        case .failed: return "Unavailable"
        case .signIn: return "Not connected"
        }
    }

    private var explanation: String {
        if preview { return "you@example.com" }
        if let issue = chat.signInProblem { return issue }
        if waiting { return "Finish signing in in your browser, then come back here." }
        if case .failed(let reason) = chat.status { return reason }
        if connected { return chat.account ?? "Connected on this Mac" }
        return "Use your ChatGPT plan for chat and app builds on this Mac."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("ChatGPT").font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                        ModelsStateWord(text: status, ready: connected && !chat.signingOut)
                    }
                    Text(explanation).font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer(minLength: 0)
                if connected && !waiting {
                    Button("Disconnect") { confirming = true }
                        .buttonStyle(Pill(height: 34)).fixedSize()
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Violet.line).allowsHitTesting(false))
                        .disabled(chat.signingOut || preview)
                        .accessibilityIdentifier("account.disconnect")
                        .confirmationDialog("Disconnect ChatGPT for this Mac and its paired phones?", isPresented: $confirming, titleVisibility: .visible) {
                            Button("Disconnect", role: .destructive, action: chat.signOut)
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Active ChatGPT replies will stop. Your chats and local models stay here.")
                        }
                }
            }
            if waiting {
                StudioActions {
                    Button("Open browser", action: chat.reopenSignIn).buttonStyle(Pill(kind: .dark, height: 34))
                    Button("Cancel", action: chat.cancelSignIn).buttonStyle(Pill(height: 34))
                }
            } else if chat.status == .starting && !connected {
                ProgressView().controlSize(.small)
            } else if !connected {
                Button(chat.signInPhase == .failed ? "Try again" : wasConnected ? "Reconnect" : "Connect ChatGPT") {
                    chat.signIn()
                }.buttonStyle(Pill(kind: .dark, height: 34))
                    .accessibilityIdentifier(inPhone ? "phone_details.signin_chatgpt" : "models.connect_chatgpt")
            }
        }
        .padding(.horizontal, inPhone ? 0 : ModelsLayout.inset)
        .padding(.vertical, inPhone ? 0 : 14)
        .modelsTile()
        .onAppear {
            if connected && !preview { wasConnected = true }
            if chat.status == .off, PreviewScreen.requested == nil { chat.start() }
        }
        .onChange(of: chat.status) { _, status in
            if status == .ready { wasConnected = true }
            if status == .off, PreviewScreen.requested == nil { chat.start() }
        }
    }
}

// MARK: - Model Row

private struct ModelRowView: View {
    let item: ModelRowItem
    let compact: Bool
    let actions: LocalModelsViewActions
    @AppStorage(AppBuilderChoice.preferenceKey, store: AgentIsolation.defaults) private var localBuilds = false
    @State private var partsShown = false
    /// the removal being confirmed, the row's own or one of its parts'
    @State private var asking: ModelRowRemoval?
    /// read once when Remove is clicked: it measures what would be removed
    @State private var removalText = ""
    /// where the pointer is: the row, and within it one of the models listed under it
    @State private var hovering = false
    @State private var hoveredPart: String?
    /// the Remove key the keyboard is on: the row's id, or a part's
    @FocusState private var focusedRemove: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsBuilderSwitch: Bool { item.id == "local-builder" && actions.canChooseBuilder }

    private var rowFace: ModelRowFace {
        guard showsBuilderSwitch else { return item.face(actions) }
        let line: String
        if !localBuilds { line = "New builds go to ChatGPT" }
        else if item.action == .installInkling { line = "Install Inkling 2 Mini to build locally" }
        else if item.state == .unavailable { line = "Check Inkling 2 Mini to build locally" }
        else { line = "New builds use Inkling 2 Mini on this Mac" }
        return ModelRowFace(line: line, spoken: line)
    }

    var body: some View {
        let face = rowFace
        let removal = item.removal(actions)
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 12) {
                words(face, removal)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showsBuilderSwitch {
                    Toggle("Local App Builder", isOn: $localBuilds)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .help("Use Inkling 2 Mini for new app builds on this Mac. Chat stays on your selected assistant.")
                        .onChange(of: localBuilds) { _, _ in actions.onRefresh() }
                } else {
                    slot(face).fixedSize(horizontal: true, vertical: false)
                }
            }
            if face.lineIsProblem, let line = face.line {
                Text(line)
                    .font(Violet.text(13))
                    .foregroundStyle(Violet.problemInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityLabel("\(item.name): \(line)")
            }
            if face.bar {
                LocalModelProgressBar(progress: item.install?.progress, indeterminate: face.indeterminate,
                                      accessibilityLabel: "\(item.name) progress")
            }
            if partsShown, !item.parts.isEmpty {
                partsList
            }
        }
        .padding(.horizontal, ModelsLayout.inset)
        .padding(.vertical, 11)
        .frame(minHeight: 56)
        // The row's height follows the spring while what it discloses is laid out at once where it will
        // end: cut to the row, the models under Speech come into view as the card grows, never below it.
        .clipped()
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(item.tooltip)
        .alert(asking?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
               presenting: asking) { removal in
            Button("Cancel", role: .cancel) {}
            Button(ModelRowRemoval.word, role: .destructive, action: removal.run)
        } message: { _ in
            Text(removalText)
        }
    }

    private func ask(_ removal: ModelRowRemoval) {
        removalText = removal.explanation()
        asking = removal
    }

    /// The small Remove beside a description. It keeps its place and is only painted while the pointer is on
    /// its row or the keyboard is on it, so the keyboard and VoiceOver reach it without a pointer.
    private func removeKey(_ removal: ModelRowRemoval, id: String, pointerHere: Bool) -> some View {
        let shown = pointerHere || focusedRemove == id
        return Button(ModelRowRemoval.word) { ask(removal) }
            .buttonStyle(.borderless)
            .font(Violet.text(12))
            .foregroundStyle(shown ? Violet.inkSoft : Color.clear)
            .allowsHitTesting(shown)
            .focused($focusedRemove, equals: id)
            .fixedSize()
            .accessibilityLabel(removal.label)
            .accessibilityHint(ModelRowRemoval.hint)
            .accessibilityIdentifier("remove-model-\(id)")
    }

    // the name, the line under it and, in a narrow window, Disk and RAM under that
    @ViewBuilder
    private func words(_ face: ModelRowFace, _ removal: ModelRowRemoval?) -> some View {
        let label = [item.name, item.purpose].compactMap { $0 }.joined(separator: ", ")
        let value = spokenValue(face)
        VStack(alignment: .leading, spacing: 2) {
            if item.parts.isEmpty && item.resourceTexts.isEmpty {
                nameText
            } else {
                Button {
                    if reduceMotion { partsShown.toggle() } else { withAnimation(Violet.spring) { partsShown.toggle() } }
                } label: {
                    HStack(spacing: 5) {
                        nameText
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Violet.inkFaint)
                            .rotationEffect(.degrees(partsShown ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityValue("\(value), \(partsShown ? "details shown" : "details hidden")")
                .accessibilityHint("Show or hide components and resource use")
            }
            let line = face.lineIsProblem ? nil : face.line
            if line != nil || removal != nil {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let line {
                        Text(line)
                            .font(Violet.text(13))
                            .foregroundStyle(Violet.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityHidden(!item.parts.isEmpty)
                    }
                    // while a part has the pointer, only that part's Remove shows
                    if let removal { removeKey(removal, id: item.id, pointerHere: hovering && hoveredPart == nil) }
                }
            }
            if partsShown, !item.resourceTexts.isEmpty {
                resources.padding(.top, 1)
            }
        }
        .modifier(RowWordsAccessibility(combined: item.parts.isEmpty && item.resourceTexts.isEmpty, label: label, value: value))
        .accessibilityActions {
            if let removal { Button(removal.label) { ask(removal) } }
        }
    }

    private var nameText: some View {
        Text(item.name)
            .font(Violet.text(15).weight(.medium))
            .foregroundStyle(Violet.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var resources: some View {
        Text(item.resourceTexts.joined(separator: " · "))
            .font(Violet.text(12.5).monospacedDigit())
            .foregroundStyle(Violet.inkFaint)
            .lineLimit(1)
            .fixedSize()
            // said with the row
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func slot(_ face: ModelRowFace) -> some View {
        if let button = face.button {
            Button(button.title, action: button.run)
                .buttonStyle(Pill(kind: button.primary ? .dark : .raised, height: 28))
                .fixedSize()
                .disabled(button.disabled)
                .accessibilityLabel(button.label)
                .accessibilityHint(button.hint)
        } else if let word = face.word {
            ModelsStateWord(text: word, ready: face.wordIsReady)
                .accessibilityHidden(true)
        }
    }

    private var partsList: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(item.parts) { part in
                let removal = item.removal(of: part, actions)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Group {
                        if let purpose = part.purpose {
                            Text(part.name).foregroundStyle(Violet.ink) + Text(" · \(purpose)").foregroundStyle(Violet.inkSoft)
                        } else {
                            Text(part.name).foregroundStyle(Violet.ink)
                        }
                    }
                    .font(Violet.text(13))
                    .fixedSize(horizontal: false, vertical: true)
                    // the words take the width first, so Remove and the spacer never wrap them early
                    .layoutPriority(1)
                    if let removal { removeKey(removal, id: part.id, pointerHere: hoveredPart == part.id) }
                    Spacer(minLength: 0)
                    if let bytes = part.diskBytes, bytes > 0 {
                        Text(ModelByteFormat.compact(bytes))
                            .font(Violet.text(12.5).monospacedDigit())
                            .foregroundStyle(Violet.inkFaint)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside { hoveredPart = part.id } else if hoveredPart == part.id { hoveredPart = nil }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([part.name, part.purpose].compactMap { $0 }.joined(separator: ", "))
                .accessibilityValue(part.diskBytes.flatMap { $0 > 0 ? "Disk \(ModelByteFormat.compact($0))" : nil } ?? "")
                .accessibilityActions {
                    if let removal { Button(removal.label) { ask(removal) } }
                }
            }
        }
        .padding(.top, 9)
        .overlay(alignment: .top) { Rectangle().fill(Violet.line).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.name) models")
    }

    private func spokenValue(_ face: ModelRowFace) -> String {
        var out = [face.spoken]
        if let progress = item.install?.progress, face.bar || face.spoken == "Paused" {
            if let percent = progress.percent { out.append("\(percent) percent") }
            if let bytes = progress.formattedBytes { out.append(bytes) }
        }
        out.append(contentsOf: item.spokenResources)
        // the line says more than the purpose only when something is in the way
        if let line = face.line, line != item.purpose, face.spoken != "Paused" { out.append(line) }
        return out.joined(separator: ", ")
    }
}

/// A row's words as one element for VoiceOver; a row with a disclosure keeps its key as the element instead.
private struct RowWordsAccessibility: ViewModifier {
    let combined: Bool
    let label: String
    let value: String
    func body(content: Content) -> some View {
        if combined {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(value)
        } else {
            content
        }
    }
}

// MARK: - Models List View

struct LocalModelsListView: View {
    let entries: [LocalModelEntry]
    let installSnapshot: ModelInstallSnapshot
    var resourceSnapshot: ModelResourceSnapshot = ModelResourceSnapshot()
    let actionMessage: String?
    let locomoInstalling: Bool
    let actions: LocalModelsViewActions

    var scrolls = true
    /// the section's name, standing on one line with Refresh ("On this Mac" in Settings)
    var heading: String? = nil

    @State private var width: CGFloat = 640

    private var compact: Bool { width < ModelsLayout.compactBelow }

    /// A fixed order, so nothing moves when a model starts: what you talk to first, then what builds on it.
    private var groups: [LocalModelCategoryGroup] {
        let order: [LocalModelCategory] = [.localVoice, .appBuilding, .safetyAndSystem, .broVoice]
        return LocalModelsSummary(entries: entries.filter { $0.id != "locomo-music" }).groupedByPurpose.sorted {
            (order.firstIndex(of: $0.category) ?? order.count) < (order.firstIndex(of: $1.category) ?? order.count)
        }
    }

    /// What a start, an import or the Locomo plugin has to say, when no row is saying it already.
    private var message: String? {
        guard let msg = actionMessage, !msg.isEmpty, !msg.localizedCaseInsensitiveContains("locomo") else { return nil }
        return msg
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if let heading { ModelsSectionHeading(heading) }
                Spacer(minLength: 0)
                Button {
                    actions.onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Violet.inkSoft)
                .help("Check again")
                .accessibilityLabel("Refresh models")
                .accessibilityHint("Checks what is installed and running")
            }

            if let message {
                Text(message)
                    .font(Violet.text(12.5))
                    .foregroundStyle(Violet.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.bottom, 2)
            }

            if entries.isEmpty {
                Text("No models found on this Mac yet.")
                    .font(Violet.text(14))
                    .foregroundStyle(Violet.inkSoft)
                    .padding(.vertical, 8)
            } else if scrolls {
                ScrollView { groupList }
                    .frame(maxHeight: 460)
            } else {
                groupList
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: installSnapshot.lastAnnouncement?.id) { _, _ in
            if let message = installSnapshot.lastAnnouncement?.message {
                LocalModelsAccessibilityAnnouncer.announce(message)
            }
        }
    }

    private var groupList: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(groups) { group in
                groupSection(group)
            }
        }
    }

    private func groupSection(_ group: LocalModelCategoryGroup) -> some View {
        let rows = items(for: group)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Caps(title(for: group.category))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if group.category == .localVoice { installAllKey }
            }
            .padding(.horizontal, ModelsLayout.inset)
            .frame(minHeight: 26)

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    ModelRowView(item: item, compact: compact, actions: actions)
                    if index < rows.count - 1 {
                        Rectangle().fill(Violet.line).frame(height: 1)
                            .padding(.leading, ModelsLayout.inset)
                    }
                }
            }
            .modelsTile()
        }
    }

    private func title(for category: LocalModelCategory) -> String {
        switch category {
        case .localVoice: return "Voice and chat"
        case .appBuilding: return "Apps"
        case .safetyAndSystem: return "Safety and dictation"
        case .music: return "Music"
        case .broVoice: return "OpenAI voice"
        }
    }

    /// One key for everything voice and chat needs, only while both Inkling and the speech models are missing;
    /// with one of them missing, its own row holds the key.
    @ViewBuilder
    private var installAllKey: some View {
        let scope = installSnapshot.installAllScope
        if scope.canInstall, scope.includesInkling, scope.includesSpeechStack {
            Button(scope.canResume ? "Resume all" : "Install all") { actions.onInstallAll() }
                .buttonStyle(Pill(kind: .dark, height: 26))
                .fixedSize()
                .accessibilityLabel(scope.canResume ? "Resume installing voice and chat" : "Install everything for voice and chat")
                .accessibilityHint(scope.scopeSubtitle)
        }
    }

    // MARK: rows

    private func items(for group: LocalModelCategoryGroup) -> [ModelRowItem] {
        ModelRows.items(for: group.entries, installSnapshot: installSnapshot, resourceSnapshot: resourceSnapshot,
                        locomoInstalling: locomoInstalling)
    }
}

// MARK: - Agent & Host Wrapper Views

/// The one line at the top of Settings → Models, always shown: whether the local models run on this Mac
/// (MacGuidance.modelsPageLine, the same rules and words as setup).
struct ModelsGuidanceLine: View {
    @ObservedObject var host: HostModel
    /// the line says whether ChatGPT is connected: it follows the sign-in
    @ObservedObject private var chat = MacChat.shared

    var body: some View {
        Text(host.modelsGuidanceLine)
            .font(Violet.text(12.5)).lineSpacing(2)
            .foregroundStyle(Violet.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

struct AgentModelDetailsView: View {
    @ObservedObject var model: AgentModel

    var body: some View {
        LocalModelsListView(
            entries: model.localModels,
            installSnapshot: model.modelInstallSnapshot,
            resourceSnapshot: model.modelResourceSnapshot,
            actionMessage: model.modelActionMessage,
            locomoInstalling: model.locomoInstalling,
            actions: LocalModelsViewActions(
                onAction: model.performLocalModelAction,
                onInstallModel: model.installModel,
                onInstallAll: model.installAllLocalVoice,
                onCancelInstall: model.cancelInstall,
                onResumeInstall: model.resumeInstall,
                onRetryInstall: model.retryInstall,
                onStartModel: model.startModel,
                canChooseBuilder: model.codexSignIn == .signedIn,
                onRefresh: { model.refreshLocalModels(forceProbe: true) },
                onRemoveModel: model.removeModel,
                canRemoveModel: model.canRemoveModel,
                removalExplanation: model.removalExplanation,
                onRemovePart: model.removePart,
                canRemovePart: model.canRemovePart,
                partRemovalExplanation: model.partRemovalExplanation
            )
        )
        .onAppear {
            model.setModelsViewVisible(true)
            model.refreshLocalModels(forceProbe: true)
        }
        .onDisappear {
            model.setModelsViewVisible(false)
        }
    }
}

struct HostLocalModelsView: View {
    @ObservedObject var host: HostModel
    var scrolls = true
    var heading: String? = nil

    private var isInstallingLocomo: Bool {
        host.hostLocomoInstalling || host.tenants.values.contains(where: \.locomoInstalling)
    }

    var body: some View {
        LocalModelsListView(
            entries: host.localModels,
            installSnapshot: host.modelInstallSnapshot,
            resourceSnapshot: host.modelResourceSnapshot,
            actionMessage: host.modelActionMessage,
            locomoInstalling: isInstallingLocomo,
            actions: LocalModelsViewActions(
                onAction: host.performLocalModelAction,
                onInstallModel: host.installModel,
                onInstallAll: host.installAllLocalVoice,
                onCancelInstall: host.cancelInstall,
                onResumeInstall: host.resumeInstall,
                onRetryInstall: host.retryInstall,
                onStartModel: host.startModel,
                canChooseBuilder: host.tenants.values.contains { $0.codexSignIn == .signedIn },
                onRefresh: { host.refreshLocalModels(forceProbe: true) },
                onRemoveModel: host.removeModel,
                canRemoveModel: host.canRemoveModel,
                removalExplanation: host.removalExplanation,
                onRemovePart: host.removePart,
                canRemovePart: host.canRemovePart,
                partRemovalExplanation: host.partRemovalExplanation
            ),
            scrolls: scrolls,
            heading: heading
        )
        .onAppear {
            host.setModelsViewVisible(true)
            host.refreshLocalModels(forceProbe: true)
        }
        .onDisappear {
            host.setModelsViewVisible(false)
        }
    }
}
