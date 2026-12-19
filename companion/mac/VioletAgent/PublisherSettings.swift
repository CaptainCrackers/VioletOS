import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChariotStatusRow: View {
    @ObservedObject var model: AgentModel
    var title = "Chariot"
    @State private var result: (connection: UUID, status: String)?

    private func status(for connection: UUID?) -> String {
        guard model.online else { return "Phone offline" }
        guard let connection else { return "No Chariot key reported" }
        return result?.connection == connection ? result?.status ?? "Checking…" : "Checking…"
    }

    var body: some View {
        let connection = model.publisherConnectionID
        LabeledContent(title, value: status(for: connection))
            .task(id: connection) {
                result = nil
                guard let connection, !Task.isCancelled else { return }
                let status: String
                do {
                    _ = try await model.publisher.usage()
                    status = "Authenticated"
                } catch let error as PublisherFailure where error.authorizationDenied {
                    status = "Authorization denied"
                } catch {
                    status = "Couldn’t verify"
                }
                guard !Task.isCancelled else { return }
                result = (connection, status)
            }
    }
}

struct PublisherSettings: View {
    @EnvironmentObject var model: AgentModel
    @State private var retire = false
    @State private var key = ""
    @State private var revision = ""
    @State private var message = ""
    @State private var busy = false
    @State private var pick = false

    private var sortedBackends: [BackendDeployment] {
        model.appBackends.values.sorted { $0.name < $1.name }
    }

    var body: some View {
        Group {
            Section("App publishing") {
                Text(model.publisherAvailable ? "Publishing with the connected phone." : "Connect a phone provisioned for Chariot publishing.")
                Button("Show workspace usage") { run { try await model.publisher.usage() } }
                TextField("Backend app key", text: $key)
                TextField("Expected revision (optional)", text: $revision)
                Button("Publish JavaScript module") { pick = true }
                    .disabled(!validKey || !validRevision)
                Button("Retire backend", role: .destructive) { retire = true }.disabled(!validKey || !validRevision)
                if !message.isEmpty { Text(message).textSelection(.enabled) }
            }
            .disabled(busy || !model.publisherAvailable)
            if !sortedBackends.isEmpty {
                Section("App backend URLs") {
                    ForEach(sortedBackends) { backend in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(backend.name).font(.callout.weight(.semibold))
                                    if let rev = backend.revision {
                                        Text("rev \(rev)").font(.caption2).foregroundStyle(.secondary)
                                    } else {
                                        Text("shared").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                Text(backend.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(backend.url, forType: .string)
                            }
                            if let url = URL(string: backend.url) {
                                Button("Open") { NSWorkspace.shared.open(url) }
                            }
                        }
                    }
                }
            }
        }
        .onAppear { model.refreshAppBackends() }
        .confirmationDialog("Retire the published backend for " + key + "?", isPresented: $retire) {
            Button("Retire backend", role: .destructive) {
                run {
                    let release = try await model.publisher.publish(key: key, source: nil, revision: Int(revision))
                    return "Retired at revision " + String(release.revision)
                }
            }
        }
        .fileImporter(isPresented: $pick, allowedContentTypes: [.javaScript, .plainText]) { result in
            guard case .success(let url) = result else { return }
            run {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let source = try String(contentsOf: url, encoding: .utf8)
                let release = try await model.publisher.publish(key: key, source: source, revision: Int(revision))
                ChariotApps.saveDeployment(name: key, url: release.url, revision: release.revision, workspace: model.workspace)
                model.refreshAppBackends()
                return "Revision \(release.revision) · \(release.url)"
            }
        }
    }

    private var validRevision: Bool { revision.isEmpty || (Int(revision) ?? -1) >= 0 }

    private var validKey: Bool {
        key.range(of: #"^[a-zA-Z0-9_-]{1,80}$"#, options: .regularExpression) != nil
    }

    private func run(_ operation: @escaping @MainActor () async throws -> String) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { message = try await operation() }
            catch { message = error.localizedDescription }
        }
    }
}
