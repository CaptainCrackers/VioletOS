import Foundation

extension HostModel {
    @MainActor func installDirectoryApp(_ app: DirectoryApp, onInstalling: @escaping () -> Void,
                                        done: @escaping (Bool, String) -> Void) {
        // Only use the bundled copy for an exact match, or where no release exists.
        let bundledWest = app.package == "dead-west" && app.release?.assetID == 913755121 && app.release?.size == 11955206
            && app.release?.modified == "2026-12-21T03:14:57Z"
        let local = (app.release == nil || bundledWest) ? app.bundledGame : nil
        guard local != nil || app.release.map({ AppDirectory.isCompatibleRelease($0, repo: app.repo, package: app.package) }) == true else {
            done(false, "No compatible published release is available. Refresh Apps and try again.")
            return
        }
        guard let preview = emulatorTenant else {
            done(false, "Preview is starting. Try Get again when it’s ready.")
            return
        }
        let requestedPhone = alsoHandset ? physicalPhone?.key : nil
        Task { @MainActor in
            var downloaded: URL?
            do {
                let file: URL
                if let local {
                    file = local
                } else if let release = app.release {
                    file = try await ReleasedAppDownload.download(url: release.url, expectedSize: release.size,
                        into: preview.workspace.appendingPathComponent(".release-downloads", isDirectory: true), python: release.architecture == "python")
                    downloaded = file
                } else { throw ReleasedAppDownload.Failure("Missing release.") }
                let bytes = try Data(contentsOf: file)
                if local != nil { try ReleasedAppDownload.validate(bytes, expectedSize: bytes.count) }
                _ = try AppBuildDeployPipeline.validateProgram(bytes, name: app.package, sourceDir: nil,
                                                               expectedArch: "aarch64", isEmulator: false)
                onInstalling()
                preview.installBuiltFile(name: app.package, title: app.title, fileURL: file) { [weak self] ok, message in
                    // installBuiltFile copies the program into the workspace and stages it normally.
                    if local == nil { try? FileManager.default.removeItem(at: file) }
                    guard ok, let self else { done(ok, message); return }
                    guard let requestedPhone, self.alsoHandset, self.physicalPhone?.key == requestedPhone else {
                        done(true, "Installed \(app.title) in Preview."); return
                    }
                    guard let staged = self.promotionService.latestPromotion(kind: .app, targetName: app.package),
                          staged.state == .staged, let path = staged.artifactPath,
                          (try? Data(contentsOf: URL(fileURLWithPath: path))) == bytes else {
                        done(true, "Installed in Preview. Review the current build before sending it to your phone.")
                        return
                    }
                    self.promoteDraftToPhysicalPhone(id: staged.id) { offered, detail in
                        done(true, "Installed in Preview. " + detail)
                    }
                }
            } catch {
                if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
                done(false, error.localizedDescription)
            }
        }
    }
}
