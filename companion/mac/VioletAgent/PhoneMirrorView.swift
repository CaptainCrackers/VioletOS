import AppKit
import SwiftUI

/// Live interactive phone screen mirror & touch/swipe controller over the encrypted phone link.
struct PhoneMirrorView: View {
    @EnvironmentObject var model: AgentModel
    let targetApp: PhoneApp?

    @State private var autoStream = true
    @State private var busyAction = false
    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var tapPulse: (point: CGPoint, id: UUID)?
    @State private var streamLoopID = UUID()
    /// the phone's screen as last read: taken from the model's mirror, which only this view watches
    @State private var frame: NSImage?

    var body: some View {
        VStack(spacing: 10) {
            // Mirror Viewport (720x1600 aspect ratio = 9:20)
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color(red: 0.08, green: 0.08, blue: 0.09))

                    if let frame {
                        Image(nsImage: frame)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(9.0 / 20.0, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(gestureOverlay(in: geo.size))
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        if dragStart == nil { dragStart = value.startLocation }
                                        dragCurrent = value.location
                                    }
                                    .onEnded { value in
                                        let start = value.startLocation
                                        let end = value.location
                                        dragStart = nil
                                        dragCurrent = nil
                                        handleGesture(start: start, end: end, in: geo.size)
                                    }
                            )
                    } else {
                        VStack(spacing: 12) {
                            if !model.online {
                                Image(systemName: "iphone.slash")
                                    .font(.system(size: 32, weight: .light))
                                    .foregroundStyle(.white.opacity(0.65))
                                Text("Phone Offline")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                Text("Waiting for \(model.phone?.displayName ?? "your Violet phone") to connect…")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.7))
                                    .multilineTextAlignment(.center)
                            } else if let err = model.activeMirrorError {
                                Image(systemName: "lock.iphone")
                                    .font(.system(size: 32, weight: .light))
                                    .foregroundStyle(VioletPalette.amber)
                                Text(err.contains("not on screen") ? "Phone Screen Asleep or Locked" : "Screen Unavailable")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                Text(err.contains("not on screen")
                                     ? "Wake & unlock your Violet screen to mirror and tap live."
                                     : err)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.72))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 20)
                                Button("Try Again") {
                                    Task { await openOrRefresh() }
                                }
                                .buttonStyle(VioletEditorialButtonStyle(variant: .primary))
                            } else {
                                ProgressView()
                                    .tint(.white)
                                Text(model.activeMirrorStatus.isEmpty ? "Connecting to phone screen…" : model.activeMirrorStatus)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                        }
                        .padding(20)
                    }

                    if busyAction {
                        VStack {
                            HStack {
                                Spacer()
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(8)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                            Spacer()
                        }
                        .padding(10)
                    }
                }
            }
            .aspectRatio(9.0 / 20.0, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("phone_mirror.canvas")
            .shadow(color: VioletPalette.ink.opacity(0.14), radius: 14, x: 0, y: 6)

            // Live Mirror Controls
            HStack(spacing: 8) {
                Button {
                    sendHome()
                } label: {
                    Label("Phone Home", systemImage: "house")
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                .disabled(!model.online || busyAction)
                .accessibilityIdentifier("phone_mirror.home")

                Button {
                    Task { await refreshOnce() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                .disabled(!model.online || busyAction)
                .accessibilityIdentifier("phone_mirror.refresh")

                Spacer()

                Button {
                    autoStream.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(autoStream ? VioletPalette.emeraldDot : VioletPalette.dim)
                            .frame(width: 7, height: 7)
                        Text(autoStream ? "Live" : "Paused")
                    }
                }
                .buttonStyle(VioletEditorialButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("phone_mirror.live_toggle")
            }

            if let err = model.activeMirrorError, frame != nil {
                Text(err.contains("not on screen") ? "Phone screen asleep/locked — unlock phone to resume live control." : err)
                    .font(.caption)
                    .foregroundStyle(VioletPalette.vermilion)
                    .lineLimit(2)
            } else if let pkg = model.activeMirrorPackage, !pkg.isEmpty {
                Text("Live on \(model.phone?.displayName ?? "Violet phone") · \(pkg) · \(model.directPath != nil ? "Direct UDP" : "Relay")")
                    .font(.caption)
                    .foregroundStyle(VioletPalette.muted)
            }
        }
        .environment(\.colorScheme, .light)
        .onReceive(model.mirror.$frame) { frame = $0 }
        .task(id: "\(targetApp?.name ?? "_screen_")-\(model.online)") {
            await runLoop()
        }
    }

    @ViewBuilder
    private func gestureOverlay(in size: CGSize) -> some View {
        ZStack {
            if let pulse = tapPulse {
                Circle()
                    .stroke(VioletPalette.voiceBlue, lineWidth: 2.5)
                    .fill(VioletPalette.voiceBlue.opacity(0.22))
                    .frame(width: 30, height: 30)
                    .position(pulse.point)
            }
            if let a = dragStart, let b = dragCurrent, hypot(b.x - a.x, b.y - a.y) > 8 {
                Path { p in
                    p.move(to: a)
                    p.addLine(to: b)
                }
                .stroke(VioletPalette.voiceBlue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
    }

    private func toPhoneCoords(_ p: CGPoint, in size: CGSize) -> (Int, Int) {
        let nx = min(max(p.x / max(size.width, 1), 0), 1)
        let ny = min(max(p.y / max(size.height, 1), 0), 1)
        return (Int((nx * 719.0).rounded()), Int((ny * 1599.0).rounded()))
    }

    private func handleGesture(start: CGPoint, end: CGPoint, in size: CGSize) {
        guard model.online, !busyAction else { return }
        let (x1, y1) = toPhoneCoords(start, in: size)
        let (x2, y2) = toPhoneCoords(end, in: size)
        let dist = hypot(Double(x2 - x1), Double(y2 - y1))
        let points = dist < 16 ? [x1, y1] : [x1, y1, x2, y2]

        let pid = UUID()
        tapPulse = (end, pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if tapPulse?.id == pid { tapPulse = nil }
        }

        busyAction = true
        model.sendPhoneGesture(points: points) { _, err in
            busyAction = false
            if let err { model.activeMirrorError = err }
            Task { await refreshOnce() }
        }
    }

    private func sendHome() {
        guard model.online, !busyAction else { return }
        busyAction = true
        model.sendPhoneHome { _ in
            busyAction = false
            Task { await refreshOnce() }
        }
    }

    @MainActor
    private func openOrRefresh() async {
        guard model.online else { return }
        if let app = targetApp {
            model.activeMirrorError = nil
            model.activeMirrorFrame = nil
            busyAction = true
            await withCheckedContinuation { cont in
                model.openAppOnPhone(app.name) { _, _, _, _ in
                    busyAction = false
                    cont.resume()
                }
            }
        } else {
            await refreshOnce()
        }
    }

    @MainActor
    private func refreshOnce() async {
        guard model.online else { return }
        await withCheckedContinuation { cont in
            model.capturePhoneScreen { _, _ in
                cont.resume()
            }
        }
    }

    @MainActor
    private func runLoop() async {
        guard model.online else { return }
        await openOrRefresh()
        while !Task.isCancelled && model.online {
            try? await Task.sleep(for: .milliseconds(450))
            if Task.isCancelled || !model.online { break }
            if autoStream && !busyAction {
                await refreshOnce()
            }
        }
    }
}
