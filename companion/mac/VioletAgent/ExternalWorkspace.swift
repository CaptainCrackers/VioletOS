import AppKit
import SwiftUI

// A source checkout is optional. It never replaces Violet's own toolchain, emulator or chat workspace.
struct AgentCheckout {
    let folder: URL
    let revision: String
    static let origin = "https://github.com/Immortal-Protocols/VioletOS.git"
    enum Problem: Error {
        case occupied, tools, download, disk
        var message: String {
            switch self {
            case .occupied: return "The source folder is already in use. Move it aside to retry."
            case .tools: return "Install Apple’s Command Line Tools to download the source."
            case .download: return "Couldn’t download VioletOS from GitHub. Check your connection."
            case .disk: return "Couldn’t save VioletOS. Check free space and folder permissions."
            }
        }
    }

    func prepare() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.path) {
            // Never reset, clean, or run a command in an existing checkout.
            let config = folder.appendingPathComponent(".git/config")
            guard let text = try? String(contentsOf: config, encoding: .utf8),
                  text.contains("url = " + Self.origin + "\n"),
                  ["companion/mac/project.yml", "tools/violet_emu.py"].allSatisfy({
                      fm.fileExists(atPath: folder.appendingPathComponent($0).path)
                  }) else { throw Problem.occupied }
            return
        }
        let parent = folder.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(".violet-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        func run(_ tool: String, _ args: [String], _ failure: Problem) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/" + tool)
            p.arguments = args
            p.currentDirectoryURL = stage
            p.environment = ["PATH": "/usr/bin:/bin", "HOME": fm.homeDirectoryForCurrentUser.path,
                             "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_GLOBAL": "/dev/null",
                             "GIT_CONFIG_NOSYSTEM": "1", "GIT_HTTP_LOW_SPEED_LIMIT": "1024",
                             "GIT_HTTP_LOW_SPEED_TIME": "30"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { throw failure }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw failure }
        }
        try run("xcode-select", ["-p"], .tools)
        try run("git", ["init", "-q"], .tools)
        try run("git", ["remote", "add", "origin", Self.origin], .disk)
        try run("git", ["fetch", "--no-tags", "--depth=1", "origin", revision], .download)
        try run("git", ["checkout", "-b", "violet-local", "FETCH_HEAD"], .disk)
        try fm.moveItem(at: stage, to: folder)
    }
}

final class ExternalWorkspace: ObservableObject {
    static let shared = ExternalWorkspace()
    private let defaults = AgentIsolation.defaults
    private let support = AgentIsolation.effectiveSupportDirectory()
    private let checkout: AgentCheckout
    @Published private(set) var external: Bool
    @Published private(set) var chatHidden: Bool
    @Published private(set) var status = ""
    @Published private(set) var failed = false
    @Published private(set) var ready = false
    @Published private(set) var feedback = ""
    private var preparing = false

    private init() {
        external = defaults.bool(forKey: "externalAgent")
        chatHidden = defaults.bool(forKey: "chatHidden")
        let home = AgentIsolation.isIsolated ? support : FileManager.default.homeDirectoryForCurrentUser
        // Unpublished Previews have no release stamp. Use their published 1.4.4 base.
        let stamp = Bundle.main.object(forInfoDictionaryKey: "VioletSourceCommit") as? String
        checkout = AgentCheckout(folder: home.appendingPathComponent("Developer/VioletOS"),
            revision: stamp ?? "1d5dfaa1fcf64d0f119b57af72bd1583fe238edc")
        if external { prepare() }
    }

    func selectExternal() {
        external = true
        defaults.set(true, forKey: "externalAgent")
        setChatHidden(true)
        prepare()
    }

    func setChatHidden(_ value: Bool) {
        chatHidden = value
        defaults.set(value, forKey: "chatHidden")
    }

    func prepare() {
        guard !preparing, !ready else { return }
        preparing = true
        failed = false
        ready = false
        status = "Downloading VioletOS source…"
        DispatchQueue.global(qos: .utility).async { [checkout] in
            var issue: AgentCheckout.Problem?
            do { try checkout.prepare() }
            catch { issue = (error as? AgentCheckout.Problem) ?? .disk }
            DispatchQueue.main.async { [self, issue] in
                preparing = false
                failed = issue != nil
                ready = !failed
                status = issue?.message ?? "VioletOS source is ready"
            }
        }
    }

    func reveal() { NSWorkspace.shared.activateFileViewerSelecting([checkout.folder]) }

    // Copying the setup never navigates away, changes a chat preference or requires a checkout.
    func previewHandoff(_ agent: CodingAgent) -> AgentDraft.Outcome {
        do {
            try AgentSkill.stagePreview(support: support, explicitProfile: AgentIsolation.requestedSupportDirectory != nil)
        } catch {
            return .saveFailed
        }
        let prompt = AgentSkill.previewPrompt(support: support, checkout: checkout.folder)
        return AgentDraft.share(agent, text: prompt) ? .copied(agent) : .copyFailed
    }

    func clearFeedback() { feedback = "" }

    func handoff(_ agent: CodingAgent) {
        do {
            try AgentSkill.stage(support: support)
        } catch {
            feedback = "Couldn’t save the skill. Check disk space."
            return
        }
        let prompt = AgentSkill.prompt(support: support, checkout: checkout.folder)
        let copied = AgentDraft.share(agent, text: prompt)
        feedback = agent.feedback(copied: copied)
    }
}

struct AgentHandoffButtons: View {
    @ObservedObject private var workspace = ExternalWorkspace.shared

    var body: some View {
        VStack(spacing: 10) {
            Text("Choose an agent to copy the setup prompt.\nNo prompt? Paste in a new chat with ⌘V.")
                .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("handoff.instructions")
                .padding(.bottom, 10)
            ForEach(CodingAgent.allCases, id: \.self) { agent in
                Button {
                    workspace.handoff(agent)
                } label: {
                    HStack(spacing: 8) {
                        if agent != .other {
                            Self.mark(agent).frame(width: 21, height: 21).accessibilityHidden(true)
                        }
                        Text(agent.rawValue)
                    }
                    .frame(width: 112)
                }
                .buttonStyle(Pill(kind: .dark, height: 44))
                .accessibilityIdentifier("handoff." + agent.rawValue.lowercased())
            }
            Text(workspace.feedback.isEmpty ? " " : workspace.feedback)
                .font(Violet.text(13)).foregroundStyle(Violet.inkSoft)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("handoff.feedback")
        }
        .onAppear { workspace.clearFeedback() }
    }

    fileprivate static func mark(_ agent: CodingAgent) -> some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 24, y: size.height / 24)
            var path = Path()
            if agent == .codex {
                path.move(to: CGPoint(x: 6, y: 20))
                for (x,y,cx,cy) in [(2,15,2,19),(6,6,1,6),(16,5,10,0),(22,11,22,5),(17,20,24,21),(6,20,12,23)] {
                    path.addQuadCurve(to: CGPoint(x:x,y:y), control: CGPoint(x:cx,y:cy))
                }
                path.move(to: CGPoint(x:7,y:9))
                path.addLine(to: CGPoint(x:10,y:12))
                path.addLine(to: CGPoint(x:7,y:15))
                path.move(to: CGPoint(x:13,y:15))
                path.addLine(to: CGPoint(x:17,y:15))
            } else {
                let lengths: [CGFloat] = [10,11,8,10,11,9]
                for i in 0..<14 {
                    let angle = CGFloat(i) * .pi / 7 + 0.1
                    let r = lengths[i % lengths.count]
                    path.move(to: CGPoint(x:12,y:12))
                    path.addLine(to: CGPoint(x:12+r*cos(angle),y:12+r*sin(angle)))
                }
            }
            context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Sidebar and compact Preview share a single-click copy action. Keep the result local to this presentation.
struct AgentSetupButton<Label: View>: View {
    var showEmulator: (() -> Void)? = nil
    @ViewBuilder var label: Label
    @State private var result: AgentDraft.Outcome?

    var body: some View {
        Button {
            result = ExternalWorkspace.shared.previewHandoff(.other)
        } label: { label }
        .help("Copy a setup prompt for Codex, Claude Code, or another coding agent")
        .accessibilityHint("Copies a prompt to connect your coding agent to Violet’s emulator")
        .popover(isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } }),
                 arrowEdge: showEmulator == nil ? .top : .trailing) {
            VStack(alignment: .leading, spacing: 16) {
                if let result {
                    PreviewHandoffActions(result: result) { self.result = ExternalWorkspace.shared.previewHandoff($0) }
                }
                if let showEmulator {
                    Button {
                        result = nil
                        showEmulator()
                    } label: {
                        SwiftUI.Label("Show emulator only", systemImage: "iphone")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(Pill(kind: .dark, height: 36))
                    .accessibilityIdentifier("handoff.emulator")
                }
            }
            .frame(width: 288)
            .padding(20)
            .background(Violet.raised)
        }
    }
}

private struct PreviewHandoffActions: View {
    let result: AgentDraft.Outcome
    let copy: (CodingAgent) -> Void
    private let installed = CodingAgent.installed

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Label(result.title, systemImage: result.copied ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(Violet.text(15).weight(.semibold))
                    .foregroundStyle(result.copied ? Violet.ink : Violet.problemInk)
                    .accessibilityIdentifier("handoff.feedback")
                Text(result.instructions)
                    .font(Violet.text(14)).foregroundStyle(Violet.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("handoff.instructions")
            }
            Button {
                copy(.other)
            } label: {
                Label(result.copied ? "Copy again" : "Try again", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(Pill(height: 34))
            .accessibilityIdentifier("handoff.other")
            if !installed.isEmpty {
                HStack(spacing: 8) {
                    ForEach(installed, id: \.self) { agent in
                        Button {
                            copy(agent)
                        } label: {
                            HStack(spacing: 6) {
                                AgentHandoffButtons.mark(agent).frame(width: 16, height: 16).accessibilityHidden(true)
                                Text(agent.rawValue)
                                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .medium))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(Pill(height: 34))
                        .accessibilityLabel("Open in " + agent.rawValue)
                        .help("Copy the prompt and open a draft in " + agent.rawValue)
                        .accessibilityIdentifier("handoff." + agent.rawValue.lowercased())
                    }
                }
            }
        }
    }
}
