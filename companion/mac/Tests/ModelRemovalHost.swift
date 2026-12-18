import Foundation
import Darwin

// Remove Inkling and Remove Speech, on a Mac made of temp folders: the order of a removal, what is
// deleted and what is never touched, the sizes said, and the state afterwards.

private var failures = 0

private func check(_ ok: @autoclosure () -> Bool, _ what: String, line: UInt = #line) {
    if !ok() {
        failures += 1
        print("FAIL (line \(line)): \(what)")
    }
}

private func same<T: Equatable>(_ got: T, _ want: T, _ what: String, line: UInt = #line) {
    if got != want {
        failures += 1
        print("FAIL (line \(line)): \(what): got \(got), want \(want)")
    }
}

private let fm = FileManager.default

private func exists(_ url: URL) -> Bool {
    var st = stat()
    return lstat(url.path, &st) == 0
}

private func folder(_ url: URL) throws {
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
}

private func file(_ url: URL, bytes: Int = 4) throws {
    try folder(url.deletingLastPathComponent())
    try Data(repeating: 7, count: bytes).write(to: url)
}

private final class RemovalTestExecutor: ModelInstallExecutor, @unchecked Sendable {
    final class Token: ModelInstallCancelToken { func cancel() {} }
    var started: [ModelInstallUnit] = []
    var installed: Set<ModelInstallUnit> = []
    var resumable: Set<ModelInstallUnit> = []
    func start(unit: ModelInstallUnit, onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
               onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void) -> any ModelInstallCancelToken {
        started.append(unit)
        return Token()
    }
    func verifyInstalled(unit: ModelInstallUnit) -> Bool { installed.contains(unit) }
    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool { resumable.contains(unit) }
}

/// The steps HostModel takes, recorded: which ran, and in what order.
private final class RecordedSteps: ModelRemovalSteps {
    var calls: [String] = []
    let remover: ModelAssetRemover?
    var refuse: ModelRemovalError?
    var result = ModelRemovalResult()
    /// one part of Speech only
    var part: String?

    init(_ remover: ModelAssetRemover? = nil) { self.remover = remover }

    func plan(_ unit: ModelInstallUnit) throws -> ModelRemovalPlan {
        calls.append("plan")
        if let refuse { throw refuse }
        guard let remover else { throw ModelRemovalError.unsafePath("no Mac in this test") }
        return try remover.plan(unit, part: part)
    }
    func stopUsers(of unit: ModelInstallUnit) { calls.append("stop") }
    func delete(_ plan: ModelRemovalPlan) -> ModelRemovalResult {
        calls.append("delete")
        result = remover!.delete(plan)
        return result
    }
    func settle(_ unit: ModelInstallUnit, result: ModelRemovalResult) { calls.append("settle") }
}

/// One Mac: the app's support folder, a Hugging Face cache other apps share, and the bundled model list.
private struct Mac {
    let root: URL
    var support: URL { root.appendingPathComponent("Application Support/Violet Agent") }
    var inkling: URL { support.appendingPathComponent("Inkling") }
    var env: URL { support.appendingPathComponent("voice-env") }
    var hub: URL { root.appendingPathComponent("cache/huggingface/hub") }
    var list: URL { root.appendingPathComponent("speech_models.json") }
    var marker: URL { env.appendingPathComponent(ModelAssetRemover.speechMarker) }
    /// the app's note that it started a speech download, or a removal of one, here
    var record: URL { support.appendingPathComponent(ModelAssetRemover.speechRecord) }
    var keptForInkling: URL { env.appendingPathComponent(ModelAssetRemover.keptForInklingRecord) }

    static let repos = ["mlx-community/silero-vad", "mlx-community/smart-turn-v3", "mlx-community/nemotron-3.5-asr-streaming-0.6b",
                        "mlx-community/parakeet-tdt-0.6b-v3", "gradium/phonon-31m-en", "gradium/phonon-voices"]

    init(_ name: String, in parent: URL) throws {
        root = parent.appendingPathComponent(name)
        try folder(support)
        try fm.copyItem(at: ModelRemovalHost.shippedList, to: list)
    }

    func repo(_ id: String, in hub: URL? = nil) -> URL {
        (hub ?? self.hub).appendingPathComponent("models--" + id.replacingOccurrences(of: "/", with: "--"))
    }

    func lock(_ id: String) -> URL {
        hub.appendingPathComponent(".locks").appendingPathComponent(repo(id).lastPathComponent)
    }

    /// A repository as huggingface_hub lays it out: a blob, a snapshot that links to it, and a lock folder.
    func download(_ id: String, bytes: Int, in hub: URL? = nil) throws {
        let dir = repo(id, in: hub)
        try file(dir.appendingPathComponent("blobs/abc"), bytes: bytes)
        try folder(dir.appendingPathComponent("snapshots/main"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("snapshots/main/model.safetensors").path,
                                  withDestinationPath: "../../blobs/abc")
        if hub == nil { try file(lock(id).appendingPathComponent("abc.lock"), bytes: 0) }
    }

    /// the folder a newer huggingface_hub keeps every repository's large files in
    var store: URL { hub.appendingPathComponent("blobs") }

    /// the name the store files `name` under: 64 hex digits that begin with its first two letters
    static func hash(_ name: String) -> String {
        let hex = name.prefix(2) + name.dropFirst(2).utf8.map { String(format: "%02x", $0) }.joined()
        return hex + String(repeating: "0", count: 64 - hex.count)
    }

    /// a large file in the store, filed under its first two letters
    func stored(_ name: String) -> URL {
        store.appendingPathComponent(String(name.prefix(2))).appendingPathComponent(Mac.hash(name))
    }

    /// what the store keeps beside a large file: its lock, and the list of the repository files that link to it
    func sidecar(_ name: String, _ suffix: String) -> URL { URL(fileURLWithPath: stored(name).path + suffix) }

    /// A repository as a newer huggingface_hub lays it out: the large file is in the cache's own blobs folder,
    /// the repository's blob is a link to it, and the snapshot links to that. A small file stays in the repository.
    func downloadShared(_ id: String, large: [(name: String, bytes: Int)], small: Int = 10) throws {
        let dir = repo(id)
        try folder(store)
        try Data("1\n".utf8).write(to: store.appendingPathComponent(".huggingface-shared-blobs"))
        try folder(dir.appendingPathComponent("snapshots/main"))
        for (index, blob) in large.enumerated() {
            if !exists(stored(blob.name)) {
                try file(stored(blob.name), bytes: blob.bytes)
                try file(sidecar(blob.name, ".lock"), bytes: 0)
            }
            let refs = (try? String(contentsOf: sidecar(blob.name, ".refs"), encoding: .utf8)) ?? ""
            try Data((refs + "\(dir.lastPathComponent)/blobs/x\(index)\n").utf8).write(to: sidecar(blob.name, ".refs"))
            try folder(dir.appendingPathComponent("blobs"))
            try fm.createSymbolicLink(atPath: dir.appendingPathComponent("blobs/x\(index)").path,
                                      withDestinationPath: "../../blobs/\(blob.name.prefix(2))/\(Mac.hash(blob.name))")
            try fm.createSymbolicLink(atPath: dir.appendingPathComponent("snapshots/main/model\(index).safetensors").path,
                                      withDestinationPath: "../../blobs/x\(index)")
        }
        try file(dir.appendingPathComponent("blobs/small"), bytes: small)
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("snapshots/main/config.json").path,
                                  withDestinationPath: "../../blobs/small")
        try file(lock(id).appendingPathComponent("abc.lock"), bytes: 0)
    }

    /// Speech as 1.3.9 and this build install it: the environment, its marker, and six repositories in the shared cache.
    func installSpeech(bytesEach: Int = 1000) throws {
        try file(env.appendingPathComponent("bin/python"), bytes: 300)
        try file(marker, bytes: 0)
        for id in Mac.repos { try download(id, bytes: bytesEach) }
    }

    func installInkling() throws {
        try file(inkling.appendingPathComponent("checkpoint/config.json"), bytes: 5000)
        try file(inkling.appendingPathComponent(InklingAssetProbe.runtimeDirectoryName).appendingPathComponent("nano"), bytes: 700)
    }

    var remover: ModelAssetRemover {
        ModelAssetRemover(support: support, inklingAssets: inkling, voiceEnvironment: env, hubCache: hub, speechModelList: list)
    }

    func remove(_ unit: ModelInstallUnit, part: String? = nil) -> (ModelRemoval.Outcome, RecordedSteps) {
        let steps = RecordedSteps(remover)
        steps.part = part
        return (ModelRemoval.run(unit, installBusy: false, steps: steps), steps)
    }
}

@main enum ModelRemovalHost {
    static let shippedList = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("voice/violet_voice/speech_models.json")

    static func main() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("violet-removal-\(UUID().uuidString)")
        try folder(root)
        defer { try? fm.removeItem(at: root) }

        try order(root)
        try speechFreesItsSpace(root)
        try sharedBlobs(root)
        try sharedBlobsNobodyCanVouchFor(root)
        try sharedBlobLinkedSinceThePlan(root)
        try onlyStoreEntries(root)
        try sharedBlobThatWillNotGo(root)
        try onePartOfSpeech(root)
        try speechKeepsInklingWorking(root)
        try neverInstalledHere(root)
        try inkling(root)
        try inklingAndTheEnvironment(root)
        try outsideTheAppsFolders(root)
        gate()
        stops()
        try theBuildBeforeThisOne(root)
        try symlinks(root)
        try theModelList(root)
        try partial(root)
        reinstall()
        copy()

        if failures > 0 {
            print("\(failures) model removal checks failed")
            exit(1)
        }
        print("Model removal order, ownership, freed space, symlink and reinstall checks passed")
    }

    // MARK: the order

    /// Check, then stop, then delete, then settle. A removal that is refused stops nothing.
    private static func order(_ root: URL) throws {
        let mac = try Mac("order", in: root)
        try mac.installSpeech()
        try mac.installInkling()

        // An install is running: nothing is looked at, stopped or deleted.
        var steps = RecordedSteps(mac.remover)
        same(ModelRemoval.run(.inkling, installBusy: true, steps: steps), .refused(.busy), "busy")
        same(steps.calls, [], "a busy removal takes no step")

        // The check fails: what uses the model keeps running.
        steps = RecordedSteps(mac.remover)
        steps.refuse = .unsafePath("/somewhere/else")
        same(ModelRemoval.run(.speechStack, installBusy: false, steps: steps), .refused(.unsafePath("/somewhere/else")), "refused")
        same(steps.calls, ["plan"], "a refused removal stops nothing")
        check(exists(mac.marker) && exists(mac.repo(Mac.repos[0])), "and deletes nothing")

        // The installer holds its lock (an import, or an install this app did not start): refused the same way.
        let lock = open(mac.inkling.appendingPathComponent(".install-lock").path, O_CREAT | O_RDWR, mode_t(0o600))
        check(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "the test holds the installer's lock")
        var (outcome, taken) = mac.remove(.inkling)
        same(outcome, .refused(.busy), "the installer's lock is held")
        same(taken.calls, ["plan"], "so nothing was stopped")
        check(exists(mac.inkling.appendingPathComponent("checkpoint")), "and Inkling is still there")
        flock(lock, LOCK_UN)
        close(lock)

        (outcome, taken) = mac.remove(.inkling)
        same(taken.calls, ["plan", "stop", "delete", "settle"], "the order of a removal")
        same(outcome, .removed(freedBytes: 5700), "Inkling removed")
    }

    // MARK: Speech

    /// 1.3.9's layout, with nothing else installed: the six repositories, their locks and the environment go.
    private static func speechFreesItsSpace(_ root: URL) throws {
        let mac = try Mac("speech", in: root)
        try mac.installSpeech(bytesEach: 1000)
        // Another app's model in the same cache, a look-alike name, and loose files of the cache's own.
        try mac.download("someone/other-model", bytes: 9000)
        try mac.download("mlx-community/silero-vad-v2", bytes: 9000)
        try file(mac.hub.appendingPathComponent("version.txt"))
        try file(mac.hub.deletingLastPathComponent().appendingPathComponent("token"))
        check(mac.remover.hasAnything(of: .speechStack), "Remove is offered")
        check(!mac.remover.hasAnything(of: .inkling), "nothing of Inkling: its Remove is not offered")

        let plan = try mac.remover.plan(.speechStack, holdingLock: false)
        check(plan.removesEnvironment, "with no Inkling, the environment goes too")
        same(plan.sharedBytes, 6000, "what is in the shared cache")
        same(plan.bytes, 6300, "what the confirmation says: six blobs and the environment, links counted for nothing")
        check(!exists(mac.inkling), "asking the size creates nothing")

        let (outcome, steps) = mac.remove(.speechStack)
        same(outcome, .removed(freedBytes: 6300), "the size freed is the size said")
        same(steps.calls, ["plan", "stop", "delete", "settle"], "the order")
        for id in Mac.repos {
            check(!exists(mac.repo(id)), "\(id) is deleted")
            check(!exists(mac.lock(id)), "and its lock folder")
        }
        check(!exists(mac.env), "the environment is deleted")
        check(exists(mac.hub) && exists(mac.hub.appendingPathComponent(".locks")), "the cache itself stays")
        check(exists(mac.repo("someone/other-model").appendingPathComponent("blobs/abc")), "another app's model stays")
        check(exists(mac.lock("someone/other-model")), "with its lock folder")
        check(exists(mac.repo("mlx-community/silero-vad-v2")), "a model whose name only starts the same stays")
        check(exists(mac.hub.appendingPathComponent("version.txt")) && exists(mac.hub.deletingLastPathComponent().appendingPathComponent("token")),
              "the cache's own files stay")
        check(!mac.remover.hasAnything(of: .speechStack), "nothing is left to remove")

        // A Mac with no cache at all, and no environment: nothing to do, and no error.
        let empty = try Mac("empty", in: root)
        same(try empty.remover.plan(.speechStack, holdingLock: false).targets.count, 0, "nothing installed")
        check(!empty.remover.hasAnything(of: .speechStack), "Remove is not offered")
        // A developer checkout's environment is not Settings' to delete.
        let developer = ModelAssetRemover(support: mac.support, inklingAssets: mac.inkling, voiceEnvironment: nil,
                                          hubCache: mac.hub, speechModelList: mac.list)
        try file(mac.env.appendingPathComponent("bin/python"))
        let leftAlone = try developer.plan(.inkling, holdingLock: false)
        check(!leftAlone.removesEnvironment && leftAlone.targets.isEmpty, "an environment that is not Settings' is left alone")
    }

    /// A newer huggingface_hub keeps the large files in the cache's own blobs folder and each repository links
    /// to them. Removing the repositories alone would free almost nothing: the files they link to go too,
    /// unless another repository in the cache links to the same one.
    private static func sharedBlobs(_ root: URL) throws {
        let mac = try Mac("shared-blobs", in: root)
        try file(mac.env.appendingPathComponent("bin/python"), bytes: 300)
        try file(mac.marker, bytes: 0)
        // one file two listed repositories share, and one a listed repository shares with another app's model
        for (index, id) in Mac.repos.enumerated() {
            let more = [[("bbtwice", 700), ("cccommon", 500)], [("bbtwice", 700)]]
            try mac.downloadShared(id, large: [("a\(index)own", 1000)] + (index < more.count ? more[index] : []))
        }
        try mac.downloadShared("someone/other-model", large: [("cccommon", 500), ("eetheirs", 9000)])
        // a file nothing links to, and a listed repository's link that leaves the cache
        try file(mac.stored("fforphan"), bytes: 4000)
        let outside = root.appendingPathComponent("shared-blobs-outside/big")
        try file(outside, bytes: 8000)
        try fm.createSymbolicLink(atPath: mac.repo(Mac.repos[2]).appendingPathComponent("snapshots/main/extra").path,
                                  withDestinationPath: outside.path)

        let plan = try mac.remover.plan(.speechStack, holdingLock: false)
        same(plan.bytes, 6 * 1000 + 700 + 6 * 10 + 300,
             "the size said: each large file once, the small files and the environment; not the file another model uses")
        same(plan.targets.filter(\.blob).map(\.url.lastPathComponent),
             ["a0own", "a1own", "a2own", "a3own", "a4own", "a5own", "bbtwice"].map(Mac.hash),
             "exactly the files only the listed repositories link to")
        check(plan.targets.allSatisfy { ($0.url.path + "/").hasPrefix(mac.support.path + "/") || $0.url.path.contains("/cache/huggingface/hub/") },
              "nothing outside the cache and the app's own folder")
        // asked only whether anything is there: such a plan is never deleted from
        let glance = try mac.remover.plan(.speechStack, holdingLock: false, measuring: false)
        check(!mac.remover.delete(glance).failed.isEmpty && exists(mac.marker) && exists(mac.repo(Mac.repos[0])), "a glance deletes nothing")

        same(mac.remove(.speechStack).0, .removed(freedBytes: 7060), "the size freed is the size said")
        for (index, id) in Mac.repos.enumerated() {
            check(!exists(mac.repo(id)) && !exists(mac.lock(id)), "\(id) is deleted")
            check(!exists(mac.stored("a\(index)own")), "and the large file it linked to")
            check(!exists(mac.sidecar("a\(index)own", ".refs")), "and its list of references")
            // huggingface_hub's own collector leaves the lock too: unlinked, two tools could each hold "the" lock
            check(exists(mac.sidecar("a\(index)own", ".lock")), "its lock file stays")
        }
        check(!exists(mac.stored("bbtwice")), "a file two listed repositories shared is deleted, once")
        check(exists(mac.stored("cccommon")) && exists(mac.sidecar("cccommon", ".refs")), "a file another model links to stays")
        same(try Data(contentsOf: mac.repo("someone/other-model").appendingPathComponent("snapshots/main/model0.safetensors")).count, 500,
             "and that model still reads it")
        check(exists(mac.stored("eetheirs")) && exists(mac.repo("someone/other-model")), "another app's model stays")
        check(exists(mac.stored("fforphan")), "a file nothing links to is not this app's to delete")
        check(exists(outside), "a file outside the cache stays")
        check(exists(mac.store.appendingPathComponent(".huggingface-shared-blobs")) && exists(mac.hub), "the cache itself stays")
        check(!mac.remover.hasAnything(of: .speechStack), "nothing is left to remove")

        // The cache's blobs folder is a link to somewhere else: what is there is not in the cache, and stays.
        let linked = try Mac("shared-blobs-linked", in: root)
        try file(linked.marker, bytes: 0)
        let elsewhere = root.appendingPathComponent("shared-blobs-elsewhere")
        try file(elsewhere.appendingPathComponent("a0/a0own"), bytes: 1000)
        try folder(linked.hub)
        try fm.createSymbolicLink(atPath: linked.store.path, withDestinationPath: elsewhere.path)
        let dir = linked.repo(Mac.repos[0])
        try folder(dir.appendingPathComponent("snapshots/main"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("snapshots/main/model.safetensors").path,
                                  withDestinationPath: "../../../blobs/a0/a0own")
        same(try linked.remover.plan(.speechStack, holdingLock: false).bytes, 0, "nothing elsewhere is counted")
        same(linked.remove(.speechStack).0, .removed(freedBytes: 0), "the repository goes")
        check(!exists(dir) && exists(elsewhere.appendingPathComponent("a0/a0own")), "and the file elsewhere stays")
    }

    /// One part of Speech (Silero VAD) removed by itself: its repositories and the marker go, under the same
    /// rules as the whole; the environment and the other parts stay for the install that follows.
    private static func onePartOfSpeech(_ root: URL) throws {
        let mac = try Mac("one-part", in: root)
        try file(mac.env.appendingPathComponent("bin/python"), bytes: 300)
        try file(mac.marker, bytes: 0)
        // every repository has a large file of its own; the first two share one, and the first shares one with another app's model
        for (index, id) in Mac.repos.enumerated() {
            let more = [[("bbtwice", 700), ("cccommon", 500)], [("bbtwice", 700)]]
            try mac.downloadShared(id, large: [("a\(index)own", 1000)] + (index < more.count ? more[index] : []))
        }
        try mac.downloadShared("someone/other-model", large: [("cccommon", 500), ("eetheirs", 9000)])
        try mac.installInkling()
        let vad = Mac.repos[0], tts = [Mac.repos[4], Mac.repos[5]]

        check(mac.remover.hasAnything(of: .speechStack, part: "voice-vad"), "Silero VAD is there to remove")
        let plan = try mac.remover.plan(.speechStack, part: "voice-vad", holdingLock: false)
        same(plan.bytes, 1000 + 10, "the size said: its own large file and its small one; not what another repository links to")
        same(plan.targets.filter(\.blob).map(\.url.lastPathComponent), [Mac.hash("a0own")], "exactly the file only it links to")
        same(plan.targets.first?.url, mac.marker, "the marker goes first: Speech says it is not installed")
        check(!plan.removesEnvironment && !plan.targets.contains { $0.url == mac.env }, "the environment is not in the plan")
        check(plan.targets.allSatisfy { $0.url == mac.marker || $0.url.path.contains("silero-vad") || $0.blob }, "nothing of another part")

        let (outcome, steps) = mac.remove(.speechStack, part: "voice-vad")
        same(steps.calls, ["plan", "stop", "delete", "settle"], "the same order: check, stop, delete")
        same(outcome, .removed(freedBytes: 1010), "the size freed is the size said")
        check(!exists(mac.repo(vad)) && !exists(mac.lock(vad)) && !exists(mac.stored("a0own")), "its repository, lock folder and large file are gone")
        check(!exists(mac.marker), "Speech is not installed any more")
        check(exists(mac.record), "and the app still knows the other parts are its own")
        check(exists(mac.stored("bbtwice")), "a file another part of Speech links to stays")
        check(exists(mac.stored("cccommon")) && exists(mac.repo("someone/other-model")), "and one another app's model links to")
        for (index, id) in Mac.repos.enumerated().dropFirst() {
            check(exists(mac.repo(id)) && exists(mac.stored("a\(index)own")), "\(id) is untouched")
        }
        check(exists(mac.env.appendingPathComponent("bin/python")) && !exists(mac.keptForInkling), "the environment stays, as Speech's")
        check(exists(mac.inkling.appendingPathComponent("checkpoint")), "Inkling is not touched")
        check(!mac.remover.hasAnything(of: .speechStack, part: "voice-vad"), "nothing of it is left: no Remove on its row")
        same(try mac.remover.plan(.speechStack, part: "voice-vad", holdingLock: false).targets.count, 0, "and a plan for it is empty")
        check(mac.remover.hasAnything(of: .speechStack, part: "voice-turn") && mac.remover.hasAnything(of: .speechStack),
              "the other parts, and Speech as a whole, can still be removed")

        // A part with two repositories (the voice and its voices): both go, with the marker already gone.
        same(mac.remove(.speechStack, part: "voice-tts").0, .removed(freedBytes: 2 * 1010), "both of its repositories")
        check(tts.allSatisfy { !exists(mac.repo($0)) } && exists(mac.repo(Mac.repos[1])), "and only those")

        // Then the whole of Speech: what is left goes, and so does the record.
        same(mac.remove(.speechStack).0, .removed(freedBytes: 3 * 1010 + 700), "the rest of Speech")
        check(!exists(mac.record) && exists(mac.stored("cccommon")), "the record goes with the last of it; the other app's file stays")

        // Not a part of Speech, or a part asked of Inkling: refused, and nothing is touched.
        let other = try Mac("one-part-refused", in: root)
        try other.installSpeech()
        try other.installInkling()
        for (unit, part) in [(ModelInstallUnit.speechStack, "inkling-llm"), (.speechStack, "../x"), (.inkling, "voice-vad")] {
            check((try? other.remover.plan(unit, part: part, holdingLock: false)) == nil, "\(part) of \(unit) is refused")
            check(!other.remover.hasAnything(of: unit, part: part), "and is never offered")
            let (refused, taken) = other.remove(unit, part: part)
            check({ if case .refused = refused { return true } else { return false } }() && taken.calls == ["plan"], "nothing is stopped for it")
        }
        check(exists(other.marker) && exists(other.repo(vad)) && exists(other.inkling.appendingPathComponent("checkpoint")), "nothing was deleted")

        // On a Mac where this app never installed Speech, another tool's copy of a part is not the app's.
        let stranger = try Mac("one-part-stranger", in: root)
        try stranger.download(vad, bytes: 1000)
        check(!stranger.remover.hasAnything(of: .speechStack, part: "voice-vad"), "no evidence the app installed it: not offered")
        _ = stranger.remove(.speechStack, part: "voice-vad")
        check(exists(stranger.repo(vad)), "and not deleted")
        // The repository is a symlink: someone's arrangement, left in place, and Speech is left installed.
        let linked = try Mac("one-part-linked", in: root)
        try linked.installSpeech()
        try fm.moveItem(at: linked.repo(vad), to: root.appendingPathComponent("one-part-elsewhere"))
        try fm.createSymbolicLink(at: linked.repo(vad), withDestinationURL: root.appendingPathComponent("one-part-elsewhere"))
        try fm.removeItem(at: linked.lock(vad))
        check(!linked.remover.hasAnything(of: .speechStack, part: "voice-vad"), "a linked repository is not offered")
        same(linked.remove(.speechStack, part: "voice-vad").0, .removed(freedBytes: 0), "asked anyway, it removes nothing")
        check(exists(linked.marker) && exists(root.appendingPathComponent("one-part-elsewhere/blobs/abc")), "the marker and the files stay")
    }

    /// Another repository that cannot be read might link to the same file. Nobody can say, so no shared file
    /// goes: one is left behind rather than taken from under a model that could not be asked.
    private static func sharedBlobsNobodyCanVouchFor(_ root: URL) throws {
        guard getuid() != 0 else { return }  // root reads everything
        for (name, closed) in [("whole", [""]), ("inside", ["blobs", "snapshots"])] {
            let mac = try Mac("shared-unreadable-\(name)", in: root)
            try file(mac.marker, bytes: 0)
            for (index, id) in Mac.repos.enumerated() { try mac.downloadShared(id, large: [("a\(index)own", 1000), ("cccommon", 500)]) }
            try mac.downloadShared("someone/other-model", large: [("cccommon", 500)])
            let other = mac.repo("someone/other-model")
            let shut = closed.map { $0.isEmpty ? other.path : other.appendingPathComponent($0).path }
            for path in shut { chmod(path, 0) }
            defer { for path in shut { chmod(path, 0o755) } }

            let plan = try mac.remover.plan(.speechStack, holdingLock: false)
            check(plan.targets.filter(\.blob).isEmpty, "\(name): no shared file is planned while another repository cannot be read")
            same(plan.bytes, 6 * 10, "\(name): and none is counted")
            same(mac.remove(.speechStack).0, .removed(freedBytes: 60), "\(name): the repositories go")
            check(exists(mac.stored("cccommon")) && exists(mac.stored("a0own")), "\(name): every shared file stays")
            check(!exists(mac.repo(Mac.repos[0])) && exists(other), "\(name): the other repository is untouched")
        }
    }

    /// The servers take seconds to stop after the plan is made. A repository another tool links to a shared file
    /// in that time keeps it, and so does a file whose lock that tool holds right now.
    private static func sharedBlobLinkedSinceThePlan(_ root: URL) throws {
        let mac = try Mac("shared-linked-since", in: root)
        try file(mac.marker, bytes: 0)
        for (index, id) in Mac.repos.enumerated() { try mac.downloadShared(id, large: [("a\(index)own", 1000)]) }
        let plan = try mac.remover.plan(.speechStack)
        same(plan.targets.filter(\.blob).count, 6, "all six were the listed repositories' alone")

        try mac.downloadShared("late/arrival", large: [("a1own", 1000)])
        let held = open(mac.sidecar("a3own", ".lock").path, O_WRONLY)
        check(held >= 0 && flock(held, LOCK_EX | LOCK_NB) == 0, "the test holds a file's lock")
        defer { close(held) }

        let result = mac.remover.delete(plan)
        check(result.failed.isEmpty, "a file left to its new user is not a failure: \(result.failed.map(\.lastPathComponent))")
        same(result.freedBytes, 4 * 1000 + 6 * 10, "only what was deleted is called freed")
        same(try Data(contentsOf: mac.repo("late/arrival").appendingPathComponent("snapshots/main/model0.safetensors")).count, 1000,
             "the repository linked since the plan still reads its file")
        check(exists(mac.sidecar("a1own", ".refs")), "with its list of references")
        check(exists(mac.stored("a3own")), "a file someone is linking right now stays")
        for index in [0, 2, 4, 5] { check(!exists(mac.stored("a\(index)own")), "a\(index)own is deleted") }
        check(!exists(mac.repo(Mac.repos[1])) && !exists(mac.repo(Mac.repos[3])), "the listed repositories go all the same")
    }

    /// Only what huggingface_hub calls a store entry is taken: `<two hex>/<64 hex>` in a store it marked. Its
    /// marker, a file's list of references and a stranger's file there are not, whatever links to them.
    private static func onlyStoreEntries(_ root: URL) throws {
        let mac = try Mac("shared-shape", in: root)
        try file(mac.marker, bytes: 0)
        for (index, id) in Mac.repos.enumerated() { try mac.downloadShared(id, large: [("a\(index)own", 1000)]) }
        try mac.downloadShared("someone/other-model", large: [("eetheirs", 9000)])
        let stranger = mac.store.appendingPathComponent("someone-elses/notes.bin")
        try file(stranger, bytes: 3000)
        let short = mac.store.appendingPathComponent("ab/abcdef")
        try file(short, bytes: 3000)
        let misfiled = mac.store.appendingPathComponent("ab").appendingPathComponent(Mac.hash("cdwrong"))
        try file(misfiled, bytes: 3000)
        let marker = mac.store.appendingPathComponent(".huggingface-shared-blobs")
        let odd = [marker, mac.sidecar("eetheirs", ".refs"), mac.sidecar("eetheirs", ".lock"), stranger, short, misfiled]
        for (index, target) in odd.enumerated() {
            try fm.createSymbolicLink(atPath: mac.repo(Mac.repos[0]).appendingPathComponent("snapshots/main/odd\(index)").path,
                                      withDestinationPath: target.path)
        }
        let plan = try mac.remover.plan(.speechStack, holdingLock: false)
        same(plan.targets.filter(\.blob).map(\.url.lastPathComponent), (0..<6).map { Mac.hash("a\($0)own") }, "exactly the store's own files")
        same(mac.remove(.speechStack).0, .removed(freedBytes: 6060), "they go")
        for target in odd { check(exists(target), "\(target.lastPathComponent) stays") }
        check(exists(mac.stored("eetheirs")), "and so does another model's file")

        // A blobs folder nobody marked, or marked for a layout this code does not know, is not the store.
        for (name, mark) in [("unmarked", nil), ("newer", "2\n")] as [(String, String?)] {
            let mac = try Mac("shared-\(name)", in: root)
            try file(mac.marker, bytes: 0)
            for (index, id) in Mac.repos.enumerated() { try mac.downloadShared(id, large: [("a\(index)own", 1000)]) }
            let marker = mac.store.appendingPathComponent(".huggingface-shared-blobs")
            try fm.removeItem(at: marker)
            if let mark { try Data(mark.utf8).write(to: marker) }
            same(try mac.remover.plan(.speechStack, holdingLock: false).bytes, 60, "\(name): nothing in it is counted")
            same(mac.remove(.speechStack).0, .removed(freedBytes: 60), "\(name): the repositories go")
            check(exists(mac.stored("a0own")), "\(name): and what is in it stays")
        }
    }

    /// A shared file that cannot be deleted keeps the repositories that link to it, so Remove finds it again.
    private static func sharedBlobThatWillNotGo(_ root: URL) throws {
        let mac = try Mac("shared-blob-stuck", in: root)
        try file(mac.marker, bytes: 0)
        for (index, id) in Mac.repos.enumerated() { try mac.downloadShared(id, large: [("a\(index)own", 1000)]) }
        let stuck = mac.stored("a2own")
        check(chflags(stuck.path, UInt32(UF_IMMUTABLE)) == 0, "the test locks a file")
        defer { chflags(stuck.path, 0) }

        let (outcome, steps) = mac.remove(.speechStack)
        same(outcome, .partial(freedBytes: 5000), "only what was deleted is called freed")
        check(steps.result.failed.first?.lastPathComponent == Mac.hash("a2own") && exists(stuck), "the one that would not go")
        check(steps.result.failed.count == 13, "and every repository, with its lock folder, waits for it: \(steps.result.failed.count)")
        check(exists(mac.repo(Mac.repos[2])), "its repository stays, so the file can be found again")
        check(!exists(mac.marker) && exists(mac.record), "the app says not installed, and keeps its record")

        chflags(stuck.path, 0)
        same(mac.remove(.speechStack).0, .removed(freedBytes: 1060), "Remove again finishes the job")
        check(!exists(stuck) && !exists(mac.repo(Mac.repos[2])) && !exists(mac.record), "with nothing left")
        check(exists(mac.store), "and the cache's own folder still there")
    }

    /// Inkling starts from the voice environment. Removing Speech keeps it while Inkling is installed.
    private static func speechKeepsInklingWorking(_ root: URL) throws {
        let mac = try Mac("both", in: root)
        try mac.installSpeech(bytesEach: 1000)
        try mac.installInkling()

        let plan = try mac.remover.plan(.speechStack, holdingLock: false)
        check(!plan.removesEnvironment, "Inkling is installed: the environment stays")
        same(plan.bytes, 6000, "only the models are counted")
        let (outcome, _) = mac.remove(.speechStack)
        same(outcome, .removed(freedBytes: 6000), "freed")
        check(exists(mac.env.appendingPathComponent("bin/python")), "Inkling's interpreter is still there")
        check(!exists(mac.marker), "Speech is not installed")
        check(Mac.repos.allSatisfy { !exists(mac.repo($0)) }, "its models are gone")
        check(exists(mac.inkling.appendingPathComponent("checkpoint/config.json")), "Inkling is untouched")
        check(!mac.remover.hasAnything(of: .speechStack), "nothing of Speech is left to remove")
        check(exists(mac.keptForInkling), "the environment is recorded as kept for Inkling")
        check(!exists(mac.record), "a finished removal leaves no record of a download")

        // Inkling removed last takes the environment with it.
        let last = try mac.remover.plan(.inkling, holdingLock: false)
        check(last.removesEnvironment, "nothing needs the environment now")
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700 + 300), "Inkling and the environment")
        check(!exists(mac.env), "the environment is deleted")

        // Inkling removed first leaves the environment to Speech.
        let other = try Mac("inkling-first", in: root)
        try other.installSpeech()
        try other.installInkling()
        same(other.remove(.inkling).0, .removed(freedBytes: 5700), "Inkling alone")
        check(exists(other.marker) && exists(other.env.appendingPathComponent("bin/python")), "Speech keeps its environment")
        check(exists(other.repo(Mac.repos[0])), "and its models")
    }

    // MARK: a Mac where the app never installed Speech

    /// The Hugging Face cache is other apps' too. The same models there, on a Mac where this app never
    /// installed Speech, are not the app's: Remove is not offered, and nothing in the cache is deleted.
    private static func neverInstalledHere(_ root: URL) throws {
        var mac = try Mac("another-tool", in: root)
        for id in Mac.repos { try mac.download(id, bytes: 5000) }
        check(!mac.remover.hasAnything(of: .speechStack), "nothing here is the app's")
        check(!ModelRemovalGate.canRemove(.speechStack, state: .init()) { mac.remover.hasAnything(of: $0) }, "Remove is not offered")
        same(try mac.remover.plan(.speechStack, holdingLock: false).bytes, 0, "nothing is counted")
        // Asked for anyway: nothing goes, and no space is claimed.
        same(mac.remove(.speechStack).0, .removed(freedBytes: 0), "nothing is freed")
        check(Mac.repos.allSatisfy { exists(mac.repo($0).appendingPathComponent("blobs/abc")) && exists(mac.lock($0)) },
              "another tool's models are untouched")
        check(!exists(mac.record) && !exists(mac.env), "and nothing is written")

        // A speech install that never got as far as a download (no marker, no record), beside another
        // tool's models: the environment is the app's and goes, the cache is left alone.
        try file(mac.env.appendingPathComponent("bin/python"), bytes: 300)
        check(mac.remover.hasAnything(of: .speechStack), "the unfinished environment can be removed")
        same(mac.remove(.speechStack).0, .removed(freedBytes: 300), "only the environment is freed")
        check(!exists(mac.env), "the environment is deleted")
        check(Mac.repos.allSatisfy { exists(mac.repo($0)) }, "the cache is still untouched")

        // A download the app started and never finished: no marker, but the app's record. Those are its own.
        mac = try Mac("cancelled-download", in: root)
        try file(mac.env.appendingPathComponent("bin/python"), bytes: 300)
        ModelAssetRemover.noteSpeechDownload(support: mac.support)
        try mac.download(Mac.repos[0], bytes: 1000)
        try mac.download("someone/other-model", bytes: 9000)
        same(mac.remove(.speechStack).0, .removed(freedBytes: 1300), "a cancelled download is removed")
        check(!exists(mac.repo(Mac.repos[0])) && !exists(mac.env), "the repository and the environment are deleted")
        check(exists(mac.repo("someone/other-model")), "another app's model stays")
        check(!exists(mac.record), "and the record goes with them")
        // After that the Mac is one that has nothing of the app's: a model another tool downloads later stays.
        try mac.download(Mac.repos[1], bytes: 1000)
        check(!mac.remover.hasAnything(of: .speechStack), "a later download by another tool is not the app's")

        // A record that is a symlink is no record.
        mac = try Mac("linked-record", in: root)
        try mac.download(Mac.repos[0], bytes: 1000)
        try file(mac.root.appendingPathComponent("elsewhere"))
        try fm.createSymbolicLink(at: mac.record, withDestinationURL: mac.root.appendingPathComponent("elsewhere"))
        check(!mac.remover.hasAnything(of: .speechStack), "a linked record is not evidence")
        ModelAssetRemover.noteSpeechDownload(support: mac.support)
        check(!mac.remover.hasAnything(of: .speechStack), "and is not written through")

        // A developer checkout's environment (none of Settings'): the record alone does not open the cache.
        mac = try Mac("developer", in: root)
        ModelAssetRemover.noteSpeechDownload(support: mac.support)
        try mac.download(Mac.repos[0], bytes: 1000)
        let developer = ModelAssetRemover(support: mac.support, inklingAssets: mac.inkling, voiceEnvironment: nil,
                                          hubCache: mac.hub, speechModelList: mac.list)
        check(!developer.hasAnything(of: .speechStack), "with no environment of Settings', the cache is left alone")
    }

    // MARK: Inkling

    /// Remove Inkling takes the voice environment only when Remove Speech kept it for Inkling. Any other
    /// environment is a Speech install, finished or not.
    private static func inklingAndTheEnvironment(_ root: URL) throws {
        // A cancelled Speech install and no Inkling: nothing of Inkling is on disk.
        var mac = try Mac("speech-cancelled", in: root)
        try file(mac.env.appendingPathComponent("bin/python"), bytes: 300)
        check(!mac.remover.hasAnything(of: .inkling), "an unfinished Speech install is not Inkling's: no Remove on its row")
        check(mac.remover.hasAnything(of: .speechStack), "it is the Speech row's")
        same(mac.remove(.inkling).0, .removed(freedBytes: 0), "asked for anyway, nothing goes")
        check(exists(mac.env.appendingPathComponent("bin/python")), "the Speech install can still be resumed")

        // Inkling installed beside a cancelled Speech install: Inkling goes, the environment stays.
        try mac.installInkling()
        let plan = try mac.remover.plan(.inkling, holdingLock: false)
        check(!plan.removesEnvironment, "the environment is not Inkling's")
        same(plan.bytes, 5700, "and is not counted")
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700), "Inkling alone")
        check(exists(mac.env.appendingPathComponent("bin/python")), "the Speech install can still be resumed")
        same(mac.remove(.speechStack).0, .removed(freedBytes: 300), "and the Speech row removes it")

        // Kept for Inkling, and then a Speech install was started again: the environment is Speech's again.
        mac = try Mac("speech-again", in: root)
        try mac.installSpeech()
        try mac.installInkling()
        _ = mac.remove(.speechStack)
        check(exists(mac.keptForInkling), "kept for Inkling")
        same(try mac.remover.plan(.inkling, holdingLock: false).removesEnvironment, true, "so far it would go with Inkling")
        ModelAssetRemover.noteSpeechDownload(support: mac.support)
        same(try mac.remover.plan(.inkling, holdingLock: false).removesEnvironment, false, "a new Speech download makes it Speech's")
        try file(mac.marker, bytes: 0)
        try? fm.removeItem(at: mac.record)
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700), "and so does a finished Speech install")
        check(exists(mac.marker), "Speech is still installed")
    }

    // MARK: outside the app's folders

    /// Only folders inside the app's support folder are the app's. Anything else is refused before anything stops.
    private static func outsideTheAppsFolders(_ root: URL) throws {
        let mac = try Mac("inside", in: root)
        try mac.installSpeech()
        let elsewhere = root.appendingPathComponent("elsewhere")
        try file(elsewhere.appendingPathComponent("Inkling/checkpoint/config.json"))
        try file(elsewhere.appendingPathComponent("Inkling/draft/novel.txt"))
        try file(elsewhere.appendingPathComponent("voice-env/bin/python"))
        try file(elsewhere.appendingPathComponent("voice-env").appendingPathComponent(ModelAssetRemover.speechMarker), bytes: 0)
        try file(elsewhere.appendingPathComponent("voice-env").appendingPathComponent(ModelAssetRemover.keptForInklingRecord), bytes: 0)

        func remover(inkling: URL, environment: URL?) -> ModelAssetRemover {
            ModelAssetRemover(support: mac.support, inklingAssets: inkling, voiceEnvironment: environment, hubCache: mac.hub, speechModelList: mac.list)
        }
        func refused(_ unit: ModelInstallUnit, _ remover: ModelAssetRemover, _ path: URL, _ what: String, line: UInt = #line) {
            let steps = RecordedSteps(remover)
            same(ModelRemoval.run(unit, installBusy: false, steps: steps), .refused(.unsafePath(path.standardizedFileURL.path)), what, line: line)
            same(steps.calls, ["plan"], "\(what): nothing is stopped", line: line)
            check(!remover.hasAnything(of: unit), "\(what): Remove is not offered", line: line)
        }
        refused(.inkling, remover(inkling: elsewhere.appendingPathComponent("Inkling"), environment: mac.env),
                elsewhere.appendingPathComponent("Inkling"), "an Inkling folder outside the app's")
        refused(.speechStack, remover(inkling: mac.inkling, environment: elsewhere.appendingPathComponent("voice-env")),
                elsewhere.appendingPathComponent("voice-env"), "an environment outside the app's")
        refused(.inkling, remover(inkling: mac.support, environment: mac.env), mac.support, "the support folder itself")
        refused(.inkling, remover(inkling: mac.support.appendingPathComponent("../../../elsewhere/Inkling"), environment: mac.env),
                elsewhere.appendingPathComponent("Inkling"), "a path that climbs out")
        // A folder whose name only starts like the support folder's is not inside it.
        let lookalike = mac.support.deletingLastPathComponent().appendingPathComponent("Violet Agent 2/Inkling")
        try file(lookalike.appendingPathComponent("checkpoint/config.json"))
        refused(.inkling, remover(inkling: lookalike, environment: mac.env), lookalike, "a look-alike folder")
        // Inkling inside, the environment outside (and marked as kept for Inkling): Inkling goes, that environment is left.
        try mac.installInkling()
        let mixed = remover(inkling: mac.inkling, environment: elsewhere.appendingPathComponent("voice-env"))
        same(ModelRemoval.run(.inkling, installBusy: false, steps: RecordedSteps(mixed)), .removed(freedBytes: 5700), "Inkling beside an outside environment")

        for kept in ["Inkling/checkpoint/config.json", "Inkling/draft/novel.txt", "voice-env/bin/python"] {
            check(exists(elsewhere.appendingPathComponent(kept)), "\(kept) outside the app's folders is untouched")
        }
        check(exists(lookalike.appendingPathComponent("checkpoint/config.json")), "the look-alike folder is untouched")
        check(exists(mac.marker) && exists(mac.repo(Mac.repos[0])), "and Speech is as it was")
    }

    // MARK: when Remove is offered, and what it stops

    private static func gate() {
        typealias State = ModelRemovalGate.State
        var asked: [ModelInstallUnit] = []
        func offered(_ unit: ModelInstallUnit?, _ state: State, has: Bool = true) -> Bool {
            ModelRemovalGate.canRemove(unit, state: state) { asked.append($0); return has }
        }
        for unit in [ModelInstallUnit.inkling, .speechStack] {
            check(offered(unit, State()), "\(unit): offered when there is something to remove")
            check(!offered(unit, State(), has: false), "\(unit): not with nothing on disk")
            asked = []
            check(!offered(unit, State(importing: true)), "\(unit): not during an import")
            check(!offered(unit, State(downloading: true)), "\(unit): not during a speech download")
            check(!offered(unit, State(installerBusy: true)), "\(unit): not while the installer is busy")
            check(!offered(unit, State(fixture: true)), "\(unit): not on a made-up Models page")
            same(asked, [], "\(unit): and the disk is not even looked at")
        }
        check(!offered(.speechStack, State(ownsEnvironment: false)), "a developer checkout's Speech is not Settings' to remove")
        same(asked, [], "without looking")
        check(offered(.inkling, State(ownsEnvironment: false)), "Inkling can still be removed there")
        check(!offered(nil, State()), "a row that is neither model has no Remove")

        check(!ModelRemovalGate.installBusy(State()), "idle")
        for busy in [State(importing: true), State(downloading: true), State(installerBusy: true)] {
            check(ModelRemovalGate.installBusy(busy), "busy: \(busy)")
            // The same state refuses a removal that was asked for anyway, and stops nothing.
            let steps = RecordedSteps()
            same(ModelRemoval.run(.inkling, installBusy: ModelRemovalGate.installBusy(busy), steps: steps), .refused(.busy), "refused")
            same(steps.calls, [], "no step is taken")
        }
        check(!ModelRemovalGate.installBusy(State(fixture: true, ownsEnvironment: false)), "neither of these is an install")
    }

    private static func stops() {
        typealias Phone = ModelRemovalStops.Phone
        // The host: local setup is marked paused, each phone stops its own, then the Mac's own place at the Inkling
        // server (it runs with no phone, so the phones' stops alone would leave it serving files about to be
        // deleted), and for Speech the Mac's own loading and the shared process.
        same(ModelRemovalStops.host(.speechStack), [.pauseLocalSetup, .phones, .inklingServer, .speechDaemon],
             "the host, for Speech: Inkling does not run without it, on the Mac either")
        same(ModelRemovalStops.host(.inkling), [.pauseLocalSetup, .phones, .inklingServer],
             "the host, for Inkling: the speech models keep running")
        for unit in ModelInstallUnit.allCases {
            let host = ModelRemovalStops.host(unit)
            check(host.firstIndex(of: .phones)! < host.firstIndex(of: .inklingServer)!,
                  "\(unit): the phones leave the Inkling server before the Mac, so the Mac's leaving is the last and ends it")
        }
        check(ModelRemovalStops.host(.speechStack).last == .speechDaemon, "the shared speech process ends after everything that uses it")

        // Remove Inkling.
        same(ModelRemovalStops.phone(.inkling, Phone(backend: .local)), [.voice, .builder, .appAnswers, .inklingServer], "Inkling, local")
        same(ModelRemovalStops.phone(.inkling, Phone(backend: .local, buildingWithInkling: true)),
             [.build, .voice, .builder, .appAnswers, .inklingServer],
             "a build in progress is ended first, while the voice server can still be told")
        same(ModelRemovalStops.phone(.inkling, Phone(backend: .chatGPT, chatGPTBuilds: true)), [.builder, .inklingServer],
             "ChatGPT goes on talking and answering phone apps")
        same(ModelRemovalStops.phone(.inkling, Phone(backend: .chatGPT)), [.builder, .appAnswers, .inklingServer],
             "ChatGPT without its builder: Inkling was answering phone apps")
        same(ModelRemovalStops.phone(.inkling, Phone(backend: .bro, buildingWithInkling: true)), [.build, .builder, .appAnswers, .inklingServer],
             "Bro goes on talking")

        // Remove Speech. On the local backend Inkling runs only beside Speech, so it stops too.
        same(ModelRemovalStops.phone(.speechStack, Phone(backend: .local)), [.voice, .builder, .appAnswers, .inklingServer], "Speech, local")
        same(ModelRemovalStops.phone(.speechStack, Phone(backend: .local, buildingWithInkling: true)),
             [.build, .voice, .builder, .appAnswers, .inklingServer], "a build Inkling is writing ends with it")
        same(ModelRemovalStops.phone(.speechStack, Phone(backend: .chatGPT, buildingWithInkling: true, chatGPTBuilds: true)), [.voice],
             "ChatGPT's voice needs Speech; its builds do not")
        same(ModelRemovalStops.phone(.speechStack, Phone(backend: .bro)), [], "Bro needs none of it")

        // Every list ends a build before anything it depends on, and never leaves one "building".
        for unit in [ModelInstallUnit.inkling, .speechStack] {
            for backend in [ModelRemovalStops.Backend.local, .chatGPT, .bro] {
                for chatGPTBuilds in [false, true] {
                    let list = ModelRemovalStops.phone(unit, Phone(backend: backend, buildingWithInkling: true, chatGPTBuilds: chatGPTBuilds))
                    if list.contains(.inklingServer) {
                        same(list.first, .build, "\(unit) \(backend): the build ends before the server it uses")
                    } else {
                        check(!list.contains(.build), "\(unit) \(backend): a build whose server stays is left alone")
                    }
                    check(!list.contains(.pauseLocalSetup) && !list.contains(.phones) && !list.contains(.speechDaemon),
                          "\(unit) \(backend): a phone takes none of the host's steps")
                }
            }
        }
    }

    private static func inkling(_ root: URL) throws {
        let mac = try Mac("inkling", in: root)
        try mac.installInkling()
        try file(mac.inkling.appendingPathComponent(".checkpoint-download/part"), bytes: 40)
        try file(mac.inkling.appendingPathComponent("draft/model.safetensors"), bytes: 60)
        try file(mac.inkling.appendingPathComponent("user-notes.txt"))
        // The folder it was imported from is the owner's.
        let imported = mac.root.appendingPathComponent("Downloads/inkling")
        try file(imported.appendingPathComponent("checkpoint/config.json"))

        let (outcome, _) = mac.remove(.inkling)
        same(outcome, .removed(freedBytes: 5700 + 100), "all four folders are counted")
        for name in ModelAssetRemover.inklingFolders { check(!exists(mac.inkling.appendingPathComponent(name)), "\(name) is deleted") }
        check(exists(mac.inkling.appendingPathComponent("user-notes.txt")), "a file the app does not know stays")
        check(exists(mac.inkling.appendingPathComponent(".install-lock")), "the lock stays, so an installer cannot slip past")
        check(exists(imported.appendingPathComponent("checkpoint/config.json")), "the imported folder stays")
        check(!mac.remover.hasAnything(of: .inkling), "nothing is left to remove")

        // A partial download alone can be removed.
        try file(mac.inkling.appendingPathComponent(".checkpoint-download/part"), bytes: 40)
        check(mac.remover.hasAnything(of: .inkling), "a partial download can be removed")
        same(mac.remove(.inkling).0, .removed(freedBytes: 40), "and is")
        // The lock is released with the plan: Inkling can be removed again after a reinstall.
        try mac.installInkling()
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700), "removed again after a reinstall")
    }

    // MARK: the unreleased layout

    /// One build kept the weights inside the environment (voice-env/violet-models). It is still read, and still removed.
    private static func theBuildBeforeThisOne(_ root: URL) throws {
        let mac = try Mac("managed", in: root)
        try file(mac.env.appendingPathComponent("bin/python"), bytes: 300)
        try file(mac.marker, bytes: 0)
        check(AgentIsolation.speechCache(mac.env).isEmpty, "the shared cache is the default")
        let managed = mac.env.appendingPathComponent("violet-models/hub")
        for id in Mac.repos { try mac.download(id, bytes: 1000, in: managed) }
        same(AgentIsolation.speechCache(mac.env), ["HF_HOME": managed.deletingLastPathComponent().path, "HF_HUB_CACHE": managed.path],
             "weights already inside the environment are still read from there")
        try mac.installInkling()

        same(mac.remove(.speechStack).0, .removed(freedBytes: 6000), "the weights inside the environment are freed")
        check(!exists(mac.env.appendingPathComponent("violet-models")), "and gone")
        check(exists(mac.env.appendingPathComponent("bin/python")), "Inkling's interpreter stays")
        check(AgentIsolation.speechCache(mac.env).isEmpty, "the next install downloads to the shared cache")
    }

    // MARK: symlinks

    private static func symlinks(_ root: URL) throws {
        // The owner's precious folder, which nothing may reach.
        let precious = root.appendingPathComponent("precious")
        try file(precious.appendingPathComponent("thesis.txt"))

        // A repository folder that is a symlink: the link is left, and what it points at is untouched.
        var mac = try Mac("linked-repo", in: root)
        try mac.installSpeech()
        try fm.removeItem(at: mac.repo(Mac.repos[0]))
        try fm.createSymbolicLink(at: mac.repo(Mac.repos[0]), withDestinationURL: precious)
        var plan = try mac.remover.plan(.speechStack, holdingLock: false)
        same(plan.skipped.map(\.lastPathComponent), [mac.repo(Mac.repos[0]).lastPathComponent], "a linked repository is skipped")
        _ = mac.remove(.speechStack)
        check(exists(precious.appendingPathComponent("thesis.txt")), "what a linked repository points at is untouched")
        check(exists(mac.repo(Mac.repos[0])), "and the link is left in place")
        check(!exists(mac.repo(Mac.repos[1])), "the real repositories are deleted")

        // A symlink inside a repository (as every snapshot has) is unlinked, never followed.
        mac = try Mac("link-inside", in: root)
        try mac.installSpeech()
        try fm.createSymbolicLink(at: mac.repo(Mac.repos[1]).appendingPathComponent("snapshots/out"), withDestinationURL: precious)
        try fm.createSymbolicLink(at: mac.repo(Mac.repos[1]).appendingPathComponent("snapshots/thesis"),
                                  withDestinationURL: precious.appendingPathComponent("thesis.txt"))
        plan = try mac.remover.plan(.speechStack, holdingLock: false)
        same(plan.bytes, 6300, "what a link points at is not counted")
        same(mac.remove(.speechStack).0, .removed(freedBytes: 6300), "removed")
        check(exists(precious.appendingPathComponent("thesis.txt")), "a link inside a repository is not followed")

        // The whole cache is a symlink to another disk: the named repositories are removed there, nothing else.
        mac = try Mac("linked-cache", in: root)
        let disk = root.appendingPathComponent("other-disk/hub")
        try folder(disk)
        try folder(mac.hub.deletingLastPathComponent())
        try fm.createSymbolicLink(at: mac.hub, withDestinationURL: disk)
        try mac.installSpeech()
        try mac.download("someone/other-model", bytes: 50)
        same(mac.remove(.speechStack).0, .removed(freedBytes: 6300), "a cache on another disk")
        check(exists(mac.hub) && exists(disk.appendingPathComponent("models--someone--other-model/blobs/abc")), "the link and the other model stay")
        check(!exists(disk.appendingPathComponent(mac.repo(Mac.repos[0]).lastPathComponent)), "the named repository is deleted there")

        // The .locks folder is a symlink: nothing is deleted through it.
        mac = try Mac("linked-locks", in: root)
        try mac.installSpeech()
        try fm.removeItem(at: mac.hub.appendingPathComponent(".locks"))
        try folder(precious.appendingPathComponent(mac.repo(Mac.repos[0]).lastPathComponent))
        try fm.createSymbolicLink(at: mac.hub.appendingPathComponent(".locks"), withDestinationURL: precious)
        _ = mac.remove(.speechStack)
        check(exists(precious.appendingPathComponent(mac.repo(Mac.repos[0]).lastPathComponent)), "nothing is deleted through a linked .locks")

        // The environment is a symlink: not the app's own folder. Refused, and nothing is stopped.
        mac = try Mac("linked-env", in: root)
        try mac.installSpeech()
        try fm.removeItem(at: mac.env)
        try fm.createSymbolicLink(at: mac.env, withDestinationURL: precious)
        var (outcome, steps) = mac.remove(.speechStack)
        same(outcome, .refused(.unsafePath(mac.env.path)), "a linked environment is refused")
        same(steps.calls, ["plan"], "nothing was stopped")
        check(exists(precious.appendingPathComponent("thesis.txt")) && exists(mac.repo(Mac.repos[0])), "and nothing was deleted")
        // Inkling does not own that environment either: it is removed, the link is left.
        try mac.installInkling()
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700), "Inkling beside a linked environment")
        check(exists(mac.env) && exists(precious.appendingPathComponent("thesis.txt")), "the linked environment is left alone")

        // The Inkling folder is a symlink: refused.
        mac = try Mac("linked-inkling", in: root)
        try file(precious.appendingPathComponent("checkpoint/config.json"))
        try fm.createSymbolicLink(at: mac.inkling, withDestinationURL: precious)
        (outcome, steps) = mac.remove(.inkling)
        same(outcome, .refused(.unsafePath(mac.inkling.path)), "a linked Inkling folder is refused")
        same(steps.calls, ["plan"], "nothing was stopped")
        check(exists(precious.appendingPathComponent("checkpoint/config.json")), "and nothing was deleted")
        check(!mac.remover.hasAnything(of: .inkling), "Remove is not offered for it")

        // What leads to the support folder may be a symlink: a home folder on another disk is the owner's own arrangement.
        let real = root.appendingPathComponent("volume/home")
        try folder(real)
        let home = root.appendingPathComponent("home-link")
        try fm.createSymbolicLink(at: home, withDestinationURL: real)
        mac = try Mac("lib", in: home)
        try mac.installInkling()
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700), "a home folder reached through a symlink")
    }

    // MARK: the list

    /// With no list it can trust, Remove Speech removes nothing at all.
    private static func theModelList(_ root: URL) throws {
        let shipped = try SpeechModelDownloads.load(shippedList)
        same(shipped.map(\.repo), Mac.repos, "the shipped list names the six repositories")
        same(shipped, SpeechModelDownloads.standard, "and the Models rows name the same ones")
        same(shipped[0].cacheFolderName, "models--mlx-community--silero-vad", "the cache folder of a repository")

        let mac = try Mac("list", in: root)
        try mac.installSpeech()
        try file(mac.root.appendingPathComponent("cache/huggingface/token"))
        let bad: [String: String] = [
            "no file": "",
            "not JSON": "models:",
            "no models": #"{"models": []}"#,
            "the cache itself": #"{"models": [{"id": "voice-vad", "repo": ""}]}"#,
            "the parent": #"{"models": [{"id": "voice-vad", "repo": "../.."}]}"#,
            "a path": #"{"models": [{"id": "voice-vad", "repo": "a/b/c"}]}"#,
            "dots": #"{"models": [{"id": "voice-vad", "repo": "mlx-community/..x"}]}"#,
            "an absolute path": #"{"models": [{"id": "voice-vad", "repo": "/etc/passwd"}]}"#,
            "one name": #"{"models": [{"id": "voice-vad", "repo": "silero"}]}"#,
            "an unknown id": #"{"models": [{"id": "inkling-llm", "repo": "a/b"}]}"#,
            "twice": #"{"models": [{"id": "voice-vad", "repo": "a/b"}, {"id": "voice-tts", "repo": "a/b"}]}"#,
            "one good, one bad": #"{"models": [{"id": "voice-vad", "repo": "mlx-community/silero-vad"}, {"id": "voice-tts", "repo": "x/../y"}]}"#,
        ]
        for (name, text) in bad.sorted(by: { $0.key < $1.key }) {
            if name == "no file" { try? fm.removeItem(at: mac.list) } else { try Data(text.utf8).write(to: mac.list) }
            let (outcome, steps) = mac.remove(.speechStack)
            guard case .refused(.unreadableModelList) = outcome else {
                check(false, "\(name): must be refused, got \(outcome)")
                continue
            }
            same(steps.calls, ["plan"], "\(name): nothing is stopped")
            check(exists(mac.marker) && Mac.repos.allSatisfy { exists(mac.repo($0)) }, "\(name): nothing is deleted")
            check(!mac.remover.hasAnything(of: .speechStack), "\(name): Remove is not offered")
        }
        check(exists(mac.root.appendingPathComponent("cache/huggingface/token")), "the cache's own files stay")
        // The same list does not stop Inkling from being removed.
        try mac.installInkling()
        same(mac.remove(.inkling).0, .removed(freedBytes: 5700), "Inkling needs no list")
    }

    // MARK: a file that will not go

    private static func partial(_ root: URL) throws {
        let mac = try Mac("partial", in: root)
        try mac.installSpeech(bytesEach: 1000)
        let stuck = mac.repo(Mac.repos[2])
        check(chflags(stuck.appendingPathComponent("blobs/abc").path, UInt32(UF_IMMUTABLE)) == 0, "the test locks a file")
        defer { chflags(stuck.appendingPathComponent("blobs/abc").path, 0) }

        let (outcome, steps) = mac.remove(.speechStack)
        same(steps.calls, ["plan", "stop", "delete", "settle"], "state is settled after a partial removal too")
        same(outcome, .partial(freedBytes: 5300), "only what was deleted is called freed")
        same(steps.result.failed.map(\.lastPathComponent), [stuck.lastPathComponent], "the one that would not go")
        check(!exists(mac.marker), "the marker went first: the app says not installed")
        check(!exists(mac.repo(Mac.repos[3])) && !exists(mac.env), "the rest was deleted past it")
        check(exists(mac.record), "the app's record stays, so what is left is still its own")
        check(mac.remover.hasAnything(of: .speechStack), "Remove is offered again for what is left")

        chflags(stuck.appendingPathComponent("blobs/abc").path, 0)
        same(mac.remove(.speechStack).0, .removed(freedBytes: 1000), "and finishes the job")
        check(!exists(mac.record) && !mac.remover.hasAnything(of: .speechStack), "with nothing left, and no record")
    }

    // MARK: afterwards

    private static func reinstall() {
        let executor = RemovalTestExecutor()
        let coordinator = ModelInstallCoordinator(executor: executor, dispatchToMain: { $0() })
        executor.installed = [.inkling, .speechStack]
        coordinator.reconcileRuntime(.init(inklingInstalled: true, inklingReady: true, speechInstalled: true, speechReady: true))
        same(coordinator.snapshot.state(for: "inkling-llm")?.phase, .readyToUse, "installed and running")
        check(!coordinator.isBusy, "idle")

        // Removed: not installed, and it can be installed again.
        executor.installed = [.speechStack]
        coordinator.unitRemoved(.inkling)
        same(coordinator.snapshot.state(for: "inkling-llm")?.phase, .idle, "removed Inkling is not installed")
        same(coordinator.snapshot.state(for: "voice-vad")?.phase, .readyToUse, "Speech is as it was")
        executor.installed = []
        coordinator.unitRemoved(.speechStack)
        for id in ModelInstallUnit.speechStack.modelIDs { same(coordinator.snapshot.state(for: id)?.phase, .idle, "\(id) is not installed") }

        // A removal that left Inkling whole (nothing could be deleted) does not claim otherwise.
        executor.installed = [.inkling]
        coordinator.unitRemoved(.inkling)
        same(coordinator.snapshot.state(for: "inkling-llm")?.phase, .readyToStart, "still installed, and stopped")
        executor.installed = []
        coordinator.unitRemoved(.inkling)

        coordinator.install(modelID: "inkling-llm")
        same(executor.started, [.inkling], "a removed model can be installed again")
        check(coordinator.isBusy, "an install is busy")
        // During an install the coordinator's state is the install's.
        coordinator.unitRemoved(.inkling)
        check(coordinator.isBusy && coordinator.snapshot.activeUnit == .inkling, "a running install is not reset")
        coordinator.install(modelID: "voice-vad")
        same(coordinator.snapshot.queuedUnits, [.speechStack], "queued")
    }

    // MARK: the words

    private static func copy() {
        /// a real plan, from a Mac sized to order
        func plan(_ unit: ModelInstallUnit, bytes: Int, shared: Int = 0, environment: Bool = false, kept: Bool = false) -> ModelRemovalPlan? {
            let root = fm.temporaryDirectory.appendingPathComponent("violet-removal-copy-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: root) }
            guard let mac = try? Mac("m", in: root) else { return nil }
            if unit == .inkling {
                try? file(mac.inkling.appendingPathComponent("checkpoint/config.json"), bytes: bytes)
                if kept { try? file(mac.keptForInkling, bytes: 0) }
            } else {
                try? file(mac.marker, bytes: bytes - shared)
                if shared > 0 { try? mac.download(Mac.repos[0], bytes: shared) }
                if !environment { try? file(mac.inkling.appendingPathComponent("checkpoint/config.json")) }
            }
            return try? mac.remover.plan(unit, holdingLock: false)
        }

        same(ModelRemovalCopy.bytes(3_940_000_000), "3.9 GB", "gigabytes")
        same(ModelRemovalCopy.bytes(17_400_000_000), "17 GB", "many gigabytes")
        same(ModelRemovalCopy.bytes(2_000_000_000), "2 GB", "a round figure")
        same(ModelRemovalCopy.bytes(420_400_000), "420 MB", "megabytes")
        same(ModelRemovalCopy.bytes(900), "1 KB", "something small")

        var confirmations: [String] = []
        func confirm(_ unit: ModelInstallUnit, _ plan: ModelRemovalPlan?, _ facts: ModelRemovalCopy.Facts = .init()) -> String {
            let said = ModelRemovalCopy.confirmation(unit: unit, plan: plan, facts: facts)
            confirmations.append(said)
            return said
        }
        same(confirm(.speechStack, plan(.speechStack, bytes: 3_000_000, shared: 2_000_000), .init(inklingInstalled: true)),
             "This removes Speech and frees 3 MB. Violet will not hear you or speak, and Inkling will not run. You can install it again.",
             "Speech, with Inkling installed")
        same(confirm(.speechStack, plan(.speechStack, bytes: 2_000_000, environment: true)),
             "This removes Speech and frees 2 MB. Violet will not hear you or speak. You can install it again.", "Speech alone")
        same(confirm(.speechStack, plan(.speechStack, bytes: 2_000_000), .init(buildInProgress: true, inklingInstalled: true)),
             "This removes Speech and frees 2 MB. Violet will not hear you or speak, and the app Inkling is building stops. "
             + "You can install it again.", "Speech, during a build")
        // Every phone's voice is OpenAI's: it carries on, so it is not said to stop.
        same(confirm(.speechStack, plan(.speechStack, bytes: 2_000_000), .init(inklingInstalled: true, voiceCarriesOn: true)),
             "This removes Speech and frees 2 MB. Local voice and Inkling will not run. You can install it again.",
             "Speech, with OpenAI voice on the phone")
        same(confirm(.speechStack, plan(.speechStack, bytes: 2_000_000, environment: true), .init(voiceCarriesOn: true)),
             "This removes Speech and frees 2 MB. Local voice will not run. You can install it again.",
             "Speech alone, with OpenAI voice on the phone")
        for text in confirmations.suffix(2) { check(!text.contains("hear"), "voice that carries on is not said to stop: \(text)") }
        same(confirm(.inkling, plan(.inkling, bytes: 17_400_000, kept: true)),
             "This removes Inkling and frees 17 MB. Local chat and local app builds stop. You can install it again.", "Inkling")
        same(confirm(.inkling, plan(.inkling, bytes: 17_400_000), .init(buildInProgress: true)),
             "This removes Inkling and frees 17 MB. Local chat stops, and so does the app being built now. You can install it again.",
             "Inkling, during a build")
        // Nothing could be measured: no figure is made up.
        same(confirm(.inkling, nil), "This removes Inkling from this Mac. Local chat and local app builds stop. You can install it again.",
             "no plan, no figure")
        let said = confirmations[2]
        for text in confirmations {
            same(text.components(separatedBy: ". ").count, 3, "three short sentences: \(text)")
            check(text.count <= 140, "short (\(text.count) characters): \(text)")
            // no count of models, and nothing said to stop that carries on (chat in text through ChatGPT)
            for word in ["five", "six", "ChatGPT", "folder", "tools"] { check(!text.contains(word), "\"\(word)\" in: \(text)") }
        }

        // One part of Speech: what it frees, and that Speech stops until it is installed again.
        func part(_ bytes: Int, _ facts: ModelRemovalCopy.Facts = .init()) -> String {
            let root = fm.temporaryDirectory.appendingPathComponent("violet-removal-copy-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: root) }
            let mac = try? Mac("m", in: root)
            try? file(mac!.marker, bytes: 0)
            try? mac?.download(Mac.repos[0], bytes: bytes)
            return ModelRemovalCopy.partConfirmation(name: "Silero VAD", plan: try? mac?.remover.plan(.speechStack, part: "voice-vad", holdingLock: false),
                                                     facts: facts)
        }
        let parts = [
            (part(2_000_000), "This removes Silero VAD and frees 2 MB. Speech stops until you install it again."),
            (part(2_000_000, .init(inklingInstalled: true, voiceCarriesOn: true)),
             "This removes Silero VAD and frees 2 MB. Speech stops until you install it again. Inkling stops too."),
            (part(2_000_000, .init(buildInProgress: true, inklingInstalled: true)),
             "This removes Silero VAD and frees 2 MB. Speech stops until you install it again. Inkling stops too, and so does the app it is building."),
            (ModelRemovalCopy.partConfirmation(name: "Silero VAD", plan: nil, facts: .init()),
             "This removes Silero VAD from this Mac. Speech stops until you install it again."),
        ]
        for (got, want) in parts {
            same(got, want, "a part's confirmation")
            check(got.components(separatedBy: ". ").count <= 3 && got.count <= 140, "at most three short sentences: \(got)")
            check(got.contains("Speech stops until you install it again."), "it says Speech stops: \(got)")
        }
        same(ModelRemovalCopy.partResult(name: "Silero VAD", outcome: .removed(freedBytes: 2_000_000)),
             "Silero VAD removed. 2 MB freed. Install Speech to use it again.", "a part removed")
        same(ModelRemovalCopy.partResult(name: "Silero VAD", outcome: .partial(freedBytes: 5)),
             "Speech was stopped, but some of Silero VAD's files could not be removed. Try Remove again.", "a part, partly")
        same(ModelRemovalCopy.partResult(name: "Silero VAD", outcome: .refused(.busy)),
             "Wait for model installation or removal to finish, then try again.", "a part, busy")

        same(ModelRemovalCopy.result(unit: .speechStack, outcome: .removed(freedBytes: 3_940_000_000)),
             "Speech removed. 3.9 GB freed. You can install it again.", "removed")
        same(ModelRemovalCopy.result(unit: .inkling, outcome: .removed(freedBytes: 0)), "Inkling removed. You can install it again.", "nothing to count")
        same(ModelRemovalCopy.result(unit: .inkling, outcome: .partial(freedBytes: 5)),
             "Inkling was stopped, but some of its files could not be removed. Try Remove again.", "partial: no space is claimed")
        same(ModelRemovalCopy.result(unit: .inkling, outcome: .refused(.busy)),
             "Wait for model installation or removal to finish, then try again.", "busy")

        // No path, file name or code in anything the owner reads.
        let secret = "/Users/ada/Library/Application Support/Violet Agent/voice-env"
        var all = [said, ModelRemovalCopy.notNow]
        for error in [ModelRemovalError.busy, .unsafePath(secret), .unreadableModelList("cannot read speech_models.json")] {
            all.append(ModelRemovalCopy.result(unit: .speechStack, outcome: .refused(error)))
            all.append(error.localizedDescription)
        }
        for unit in [ModelInstallUnit.inkling, .speechStack] {
            all.append(ModelRemovalCopy.result(unit: unit, outcome: .partial(freedBytes: 1)))
            all.append(ModelRemovalCopy.confirmation(unit: unit, plan: nil, facts: .init(buildInProgress: true, inklingInstalled: true)))
            all.append(ModelRemovalCopy.confirmation(unit: unit, plan: plan(unit, bytes: 2_000_000, shared: 1_000_000, kept: true),
                                                     facts: .init(buildInProgress: true, inklingInstalled: true)))
        }
        for text in all {
            for word in ["/", "voice-env", ".json", "huggingface", "cache", "symlink", "lock", "Error", "errno"] {
                check(!text.contains(word), "\"\(word)\" in: \(text)")
            }
        }
        check(ModelRemovalError.unsafePath(secret).detail.contains(secret), "the path is kept for the log")
    }
}
