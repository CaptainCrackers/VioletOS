// First-run setup asks which models to use, then where to build. Nothing here asks for a
// phone: setup ends on the Violet tab, where pairing already is, and Missions and the emulator are open from there.
// The rules are in Onboarding.swift.
import AppKit
import Combine
import SwiftUI

/// Somewhere the shell is asked to go from outside it (setup ending, the sidebar's models item, a fix under the chat).
enum ShellRequest: Equatable {
    case violetTab, models, missions, home, emulator

    /// a snapshot's scene, once setup is past
    init?(scene: OnboardingFixture.Scene) {
        switch scene {
        case .violet: self = .violetTab
        case .missions: self = .missions
        case .models: self = .models
        case .home: self = .home
        case .choose, .connecting, .failed: return nil
        }
    }
}

/// Carries those requests to whichever shell is showing, and where the user was across the change of shell that
/// pairing brings (the window swaps the Mac's conversation for the phone's).
final class ShellRouter: ObservableObject {
    static let shared = ShellRouter()
    @Published var pending: ShellRequest?
    /// Settings opens on Models (read as the page is made), and turns to it when already open
    var openModels = false
    @Published var modelsAsked = 0
    /// the phone was open beside the conversation
    var panel = false
}

/// First-run setup's state for the app: whether the choice is still to be made, what was chosen, and what follows
/// from it later (the download taken up again, the one new chat of a newly paired phone).
final class Onboarding: ObservableObject {
    @Published private(set) var record: OnboardingRecord
    /// the choice is still to be made: the window shows it in place of the app
    @Published private(set) var needed: Bool
    @Published var pick: ModelPath?
    @Published private(set) var support: LocalSupport
    /// this Mac's memory in GB, as the choice screen says it
    let memoryGB: Int
    let fixture: OnboardingFixture
    /// starts the install of what setup asked for (the host's)
    var startInstall: (Set<ModelInstallUnit>) -> Void = { _ in }
    /// the owner's ticks on the setup screen (nil: as SetupPlan.defaults has it)
    @Published var voiceTick: Bool? { didSet { change { $0.draftVoice = voiceTick } } }
    @Published var brainPick: SetupPlan.Brain? { didSet { change { $0.draftBrain = brainPick } } }
    var selectConversationAssistant: (ModelPath?) -> Void = { _ in }
    private let store: OnboardingStore
    private let facts: () -> MacFacts

    init(support folder: URL, codexHome: URL, savedPhones: Int,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         arguments: [String] = CommandLine.arguments, facts: @escaping () -> MacFacts) {
        fixture = .from(environment)
        self.facts = facts
        let mac = facts()
        support = LocalSupport.check(mac)
        memoryGB = MacGuidance.gigabytes(memory: mac.memoryBytes)
        let file = OnboardingStore(file: folder.appendingPathComponent("onboarding.json"))
        let memory = OnboardingStore(file: nil)
        let onDisk = fixture.fresh ? nil : file.load()
        let signals = ExistingSignals.gather(support: folder, codexHome: codexHome, savedPhones: savedPhones)
        switch OnboardingLaunch.decide(record: onDisk, signals: signals, arguments: arguments, fresh: fixture.fresh) {
        case .show:
            store = fixture.fresh ? memory : file
            record = onDisk ?? OnboardingRecord()
            needed = true
            // begun: a relaunch before the choice is made shows it again, even if ChatGPT was signed in meanwhile
            if onDisk == nil { store.save(record) }
        case .skip:
            store = onDisk == nil ? memory : file
            record = onDisk ?? .existingUser
            needed = false
        case .migrate:
            store = file
            record = .existingUser
            needed = false
            store.save(record)
        }
        pick = record.path ?? fixture.pick
        voiceTick = record.draftVoice
        brainPick = record.draftBrain
    }

    private func change(_ edit: (inout OnboardingRecord) -> Void) {
        var next = record
        edit(&next)
        guard next != record else { return }
        record = next
        store.save(next)
    }

    /// free space changes while the app is open: asked again when the window comes forward
    func refreshSupport() {
        let now = LocalSupport.check(facts())
        if now != support { support = now }
    }

    /// Setup ends: the choice is kept, the local models start arriving if they were chosen, and the app opens on
    /// a new chat with Preview beside it (pairing waits behind the banner at the top). No path (nil) is "set up later" with nothing to choose from.
    /// `installs` nil: what the path alone asks for (both local models with Local or Both).
    func complete(_ path: ModelPath?, voice: Bool? = nil, installs: Set<ModelInstallUnit>? = nil) {
        selectConversationAssistant(path)
        change { $0.path = path; $0.done = true; if let voice { $0.voice = voice } }
        needed = false
        ShellRouter.shared.pending = OnboardingRecord.firstPage == .newChat ? .emulator : .violetTab
        let units = installs ?? (path?.wantsLocal == true ? Set(ModelInstallUnit.allCases) : [])
        if !units.isEmpty { startInstall(units) }
    }

    /// The setup screen's ticks as they stand on this Mac.
    func plan(chatGPT: ChatGPTState) -> SetupPlan {
        var plan = SetupPlan.defaults(mac: mac, chatGPT: chatGPT)
        if let voiceTick { plan.voice = voiceTick }
        if let brainPick { plan.pick(brainPick) }
        return plan
    }

    /// The owner closed the connect banner: kept for this profile.
    func dismissConnectBanner() {
        change { $0.connectBannerDismissed = true }
    }

    /// ChatGPT was connected after a local-only choice: both are in use now.
    func connectedChatGPT() {
        guard record.done, record.path == .local else { return }
        change { $0.path = .both }
    }

    /// this Mac as it is now (the free space changes while the app is open)
    var mac: MacFacts { facts() }
    /// chip or memory rule the local models out here, whatever is installed
    var tooSmallForLocal: Bool { !LocalSupport.check(facts()).canRun }

    /// A local install was asked for (at setup, or in Settings → Models). On a Mac that cannot run the local
    /// models, an install from Settings leaves a ChatGPT choice as it is, so the chat keeps asking ChatGPT.
    /// Speech alone (Voice with ChatGPT as the brain) leaves the choice as it is.
    func requestedLocal(_ units: Set<ModelInstallUnit>) {
        guard record.done, record.path != nil || units.contains(.speechStack) else { return }
        let tooSmall = tooSmallForLocal
        change { $0.requestedLocal(units, tooSmall: tooSmall) }
    }

    func removedSpeech() {
        guard record.done else { return }
        change { $0.voice = false }
    }

    /// The user cancelled the local install: a launch does not take it up again.
    func pausedLocal() {
        guard record.done, record.path?.wantsLocal == true else { return }
        change { $0.localPaused = true }
    }

    func acknowledge(_ level: Int) {
        guard level > record.acknowledged else { return }
        change { $0.acknowledged = level }
    }

}

// MARK: the choice

/// First run: which models Violet thinks with. One screen; ChatGPT's sign-in happens on it.
struct OnboardingView: View {
    @ObservedObject var onboarding: Onboarding
    @ObservedObject var chat: MacChat
    @ObservedObject var host: HostModel
    @AppStorage("appearance") private var appearance: Appearance = .system
    @AppStorage("keyTone") private var keyTone: KeyTone = .black
    @AppStorage("theme") private var theme: Theme = .aluminium
    /// the user asked to connect ChatGPT: setup ends when it is signed in
    @State private var connecting = false
    @State private var choosingWorkflow = false
    @State private var quickStart = false
    @State private var handoff: AgentDraft.Outcome?
    @State private var deferredModels = false


    private var chatGPT: ChatGPTState {
        if !MacChat.available { return .unavailable }
        if chat.signInPhase == .waiting { return .waiting }
        if chat.account != nil || chat.status == .ready { return .signedIn(chat.account) }
        if chat.signInPhase == .failed { return .didNotFinish }
        switch chat.status {
        // between the browser coming back and ChatGPT answering, the sign-in still stands
        case .off, .starting: return connecting ? .waiting : .unknown
        default: return .signedOut
        }
    }

    private var plan: SetupPlan { onboarding.plan(chatGPT: chatGPT) }

    var body: some View {
        let plan = plan
        Group {
            if choosingWorkflow || quickStart {
                workflowChoice
            } else {
                modelChoice(plan)
            }
        }
        .frame(width: 600)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id("\(keyTone.rawValue)-\(theme.rawValue)")
        .background(Violet.ground)
        .background(WindowChrome())
        .preferredColorScheme(appearance.scheme)
        .onAppear { chat.start(); onboarding.refreshSupport() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in onboarding.refreshSupport() }
        .onReceive(NotificationCenter.default.publisher(for: Snapshot.show)) { note in
            guard onboarding.fixture.fresh,
                  let scene = (note.object as? String).flatMap(OnboardingFixture.Scene.init) else { return }
            switch scene {
            case .choose: choosingWorkflow = false
            case .connecting, .failed:
                if self.plan.chatGPTButton == .signIn { signIn() }
            case .violet, .missions, .models, .home:
                guard self.plan.next == .finish, let path = self.plan.path else { return }
                onboarding.complete(path, voice: self.plan.voiceOn, installs: self.plan.installs)
                ShellRouter.shared.pending = ShellRequest(scene: scene)
            }
        }
        .onChange(of: chatGPT) { _, now in
            guard connecting else { return }
            if now.signedIn {
                connecting = false
                if onboarding.needed && self.plan.next == .finish { finish(self.plan) }
            } else if now == .didNotFinish || now == .signedOut {
                connecting = false
            }
        }
    }

    private func modelChoice(_ plan: SetupPlan) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 10) {
                Text(SetupPlan.title)
                    .font(Violet.display(34)).tracking(-0.34).foregroundStyle(Violet.ink)
                    .accessibilityAddTraits(.isHeader)
                PhoneAndLaptopDoodle()
                    .stroke(Violet.inkSoft, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 150, height: 64)
                    .accessibilityHidden(true)
                Text(SetupPlan.subtitle).font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
            }
            .frame(maxWidth: .infinity)
            HStack(alignment: .top, spacing: 12) {
                column("Voice") {
                    option(title: SetupPlan.voiceTitle, size: SetupPlan.voiceSize,
                           line: plan.fitProblem(plan.voiceFit),
                           what: SetupPlan.voiceWhat,
                           on: plan.voiceOn, enabled: plan.voiceFit.ok && plan.chatGPT != .waiting,
                           problem: !plan.voiceFit.ok) {
                        onboarding.voiceTick = !plan.voiceOn
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(SetupPlan.speechModels, id: \.name) { model in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("•").foregroundStyle(Violet.inkFaint)
                                (Text(model.name).foregroundStyle(Violet.ink) + Text(" – " + model.does).foregroundStyle(Violet.inkSoft))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(Violet.text(12))
                        }
                    }
                    .padding(.horizontal, 4)
                }
                column("Brain") {
                    ForEach(SetupPlan.Brain.choices, id: \.self) { brainCard(plan, $0) }
                }
            }
            .padding(.top, 24)
            HStack(spacing: 8) {
                Text(plan.totalLine).font(Violet.text(12.5).monospacedDigit()).foregroundStyle(Violet.inkSoft)
                Spacer()
                if plan.chatGPT != .waiting {
                    Button(SetupWorkflow.externalAgent.title, action: showAgentSetup)
                        .buttonStyle(Pill(height: 34))
                        .help("Skip model setup and use Violet’s emulator with your coding agent")
                        .accessibilityIdentifier("setup.use_own_agent")
                }
                if plan.setupLater {
                    Button("Set up later") { deferredModels = true; choosingWorkflow = true }
                        .buttonStyle(Pill(height: 34))
                } else if plan.chatGPT == .waiting {
                    Button("Cancel sign-in") { connecting = false; chat.cancelSignIn() }
                        .buttonStyle(Pill(height: 34)).keyboardShortcut(.cancelAction)
                } else {
                    Button("Continue") { finish(plan) }
                        .buttonStyle(Pill(kind: .dark, height: 34))
                        .keyboardShortcut(.defaultAction)
                        .disabled(!plan.canContinue)
                        .accessibilityIdentifier("setup.continue")
                }
            }
            .padding(.top, 18)
        }
    }

    private func showAgentSetup() {
        handoff = nil
        quickStart = true
    }

    private var workflowChoice: some View {
        VStack(spacing: 0) {
            if quickStart {
                CodingSetupDoodle()
                    .stroke(Violet.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 332, height: 134)
                    .accessibilityHidden(true)
                    .padding(.bottom, 24)
                Text(SetupWorkflow.externalAgent.title)
                    .font(Violet.display(36)).tracking(-0.6)
                    .padding(.bottom, 10)
                AgentHandoffButtons(result: $handoff, onboarding: true)
                    .frame(width: 364)
                HStack {
                    Button("Back") { quickStart = false }
                        .accessibilityIdentifier("setup.workflow.back")
                    Spacer()
                    Button("Open emulator") { finishWorkflow(.externalAgent) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("setup.workflow.open")
                }
                .buttonStyle(Pill(height: 40))
                .padding(.top, 18)
            } else {
                Text("Where do you want to work?")
                    .font(Violet.display(36)).tracking(-0.6)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 34)
                workflowRow(.externalAgent, icon: "chevron.left.forwardslash.chevron.right",
                            id: "setup.workflow.external", action: showAgentSetup)
                .padding(.bottom, 12)
                workflowRow(.violet, icon: "ellipsis.bubble", id: "setup.workflow.violet") {
                    finishWorkflow(.violet)
                }
                HStack {
                    Button("Back") { choosingWorkflow = false; deferredModels = false }
                        .accessibilityIdentifier("setup.workflow.back")
                    Spacer()
                }
                .buttonStyle(Pill(height: 40))
                .padding(.top, 32)
            }
        }
        .foregroundStyle(Violet.ink)
        .frame(width: 534)
    }

    private func workflowRow(_ choice: SetupWorkflow, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 20) {
                Image(systemName: icon).font(.system(size: 28, weight: .light)).frame(width: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(choice.title).font(Violet.text(17).weight(.medium))
                    Text(choice.subtitle).font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .light))
                    .foregroundStyle(Violet.inkSoft)
            }
            .padding(22)
            .frame(maxWidth: .infinity, minHeight: 90)
            .background(Violet.line, in: RoundedRectangle(cornerRadius: 18))
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(PressScale())
        .accessibilityIdentifier(id)
    }

    private func finishWorkflow(_ workflow: SetupWorkflow) {
        guard onboarding.needed else { return }
        // The shortcut on the first screen bypasses model sign-in and downloads. Back returns to that screen.
        if deferredModels || !choosingWorkflow {
            if workflow == .externalAgent { ExternalWorkspace.shared.selectExternal() }
            onboarding.complete(nil, voice: false, installs: [])
        } else {
            let chosen = plan
            guard let path = chosen.path, chosen.next == .finish else {
                choosingWorkflow = false
                return
            }
            if workflow == .externalAgent { ExternalWorkspace.shared.selectExternal() }
            onboarding.complete(path, voice: chosen.voiceOn, installs: chosen.installs)
        }
    }

    private func finish(_ plan: SetupPlan) {
        guard onboarding.needed, !connecting else { return }
        switch plan.next {
        case .disabled: return
        case .signIn: signIn()
        case .finish:
            guard plan.path != nil else { return }
            choosingWorkflow = true
        }
    }

    private func signIn() {
        connecting = true
        chat.signIn()
    }

    private func column<Content: View>(_ heading: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heading).font(Violet.display(22)).foregroundStyle(Violet.ink)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func option(title: String, size: String, line: String?, what: String, on: Bool, enabled: Bool, problem: Bool,
                        toggle: @escaping () -> Void) -> some View {
        Button {
            var swap = Transaction()
            swap.disablesAnimations = true
            withTransaction(swap) { toggle() }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(on ? Violet.live : Violet.inkFaint)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title).font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                        Text(size).font(Violet.text(12).monospacedDigit()).foregroundStyle(Violet.inkSoft)
                    }
                    Text(what).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                    if let line {
                        Text(line).font(Violet.text(12))
                            .foregroundStyle(problem ? Violet.problemInk : Violet.inkFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .disabled(!enabled)
        .opacity(problem ? 0.6 : 1)
        .accessibilityLabel([title, size, what, line ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// a line under a ChatGPT card only when there is news: signed in, waiting, didn't finish, or not available
    private func chatGPTNote(_ plan: SetupPlan) -> String? {
        if plan.chatGPT == .didNotFinish, let problem = chat.signInProblem { return problem }
        switch plan.chatGPT {
        case .signedOut, .unknown: return "Continue to sign in with ChatGPT."
        default: return plan.chatGPTLine
        }
    }

    /// The selected card explains what Continue will do.
    private func brainCard(_ plan: SetupPlan, _ choice: SetupPlan.Brain) -> some View {
        let picked = plan.brain == choice
        let needsInkling = choice != .chatGPT
        let problem = needsInkling ? plan.fitProblem(plan.inklingFit) : nil
        let usesChatGPT = choice != .inkling
        let title: String = switch choice { case .inkling: "Inkling"; case .chatGPT: "ChatGPT"; case .both: "Both"; case .unselected: "" }
        let what: String = switch choice {
        case .inkling: SetupPlan.inklingWhat
        case .chatGPT: SetupPlan.chatGPTWhat
        case .both: SetupPlan.bothWhat
        case .unselected: ""
        }
        let enabled = problem == nil && plan.chatGPT != .waiting && !(usesChatGPT && plan.chatGPT == .unavailable)
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                var swap = Transaction()
                swap.disablesAnimations = true
                withTransaction(swap) { onboarding.brainPick = picked ? .unselected : choice }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: picked ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16, weight: .light))
                        .foregroundStyle(picked ? Violet.live : Violet.inkFaint)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(title).font(Violet.text(15).weight(.medium)).foregroundStyle(Violet.ink)
                            if needsInkling {
                                Text(SetupPlan.inklingSize).font(Violet.text(12).monospacedDigit()).foregroundStyle(Violet.inkSoft)
                            }
                        }
                        Text(what).font(Violet.text(12.5)).foregroundStyle(Violet.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                        if let problem {
                            Text(problem).font(Violet.text(12)).foregroundStyle(Violet.problemInk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .disabled(!enabled)
            .accessibilityIdentifier("setup.brain." + choice.rawValue)
            if picked && usesChatGPT {
                HStack(spacing: 10) {
                    if plan.chatGPT == .waiting { AgentRing(mode: .load).frame(width: 15, height: 15) }
                    else if plan.chatGPT.signedIn { Image(systemName: "checkmark.circle.fill").foregroundStyle(Violet.live) }
                    if let note = chatGPTNote(plan) {
                        Text(note).font(Violet.text(12))
                            .foregroundStyle(plan.chatGPT == .didNotFinish ? Violet.problemInk : Violet.inkFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.leading, 26)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous).fill(Violet.raised))
        .overlay(RoundedRectangle(cornerRadius: Violet.tile, style: .continuous)
            .strokeBorder(picked ? Violet.live.opacity(0.6) : .clear, lineWidth: 1))
        .opacity(enabled || picked ? 1 : 0.6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title). \(what) \(problem ?? "")")
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

/// A phone and a laptop in a loose hand-drawn line, as the website draws them.
struct PhoneAndLaptopDoodle: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * w, y: r.minY + y * h) }
        // the laptop's screen, a little wobbly
        p.move(to: pt(0.30, 0.10))
        p.addQuadCurve(to: pt(0.86, 0.08), control: pt(0.58, 0.06))
        p.addQuadCurve(to: pt(0.88, 0.74), control: pt(0.89, 0.40))
        p.addQuadCurve(to: pt(0.31, 0.75), control: pt(0.60, 0.77))
        p.addQuadCurve(to: pt(0.30, 0.10), control: pt(0.28, 0.42))
        // its base
        p.move(to: pt(0.22, 0.80))
        p.addQuadCurve(to: pt(0.97, 0.80), control: pt(0.60, 0.78))
        p.addQuadCurve(to: pt(0.92, 0.92), control: pt(0.97, 0.88))
        p.addQuadCurve(to: pt(0.26, 0.93), control: pt(0.58, 0.95))
        p.addQuadCurve(to: pt(0.22, 0.80), control: pt(0.21, 0.88))
        // the phone in front, to the left
        p.move(to: pt(0.06, 0.30))
        p.addQuadCurve(to: pt(0.20, 0.29), control: pt(0.13, 0.27))
        p.addQuadCurve(to: pt(0.21, 0.95), control: pt(0.23, 0.62))
        p.addQuadCurve(to: pt(0.07, 0.96), control: pt(0.14, 0.98))
        p.addQuadCurve(to: pt(0.06, 0.30), control: pt(0.04, 0.63))
        // its speaker, and a little spark between the two
        p.move(to: pt(0.115, 0.36)); p.addLine(to: pt(0.155, 0.355))
        p.move(to: pt(0.44, 0.38)); p.addQuadCurve(to: pt(0.56, 0.40), control: pt(0.50, 0.30))
        p.move(to: pt(0.58, 0.44)); p.addQuadCurve(to: pt(0.72, 0.42), control: pt(0.66, 0.54))
        return p
    }
}

// MARK: the sidebar's item

/// The local models, quietly, above Settings: how far the download is, that it stopped, that local chat is ready.
/// A click opens Settings → Models; the download itself is followed, retried and resumed there.
struct SidebarModelsItem: View {
    @ObservedObject var host: HostModel
    @ObservedObject var onboarding: Onboarding
    let open: () -> Void

    private var badge: LocalModelsBadge {
        LocalModelsBadge.from(snapshot: host.modelInstallSnapshot, record: onboarding.record,
                              inkling: NanoServer.inklingState,
                              startFailed: host.macModels.inklingFailure != nil ||
                                  host.tenants.values.contains { $0.inklingFailure != nil })
    }

    var body: some View {
        let badge = badge
        ZStack {
            if badge != .hidden {
                Button {
                    onboarding.acknowledge(badge.acknowledges)
                    open()
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            glyph(badge).frame(width: 16)
                            Text(badge.title).lineLimit(1)
                            Spacer(minLength: 4)
                            if let trailing = badge.trailing {
                                Text(trailing).font(Violet.text(11.5).monospacedDigit())
                                    .foregroundStyle(badge == .failed ? Violet.problemInk : Violet.inkSoft)
                                    .lineLimit(1)
                                    .contentTransition(.numericText())
                            }
                        }
                        if case .working(let percent?, _) = badge {
                            bar(Double(percent) / 100).padding(.leading, 26)
                        }
                    }
                    .font(Violet.text(13.5))
                    .foregroundStyle(Violet.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SidebarRow())
                .help(badge.help)
                .accessibilityLabel([badge.title, badge.trailing].compactMap { $0 }.joined(separator: ", "))
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: badge == .hidden)
        .onChange(of: badge) { _, now in
            if now == .inklingFailed || now == .starting { host.log("Local models sidebar: " + (now.trailing ?? now.title)) }
            guard let words = now.announcement else { return }
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    @ViewBuilder private func glyph(_ badge: LocalModelsBadge) -> some View {
        switch badge {
        case .working, .starting:
            AgentRing(mode: .load).frame(width: 15, height: 15)
        case .failed, .inklingFailed:
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 12.5)).foregroundStyle(Violet.problemInk)
        case .paused:
            Image(systemName: "pause.circle").font(.system(size: 13)).foregroundStyle(Violet.inkSoft)
        case .installed, .ready, .hidden:
            Circle().fill(Violet.live).frame(width: 7, height: 7)
        }
    }

    private func bar(_ fraction: Double) -> some View {
        GeometryReader { g in
            Capsule().fill(Violet.fill).overlay(alignment: .leading) {
                Capsule().fill(Violet.live).frame(width: max(4, g.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 3)
        .animation(Violet.spring, value: fraction)
    }
}


// The agent window alongside Violet's narrow sidebar and emulator.
private struct CodingSetupDoodle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        func line(_ points: [CGPoint]) {
            guard let first = points.first else { return }
            p.move(to: first)
            for point in points.dropFirst() { p.addLine(to: point) }
        }
        p.addRoundedRect(in: CGRect(x: 47, y: 9, width: 175, height: 145), cornerSize: CGSize(width: 10, height: 10))
        p.addRoundedRect(in: CGRect(x: 272, y: 9, width: 102, height: 145), cornerSize: CGSize(width: 10, height: 10))
        line([CGPoint(x: 48, y: 29), CGPoint(x: 221, y: 28)])
        line([CGPoint(x: 272, y: 29), CGPoint(x: 373, y: 28)])
        line([CGPoint(x: 292, y: 29), CGPoint(x: 291, y: 153)])
        for x in [58, 65, 72, 282, 289, 296] {
            p.addEllipse(in: CGRect(x: CGFloat(x), y: 18, width: 1.5, height: 1.5))
        }
        line([CGPoint(x: 115, y: 72), CGPoint(x: 94, y: 91), CGPoint(x: 115, y: 108)])
        line([CGPoint(x: 143, y: 63), CGPoint(x: 126, y: 117)])
        line([CGPoint(x: 153, y: 72), CGPoint(x: 175, y: 90), CGPoint(x: 154, y: 109)])
        line([CGPoint(x: 232, y: 84), CGPoint(x: 246, y: 82), CGPoint(x: 263, y: 85)])
        line([CGPoint(x: 255, y: 77), CGPoint(x: 263, y: 85), CGPoint(x: 253, y: 90)])
        for y in [42, 50, 58] {
            line([CGPoint(x: 278, y: y), CGPoint(x: 286, y: y)])
        }
        p.addRoundedRect(in: CGRect(x: 304, y: 38, width: 58, height: 106), cornerSize: CGSize(width: 12, height: 12))
        line([CGPoint(x: 327, y: 43), CGPoint(x: 339, y: 43)])
        line([CGPoint(x: 325, y: 138), CGPoint(x: 341, y: 138)])
        p.move(to: CGPoint(x: 334, y: 74))
        p.addCurve(to: CGPoint(x: 349, y: 92), control1: CGPoint(x: 345, y: 74), control2: CGPoint(x: 350, y: 83))
        p.addCurve(to: CGPoint(x: 331, y: 107), control1: CGPoint(x: 348, y: 102), control2: CGPoint(x: 341, y: 108))
        p.addCurve(to: CGPoint(x: 317, y: 89), control1: CGPoint(x: 322, y: 106), control2: CGPoint(x: 316, y: 99))
        p.addCurve(to: CGPoint(x: 334, y: 74), control1: CGPoint(x: 318, y: 79), control2: CGPoint(x: 325, y: 73))
        return p.applying(CGAffineTransform(scaleX: rect.width / 420, y: rect.height / 166))
    }
}
