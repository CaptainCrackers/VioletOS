import AppKit
import Combine
import SwiftUI

final class WhatsNewController: ObservableObject {
    @Published private(set) var presented = false
    let notes: MacReleaseNotes?
    let version: String
    private var history: WhatsNewHistory
    private var offered = false

    init(support: URL, bundle: Bundle = .main) {
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        history = WhatsNewHistory(support: support, current: version,
                                  established: WhatsNewHistory.establishedProfile(at: support))
        notes = MacReleaseNotes.load(data: bundle.url(forResource: "whats-new", withExtension: "json").flatMap { try? Data(contentsOf: $0) },
            version: version, build: build, hasImage: { bundle.url(forResource: "whats-new-\($0)", withExtension: "png").flatMap { NSImage(contentsOf: $0) } != nil })
    }

    func foreground(eligible: Bool) {
        guard eligible, !offered, !presented else { return }
        history.synchronize()
        guard history.owesPresentation else { return }
        offered = true
        guard let notes, !notes.features.isEmpty else { history.dismiss(); return }
        presented = true
    }

    func reopen() { offered = true; presented = true }
    func dismiss() { history.dismiss(); presented = false }
}

/// Stays in the existing host window. The conversation underneath retains drafts and navigation.
struct WhatsNewPresentation: ViewModifier {
    @ObservedObject var controller: WhatsNewController
    let onboarding: Bool
    let pairing: Bool
    @ObservedObject private var updater = AppUpdater.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var window: NSWindow?
    @State private var previousResponder: NSResponder?


    func body(content: Content) -> some View {
        content
            .accessibilityHidden(controller.presented)
            .disabled(controller.presented)
            .overlay {
                if controller.presented {
                    WhatsNewView(controller: controller)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                        .zIndex(20)
                }
            }
            .animation(reduceMotion ? nil : .timingCurve(0.16, 1, 0.3, 1, duration: controller.presented ? 0.38 : 0.32), value: controller.presented)
            .background(WhatsNewWindowReader { found in
                DispatchQueue.main.async { window = found; evaluate() }
            })
            .onAppear { evaluate() }
            .onChange(of: controller.presented) { _, shown in
                if shown { previousResponder = window?.firstResponder }
                else if window?.isKeyWindow == true, let previousResponder {
                    window?.makeFirstResponder(previousResponder)
                    self.previousResponder = nil
                }
            }
            .onChange(of: onboarding) { _, _ in evaluate() }
            .onChange(of: pairing) { _, _ in evaluate() }
            .onChange(of: updater.showUpdateSheet) { _, _ in evaluate() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in evaluate() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in evaluate() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in evaluate() }

    }

    private func evaluate() {
        let automation = PreviewScreen.requested != nil || Snapshot.directory != nil
        controller.foreground(eligible: !automation && !onboarding && !pairing && !updater.showUpdateSheet
            && NSApp.isActive && window?.isKeyWindow == true && window?.attachedSheet == nil)
    }
}

private struct WhatsNewWindowReader: NSViewRepresentable {
    let read: (NSWindow?) -> Void
    final class View: NSView {
        var read: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); read?(window) }
    }
    func makeNSView(context: Context) -> View { let view = View(); view.read = read; return view }
    func updateNSView(_ view: View, context: Context) { view.read = read }
}

struct WhatsNewView: View {
    @ObservedObject var controller: WhatsNewController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var headingFocused: Bool
    private var ink: Color { colorScheme == .dark ? Color(white: 0.92) : .black }
    private var ground: Color { colorScheme == .dark ? Color(white: 0.043) : .white }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center) {
                        Text("What’s new")
                            .font(.custom("Inter-Light", size: 34)).tracking(-0.68)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityFocused($headingFocused)
                            .accessibilityIdentifier("whatsnew.heading")
                        Spacer(minLength: 20)
                        WhatsNewSquiggle(ink: ink, reduceMotion: reduceMotion)
                            .frame(width: 36, height: 36).accessibilityHidden(true)
                    }
                    Text("Violet for Mac \(controller.version)\(controller.notes.map { " · \($0.date)" } ?? "")")
                        .font(.custom("Inter-Regular", size: 14)).foregroundStyle(ink.opacity(0.56))
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 34) {
                        if let notes = controller.notes {
                            if notes.features.isEmpty {
                                Text("There are no new features to share in this version.").foregroundStyle(ink.opacity(0.56))
                            }
                            ForEach(Array(notes.features.enumerated()), id: \.offset) { _, feature in
                                HStack(alignment: .center, spacing: 20) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(feature.title).font(.custom("Inter-Medium", size: 17))
                                        Text(feature.line).font(.custom("Inter-Regular", size: 14))
                                            .foregroundStyle(ink.opacity(0.56)).lineSpacing(3)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Image("whats-new-\(feature.mark)")
                                        .renderingMode(.template).resizable().interpolation(.high)
                                        .frame(width: 48, height: 48).accessibilityHidden(true)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        } else {
                            Text("Release notes aren’t available in this build.")
                                .font(.custom("Inter-Regular", size: 14)).foregroundStyle(ink.opacity(0.56))
                        }
                    }
                    .padding(.top, 45)
                }
                .frame(maxWidth: 420, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 60).padding(.bottom, 34)
                .frame(maxWidth: .infinity)
            }
            Button("Go to Violet") { controller.dismiss() }
                .font(.custom("Inter-Medium", size: 17))
                .buttonStyle(WhatsNewAction(ink: ink, ground: ground))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("whatsnew.dismiss")
                .padding(12)
        }
        .foregroundStyle(ink).background(ground)
        .onExitCommand { controller.dismiss() }
        .onAppear { headingFocused = true }
        .accessibilityIdentifier("whatsnew.screen")
    }
}

private struct WhatsNewAction: ButtonStyle {
    let ink: Color
    let ground: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(maxWidth: .infinity).frame(height: 63)
            .foregroundStyle(ground).background(ink.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 19))
            .contentShape(RoundedRectangle(cornerRadius: 19))
    }
}

/// Same points, micro-jitter and 260 ms three-frame boil as Home's update_card.rs.
private struct WhatsNewSquiggle: View {
    let ink: Color
    let reduceMotion: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.26, paused: reduceMotion)) { context in
            let frame = reduceMotion ? 0 : Int(context.date.timeIntervalSinceReferenceDate / 0.26) % 3
            Canvas { graphics, _ in
                func line(_ points: [(Double, Double)], start: Int) {
                    var path = Path()
                    for (i, p) in points.enumerated() {
                        let h = ((i + start) * 37 ^ frame * 101) % 9
                        let point = CGPoint(x: p.0 + Double(h % 3 - 1) * 0.42, y: p.1 + Double(h / 3 - 1) * 0.42)
                        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    graphics.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
                }
                line([(7.8,16.8),(8.6,11.4),(13,7.6),(18.6,6.8),(24.4,8.2),(28.2,12.6),(29,18.2),(27.6,23.8),(23.4,27.8),(17.8,29),(12.4,27.6),(8.8,24.4),(7.8,21.4)], start: 0)
                line([(18.2,11.4),(17.9,15.2),(18.3,19),(18,22.6)], start: 20)
                line([(13.5,18.6),(15.8,20.8),(18.1,23),(20.5,20.7),(22.8,18.3)], start: 30)
            }
        }
    }
}
