import AppKit
import Combine
import Foundation

final class WhatsNewController: ObservableObject {
    @Published private(set) var presented = false
    let notes: MacReleaseNotes?
    let version: String
    private var history: WhatsNewHistory
    private var offered = false

    convenience init(support: URL, bundle: Bundle = .main) {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        self.init(support: support, version: version, build: build,
            data: bundle.url(forResource: "whats-new", withExtension: "json").flatMap { try? Data(contentsOf: $0) },
            hasImage: { bundle.url(forResource: "whats-new-\($0)", withExtension: "png").flatMap { NSImage(contentsOf: $0) } != nil })
    }

    init(support: URL, version: String, build: String, data: Data?, hasImage: (String) -> Bool) {
        self.version = version
        history = WhatsNewHistory(support: support, current: version,
                                  established: WhatsNewHistory.establishedProfile(at: support))
        notes = MacReleaseNotes.load(data: data, version: version, build: build, hasImage: hasImage)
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

