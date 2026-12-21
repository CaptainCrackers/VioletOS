import SwiftUI

/// The two store actions reserve their space across download, installation and launch.
/// Posters use the same small primary slot even when its busy label becomes a spinner.
struct CatalogActions: View {
    let action: String
    var busy = false
    var request: ModRequest? = nil
    var height: CGFloat = 30
    var compact = false
    var beforeMod: () -> Void = {}
    var actionIdentifier = "catalog.action"
    let act: () -> Void

    private var primaryWidth: CGFloat { action == "Play on Mac" ? 111 : (compact ? (action == "Update" ? 80 : 64) : 104) }
    private var inset: CGFloat { Look.current == .studio ? 32 : 26 }

    var body: some View {
        HStack(spacing: compact ? 4 : 8) {
            Button(action: act) {
                Group {
                    if compact && busy {
                        CatalogActivityIndicator()
                            .accessibilityHidden(true)
                    } else {
                        Text(action).lineLimit(1).fixedSize()
                    }
                }
                .frame(width: primaryWidth - inset, height: height)
            }
            .buttonStyle(Pill(height: height))
            .disabled(busy)
            .accessibilityIdentifier(actionIdentifier)
            .help(action)
            .accessibilityLabel(action + (request.map { " " + $0.title } ?? ""))
            if let request { ModButton(request: request, before: beforeMod, height: height) }
        }
        .fixedSize()
    }
}

/// A quiet, named secondary action; availability never removes its reserved position.
struct ModButton: View {
    let request: ModRequest
    var before: () -> Void = {}
    var height: CGFloat = 30
    @Environment(\.modApp) private var mod

    var body: some View {
        Button {
            before()
            mod.run(request)
        } label: {
            Text("Mod").fixedSize()
                .foregroundStyle(Violet.inkSoft)
                .frame(width: 58 - (Look.current == .studio ? 32 : 26))
        }
        .buttonStyle(Pill(height: height))
        .disabled(!mod.enabled)
        .help(mod.enabled ? "Ask your agent to modify " + request.title : "Wait for the current reply or pending first message to finish.")
        .accessibilityLabel("Mod " + request.title)
    }
}

private struct CatalogActivityIndicator: View {
    @State private var rotating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Circle().trim(from: 0.08, to: 0.8)
            .stroke(Violet.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .frame(width: 12, height: 12)
            .rotationEffect(.degrees(rotating ? 360 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { rotating = true }
            }
    }
}
