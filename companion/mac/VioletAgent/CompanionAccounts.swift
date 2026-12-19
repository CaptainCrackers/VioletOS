// The Mac's own settings window. Accounts are on Settings > Models (LocalModelsView.swift, GitHubConnectView.swift).
import Foundation
import SwiftUI
import LocalAuthentication

/// macOS Settings contains the shared inspection policy. Publishing and the
/// voice profile live in the selected phone's Settings tab.
struct HostPrivacySettings: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var onboarding = AppDelegate.shared.onboarding
    @AppStorage("authenticatePhoneInspection") private var authenticate = false
    @ObservedObject private var updater = AppUpdater.shared
    @State private var error: String?
    @State private var checking = false

    var body: some View {
        Form {
            Section("Updates") {
                Button("What’s new") {
                    AppDelegate.shared.whatsNew.reopen()
                    openWindow(id: "host")
                }
                .disabled(onboarding.needed)
                .accessibilityIdentifier("settings.updates.whatsnew")
                UpdateChannelPicker(updater: updater)
                Toggle("Check for updates automatically", isOn: updater.isConfigured ? $updater.automaticChecksEnabled : .constant(false))
                    .disabled(!updater.isConfigured)
                Text("Checks for signed Violet Agent updates at launch and periodically while open. You choose when to install.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Phone privacy") {
                Toggle("Require Touch ID or the Mac password to inspect discreet phones",
                       isOn: Binding(get: { authenticate }, set: update))
                    .disabled(checking)
                Text("Discreet phones lock when you switch profiles, leave Violet Agent or stop interacting for five minutes.")
                    .font(.callout).foregroundStyle(.secondary)
                if let error { Text(error).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }

    private func update(_ enabled: Bool) {
        checking = true
        error = nil
        Task { @MainActor in
            defer { checking = false }
            do {
                if try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                    localizedReason: "Change phone inspection settings in Violet Agent.") {
                    authenticate = enabled
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
