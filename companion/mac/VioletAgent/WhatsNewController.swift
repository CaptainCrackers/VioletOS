import AppKit
import Combine
import Foundation

final class WhatsNewController: ObservableObject {
    @Published private(set) var presented = false
    let notes: MacReleaseNotes?
    let version: String
    private(set) var images: [String: NSImage] = [:]
    private var history: WhatsNewHistory
    private var offered = false

    convenience init(support: URL, bundle: Bundle = .main) {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        var loaded: [String: NSImage] = [:]
        self.init(support: support, version: version, build: build,
            data: bundle.url(forResource: "whats-new", withExtension: "json").flatMap { try? Data(contentsOf: $0) },
            hasImage: { mark in
                guard let url = bundle.url(forResource: "whats-new-\(mark)", withExtension: "png"),
                      let image = NSImage(contentsOf: url), image.isValid else { return false }
                image.isTemplate = true
                loaded[mark] = image
                return true
            })
        images = loaded
    }

    init(support: URL, version: String, build: String, data: Data?, hasImage: (String) -> Bool) {
        self.version = version
        history = WhatsNewHistory(support: support, current: version,
                                  established: WhatsNewHistory.establishedProfile(at: support))
        notes = MacReleaseNotes.load(data: data, version: version, build: build, hasImage: hasImage)
    }

    func foreground(eligible: Bool) {
        guard eligible, !offered, !presented, history.owesPresentation else { return }
        history.synchronize()
        guard history.owesPresentation else { return }
        offered = true
        guard let notes, !notes.features.isEmpty else { history.dismiss(); return }
        presented = true
    }

    func reopen() { offered = true; presented = true }
    func dismiss() { history.dismiss(); presented = false }
}
