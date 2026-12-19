// Pure-Foundation local model installer state machine, structured telemetry,
// cancellation/resume handling, Install All scope reconciliation, and injectable
// executors for offline tests and dev previews.
import Foundation
import Darwin

// MARK: - Removing a model
//
// Remove Inkling and Remove Speech in Settings › Models. The order is fixed (ModelRemoval.run): check
// first, then stop what uses the model, then delete. A check that fails stops nothing.
//
// What may be deleted:
//   - named folders inside the app's own Inkling folder and its own voice environment;
//   - in the Hugging Face cache, which other apps share, only the repositories the app's own download
//     list names (voice/violet_voice/speech_models.json): never the cache itself, another model, or
//     anything reached through a symlink. Where the cache keeps every repository's large files together
//     in its own blobs folder, the files those repositories link to go too, unless another repository in
//     the cache links to the same file. Nothing outside the cache is deleted.
// The cache is touched only on a Mac where this app installed Speech: the environment's marker says so,
// or the record the app writes when a speech download starts and when a removal of it starts. Another
// tool's copy of the same models, on a Mac that never installed Speech here, is not the app's to delete.
// The voice environment also starts Inkling. Remove Speech keeps it while Inkling is installed and
// records that; Remove Inkling takes it only with that record. Any other environment is Speech's.
//
// One part of Speech (Silero VAD, …) can be removed by itself: only the repositories the list names for
// that part, under the same rules, and the marker, so Speech says "not installed" and stops. The
// environment and the other parts stay, and installing Speech again downloads only what is missing.

enum ModelRemovalError: LocalizedError, Equatable {
    case busy
    /// the path is for the log; the owner is not shown it
    case unsafePath(String)
    case unreadableModelList(String)

    var errorDescription: String? {
        switch self {
        case .busy: return "Wait for model installation or removal to finish, then try again."
        case .unsafePath: return "Violet Agent can only remove model files from its own folders. Nothing was removed."
        case .unreadableModelList:
            return "Violet Agent could not read its list of speech models, so nothing was removed. Install the latest Violet Agent, then try again."
        }
    }

    /// what the log gets
    var detail: String {
        switch self {
        case .busy: return "an install holds the lock"
        case .unsafePath(let path): return "not a folder of the app's own: \(path)"
        case .unreadableModelList(let why): return "speech model list: \(why)"
        }
    }
}

/// One speech model download, as speech_models.json names it.
struct SpeechModelDownload: Equatable, Sendable {
    /// the model it belongs to in Settings › Models (voice-vad, voice-tts, …)
    let id: String
    /// owner/name on Hugging Face
    let repo: String

    /// its folder in a Hugging Face hub cache
    var cacheFolderName: String { "models--" + repo.replacingOccurrences(of: "/", with: "--") }
}

/// The speech repositories the app downloads: one list, read by download_models.py and here, so what
/// Remove Speech deletes and what the Disk figure counts is what was downloaded.
enum SpeechModelDownloads {
    static let fileName = "speech_models.json"

    static func listFile(repo: URL) -> URL {
        repo.appendingPathComponent("companion/mac/voice/violet_voice", isDirectory: true).appendingPathComponent(fileName)
    }

    /// The same list from the names the Models rows show, for the Disk figure when the file cannot be read.
    /// Removal never uses it: with no readable file, nothing is removed.
    static let standard: [SpeechModelDownload] = [
        SpeechModelDownload(id: "voice-vad", repo: LocalModelInventory.vadRepo),
        SpeechModelDownload(id: "voice-turn", repo: LocalModelInventory.turnRepo),
        SpeechModelDownload(id: "voice-asr-stream", repo: LocalModelInventory.streamASRRepo),
        SpeechModelDownload(id: "voice-asr-final", repo: LocalModelInventory.finalASRRepo),
        SpeechModelDownload(id: "voice-tts", repo: LocalModelInventory.defaultTTSRepo),
        SpeechModelDownload(id: "voice-tts", repo: LocalModelInventory.voicesRepo),
    ]

    /// owner/name: it becomes one folder name, so no further separators and no "..".
    static func isRepositoryID(_ text: String) -> Bool {
        let part = "[A-Za-z0-9][A-Za-z0-9_.-]*"
        return text.range(of: "^\(part)/\(part)$", options: .regularExpression) != nil && !text.contains("..")
    }

    static func load(_ file: URL) throws -> [SpeechModelDownload] {
        func bad(_ why: String) -> ModelRemovalError { .unreadableModelList(why) }
        guard let data = try? Data(contentsOf: file) else { throw bad("cannot read \(file.lastPathComponent)") }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["models"] as? [[String: Any]], !entries.isEmpty else { throw bad("no models") }
        var out: [SpeechModelDownload] = []
        for entry in entries {
            guard let id = entry["id"] as? String, ModelInstallUnit.speechStack.modelIDs.contains(id) else { throw bad("an unknown model id") }
            guard let repo = entry["repo"] as? String, isRepositoryID(repo) else { throw bad("an invalid repository") }
            guard !out.contains(where: { $0.repo == repo }) else { throw bad("a repository listed twice") }
            out.append(SpeechModelDownload(id: id, repo: repo))
        }
        return out
    }
}

/// One thing removal deletes, measured before anything is touched.
struct ModelRemovalTarget: Equatable, Sendable {
    let url: URL
    /// what deleting it frees: its regular files, each counted once; a symlink counts for nothing, since only the link goes
    let bytes: Int64
    /// in the Hugging Face cache other apps can use, not in a folder of the app's own
    let shared: Bool
    /// a file in the cache's own blobs folder that only the listed repositories link to
    var blob = false
}

/// A removal that was checked and measured; nothing is deleted yet. While it lives it holds the Inkling
/// installer's lock, so no install starts between the check and the delete.
final class ModelRemovalPlan {
    let unit: ModelInstallUnit
    /// one part of Speech only (voice-vad, …); nil: the whole unit
    let part: String?
    let targets: [ModelRemovalTarget]
    /// the voice environment goes too: nothing else installed needs it
    let removesEnvironment: Bool
    /// entries left alone because they are symlinks (for the log)
    let skipped: [URL]
    /// checked without measuring, only to ask whether anything is there: it is never deleted from
    let measured: Bool
    /// Remove Speech leaves the environment for Inkling: the record to write there once the models are gone
    fileprivate let keptForInkling: URL?
    /// for the shared files: the cache's real path and the listed repositories, to look again before deleting
    fileprivate let cache: (hub: String, repositories: [URL])?
    private let lock: Int32

    var bytes: Int64 { targets.reduce(0) { $0 + $1.bytes } }
    var sharedBytes: Int64 { targets.filter(\.shared).reduce(0) { $0 + $1.bytes } }

    fileprivate init(unit: ModelInstallUnit, part: String?, targets: [ModelRemovalTarget], removesEnvironment: Bool, skipped: [URL],
                     measured: Bool, keptForInkling: URL?, cache: (hub: String, repositories: [URL])?, lock: Int32) {
        self.measured = measured
        self.unit = unit
        self.part = part
        self.targets = targets
        self.removesEnvironment = removesEnvironment
        self.skipped = skipped
        self.keptForInkling = keptForInkling
        self.cache = cache
        self.lock = lock
    }

    deinit {
        if lock >= 0 {
            flock(lock, LOCK_UN)
            close(lock)
        }
    }
}

struct ModelRemovalResult: Equatable, Sendable {
    /// the bytes of the targets that were deleted
    var freedBytes: Int64 = 0
    var failed: [URL] = []
}

struct ModelAssetRemover {
    /// the app's support folder; the folders below are the app's own only inside it
    let support: URL
    let inklingAssets: URL
    /// the voice environment Settings owns (Application Support, never a developer checkout's); nil: leave environments alone
    let voiceEnvironment: URL?
    /// the Hugging Face hub cache the speech downloads went to
    let hubCache: URL
    /// speech_models.json
    let speechModelList: URL

    static let inklingFolders = [InklingAssetProbe.runtimeDirectoryName, "checkpoint", ".checkpoint-download", "draft"]
    static let speechMarker = ".violet-voice-models-ready"
    /// where the build before this one put the weights (inside the environment)
    static let managedModels = "violet-models"
    /// In the support folder: this app started a speech download, or a removal of one, on this Mac. With
    /// the marker gone (a download that never finished, a removal that left a file) it is what still says
    /// the listed repositories in the shared cache are the app's.
    static let speechRecord = ".violet-speech-downloads"
    /// In the environment: Remove Speech left it here for Inkling, so it goes with Inkling.
    static let keptForInklingRecord = ".violet-kept-for-inkling"

    /// A speech download is starting. An empty file; a symlink in its place is not written through.
    static func noteSpeechDownload(support: URL) {
        let fd = open(support.appendingPathComponent(speechRecord).path, O_CREAT | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        if fd >= 0 { close(fd) }
    }

    // MARK: check and measure

    /// Checks every path and measures what would go. Deletes nothing and stops nothing.
    /// `holdingLock`: take the Inkling installer's lock and keep it while the plan lives (the real removal);
    /// without it nothing is created on disk (the confirmation's size).
    /// `measuring`: false leaves every size 0 and does not look for the cache's shared files, for asking only
    /// whether there is anything to remove; `delete` refuses such a plan.
    /// `part`: one of Speech's models by id. Only its repositories and the marker are in the plan, and
    /// nothing at all when none of its repositories is there to remove.
    func plan(_ unit: ModelInstallUnit, part: String? = nil, holdingLock: Bool = true, measuring: Bool = true) throws -> ModelRemovalPlan {
        if let part, unit != .speechStack || !unit.modelIDs.contains(part) { throw ModelRemovalError.unsafePath("not a part of Speech: \(part)") }
        var seen = Set<FileIdentity>()
        var targets: [ModelRemovalTarget] = []
        var skipped: [URL] = []
        var lock: Int32 = -1
        var removesEnvironment = false
        var keptForInkling: URL?
        var cache: (hub: String, repositories: [URL])?
        func add(_ url: URL, shared: Bool = false, blob: Bool = false) {
            targets.append(ModelRemovalTarget(url: url, bytes: measuring ? Self.measure(url, seen: &seen) : 0, shared: shared,
                                              blob: blob))
        }

        // The folders of the unit being removed must be the app's own, or nothing is removed. The other
        // unit's folders are only looked at: an environment that is not the app's own is left alone.
        let inkling = unit == .inkling ? try ownFolder(inklingAssets) : nil
        let environment: URL?
        switch (unit, voiceEnvironment) {
        case (_, nil): environment = nil
        case (.speechStack, let folder?): environment = try ownFolder(folder)
        case (.inkling, let folder?): environment = (try? ownFolder(folder)) ?? nil
        }
        // Inkling starts from the voice environment, wherever its own folder really is.
        let inklingInstalled = ["checkpoint", InklingAssetProbe.runtimeDirectoryName].contains {
            FileManager.default.fileExists(atPath: inklingAssets.appendingPathComponent($0).path)
        }
        let speechMarked = environment.map { Self.kind($0.appendingPathComponent(Self.speechMarker)) != nil } ?? false
        let speechRecorded = Self.kind(support.appendingPathComponent(Self.speechRecord)) == .file

        switch unit {
        case .inkling:
            if let inkling {
                if holdingLock {
                    let path = inkling.appendingPathComponent(".install-lock").path
                    lock = open(path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
                    guard lock >= 0 else { throw ModelRemovalError.unsafePath(path) }
                    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                        close(lock)
                        throw ModelRemovalError.busy
                    }
                }
                // The folder itself and the lock stay, so a concurrent installer cannot get past the lock.
                for name in Self.inklingFolders {
                    let url = inkling.appendingPathComponent(name)
                    if Self.kind(url) != nil { add(url) }
                }
            }
            // Only an environment Remove Speech kept for Inkling goes with Inkling. One with no such record
            // is Speech's (an install that was cancelled, or failed, resumes from it), and so is one a
            // speech download has started in since.
            if let environment, !speechMarked, !speechRecorded,
               Self.kind(environment.appendingPathComponent(Self.keptForInklingRecord)) == .file {
                removesEnvironment = true
                add(environment)
            }
        case .speechStack:
            // The list first: with no readable list nothing is removed, here or anywhere.
            let downloads = try SpeechModelDownloads.load(speechModelList).filter { part == nil || $0.id == part }
            // The marker goes first: from then on the app says "not installed", whatever else can be deleted.
            if let environment, speechMarked { add(environment.appendingPathComponent(Self.speechMarker)) }
            let managedRoot = environment.flatMap { Self.realPath($0) }
            // The shared cache only where this app installed Speech. A cache inside the environment is the app's own.
            let installedHere = voiceEnvironment != nil && (speechMarked || speechRecorded)
            if let hub = Self.realPath(hubCache), Self.kind(URL(fileURLWithPath: hub)) == .directory {
                let root = URL(fileURLWithPath: hub, isDirectory: true)
                let shared = managedRoot.map { !(hub + "/").hasPrefix($0 + "/") } ?? true
                let locks = root.appendingPathComponent(".locks", isDirectory: true)
                var folders: [URL] = [], repositories: [URL] = []
                for download in downloads where installedHere || !shared {
                    // Exactly the repository's own folder, and its lock folder: a real directory directly
                    // inside the cache. A symlink there is someone's arrangement and is left in place.
                    for (parent, parentIsReal) in [(root, true), (locks, Self.kind(locks) == .directory)] where parentIsReal {
                        let url = parent.appendingPathComponent(download.cacheFolderName, isDirectory: true)
                        switch Self.kind(url) {
                        case .directory where Self.realPath(url) == parent.path + "/" + download.cacheFolderName:
                            folders.append(url)
                            if parent == root { repositories.append(url) }
                        case nil: break
                        default: skipped.append(url)
                        }
                    }
                }
                // The large files first, then the repositories that name them: a file that will not go
                // keeps its repository, so Remove can find it again.
                if measuring {
                    for blob in Self.blobsOnly(repositories, link: hub) { add(blob, shared: shared, blob: true) }
                    cache = (hub, repositories)
                }
                for url in folders { add(url, shared: shared) }
                // A part that is not there: nothing to remove, and Speech is left as it is.
                if part != nil, folders.isEmpty { targets = [] }
            } else if part != nil {
                targets = []
            }
            if let environment, part == nil {
                if inklingInstalled {
                    // Inkling starts from this environment: it stays, and only the weights inside it go.
                    let managed = environment.appendingPathComponent(Self.managedModels)
                    if Self.kind(managed) != nil { add(managed) }
                    keptForInkling = environment.appendingPathComponent(Self.keptForInklingRecord)
                } else {
                    removesEnvironment = true
                    add(environment)
                }
            }
        }
        return ModelRemovalPlan(unit: unit, part: part, targets: targets, removesEnvironment: removesEnvironment, skipped: skipped,
                                measured: measuring, keptForInkling: keptForInkling, cache: cache, lock: lock)
    }

    // MARK: delete

    /// Deletes the plan's targets in order and goes on past one that cannot be deleted.
    func delete(_ plan: ModelRemovalPlan) -> ModelRemovalResult {
        var result = ModelRemovalResult()
        guard plan.measured else { return ModelRemovalResult(failed: plan.targets.map(\.url)) }
        var blobLeft = false
        // Before the marker goes: if a file will not go, the record is what lets Remove finish the job later.
        // A part's removal takes the marker and leaves the other parts: the record is what says they are the app's.
        if plan.unit == .speechStack, plan.targets.contains(where: \.shared) || (plan.part != nil && !plan.targets.isEmpty) {
            Self.noteSpeechDownload(support: support)
        }
        // The plan is older than the servers' stopping: another tool may have linked a new repository to a
        // shared file since. Each file's lock is taken (the one huggingface_hub links and collects under),
        // the cache is read again, and a file that is linked from elsewhere now, or cannot be vouched for, stays.
        let blobs = Set(plan.targets.filter(\.blob).map(\.url.path))
        var locks: [Int32] = []
        defer {
            for fd in locks {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        var free = Set<String>()
        if let cache = plan.cache, !blobs.isEmpty, Self.isSharedStore(cache.hub + "/blobs") {
            for path in blobs where Self.isStoreEntry(path, store: cache.hub + "/blobs") {
                guard let fd = Self.lockStoreEntry(path) else { continue }
                locks.append(fd)
                free.insert(path)
            }
            if let others = Self.storeLinks(inCache: cache.hub, outside: cache.repositories) { free.subtract(others) } else { free = [] }
        }
        for target in plan.targets {
            guard let kind = Self.kind(target.url) else { continue }  // gone with a folder deleted before it
            // Not a failure: the file is someone else's now, or nobody can say, and the repositories still go.
            if target.blob && !free.contains(target.url.path) { continue }
            // A shared file that would not go: the repositories that link to it stay, so Remove can find it again.
            if (target.blob && kind != .file) || (blobLeft && target.shared && !target.blob) {
                result.failed.append(target.url)
                continue
            }
            do {
                // removeItem unlinks a symlink and never follows one, at the target or inside it.
                try FileManager.default.removeItem(at: target.url)
                result.freedBytes += target.bytes
                if target.blob {
                    // Its list of references goes with it, as huggingface_hub's own collector does it. The lock
                    // file stays, as it does there: unlinked, two tools could each hold "the" lock for this file.
                    let refs = URL(fileURLWithPath: target.url.path + ".refs")
                    if Self.kind(refs) == .file { try? FileManager.default.removeItem(at: refs) }
                    rmdir(target.url.deletingLastPathComponent().path)  // only if nothing is left in it
                }
            } catch {
                result.failed.append(target.url)
                if target.blob { blobLeft = true }
            }
        }
        if plan.unit == .speechStack {
            let record = support.appendingPathComponent(Self.speechRecord)
            if plan.part == nil, result.failed.isEmpty, Self.kind(record) == .file { try? FileManager.default.removeItem(at: record) }
            if let kept = plan.keptForInkling, Self.kind(kept.deletingLastPathComponent()) == .directory {
                let fd = open(kept.path, O_CREAT | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
                if fd >= 0 { close(fd) }
            }
        }
        return result
    }

    /// Whether anything of `unit` is on disk that this may remove. Cheap: no measuring, no lock.
    func hasAnything(of unit: ModelInstallUnit, part: String? = nil) -> Bool {
        (try? plan(unit, part: part, holdingLock: false, measuring: false).targets.isEmpty) == false
    }

    // MARK: paths

    private enum Kind { case directory, file, symlink }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    /// What is at `url` itself, without following a symlink; nil when nothing is.
    private static func kind(_ url: URL) -> Kind? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        switch st.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .directory
        default: return .file
        }
    }

    private static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The cache's shared files that only `repositories` use. A newer huggingface_hub keeps large files once,
    /// in the cache's own blobs folder, and each repository links to them; deleting the repository alone frees
    /// almost nothing. A file goes when a listed repository links to it and nothing else in the cache does.
    /// `hub` is the cache's real path. Only what huggingface_hub itself calls a store entry is returned, and
    /// nothing at all when any other part of the cache cannot be read: a file is left behind rather than
    /// taken from a repository that could not be asked.
    private static func blobsOnly(_ repositories: [URL], link hub: String) -> [URL] {
        let store = hub + "/blobs"
        guard !repositories.isEmpty, isSharedStore(store) else { return [] }
        var only = Set<String>()
        for repository in repositories {
            // A listed repository that cannot be read through only names fewer files.
            only.formUnion(storeLinks(from: repository, store: store).found.filter { isStoreEntry($0, store: store) })
        }
        guard !only.isEmpty, let others = storeLinks(inCache: hub, outside: repositories) else { return [] }
        return only.subtracting(others).sorted().map { URL(fileURLWithPath: $0) }
    }

    /// The store huggingface_hub made and marked: a real folder with its marker, in the layout this code knows.
    private static func isSharedStore(_ store: String) -> Bool {
        let marker = URL(fileURLWithPath: store + "/.huggingface-shared-blobs")
        guard kind(URL(fileURLWithPath: store)) == .directory, kind(marker) == .file else { return false }
        return (try? Data(contentsOf: marker)) == Data("1\n".utf8)
    }

    /// `<two hex>/<64 hex>` directly inside the store, a regular file: the marker, a list of references, a
    /// lock or anything a stranger filed there is not one.
    private static func isStoreEntry(_ path: String, store: String) -> Bool {
        guard path.hasPrefix(store + "/") else { return false }
        let parts = path.dropFirst(store.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].utf8.count == 64, parts[1].hasPrefix(parts[0]), parts[0].utf8.count == 2,
              parts[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        return kind(URL(fileURLWithPath: path)) == .file
    }

    /// The lock huggingface_hub holds while it links a repository to a store file or collects one: flock on
    /// `<file>.lock`, made if absent as it makes it. nil when someone holds it or it is not a plain file.
    private static func lockStoreEntry(_ path: String) -> Int32? {
        let fd = open(path + ".lock", O_WRONLY | O_CREAT | O_NOFOLLOW, mode_t(0o666))
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        fchmod(fd, 0o666)  // other users of a shared cache take the same lock
        return fd
    }

    /// The real paths inside `store` that the symlinks under `folder` lead to. `complete` is false when part
    /// of the folder could not be read, so there may be more.
    private static func storeLinks(from folder: URL, store: String) -> (found: Set<String>, complete: Bool) {
        var found = Set<String>(), complete = access(folder.path, R_OK | X_OK) == 0
        // The enumerator lists a symlink and does not descend through it.
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [],
                                                         errorHandler: { _, _ in complete = false; return true })
        else { return (found, false) }
        for case let file as URL in files where kind(file) == .symlink {
            if let real = realPath(file) {
                if real.hasPrefix(store + "/") { found.insert(real) }
            } else if ![ENOENT, ENOTDIR, ELOOP].contains(errno) {
                complete = false  // a link that leads nowhere links to nothing; any other failure might hide one
            }
        }
        return (found, complete)
    }

    /// Every store file something in the cache other than `repositories` links to, a repository reached
    /// through a link included. nil: some of the cache could not be read, so nobody can say.
    private static func storeLinks(inCache hub: String, outside repositories: [URL]) -> Set<String>? {
        let store = hub + "/blobs", going = Set(repositories.map(\.path))
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: hub) else { return nil }
        var out = Set<String>()
        for name in names where name != "blobs" {
            let entry = URL(fileURLWithPath: hub + "/" + name)
            guard !going.contains(entry.path), let entryKind = kind(entry), entryKind != .file else { continue }
            guard let real = realPath(entry) else {
                if [ENOENT, ENOTDIR, ELOOP].contains(errno) { continue }
                return nil
            }
            guard kind(URL(fileURLWithPath: real)) == .directory else { continue }
            let links = storeLinks(from: URL(fileURLWithPath: real, isDirectory: true), store: store)
            guard links.complete else { return nil }
            out.formUnion(links.found)
        }
        return out
    }

    /// A folder of the app's own: inside the app's support folder, a real directory, with no symlink
    /// between the support folder and it. What leads to the support folder may be a symlink (a home
    /// folder on another disk). nil when absent; a path outside the support folder is refused either way.
    private func ownFolder(_ url: URL) throws -> URL? {
        let folder = url.standardizedFileURL, base = support.standardizedFileURL
        guard (folder.path + "/").hasPrefix(base.path + "/"), folder.path != base.path else {
            throw ModelRemovalError.unsafePath(folder.path)
        }
        var steps = [folder]
        var parent = folder.deletingLastPathComponent()
        while parent.path.count > base.path.count {
            steps.append(parent)
            parent = parent.deletingLastPathComponent()
        }
        if Self.kind(folder) == nil { return nil }
        for step in steps where Self.kind(step) != .directory { throw ModelRemovalError.unsafePath(step.path) }
        return folder
    }

    /// The bytes deleting `url` frees: its regular files, each inode once across the whole plan. Symlinks
    /// are not followed: only the link goes.
    private static func measure(_ url: URL, seen: inout Set<FileIdentity>) -> Int64 {
        func size(_ path: String) -> Int64 {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  seen.insert(FileIdentity(device: st.st_dev, inode: st.st_ino)).inserted else { return 0 }
            return Int64(st.st_size)
        }
        guard kind(url) == .directory else { return size(url.path) }
        var total: Int64 = 0
        // The enumerator lists a symlink and does not descend through it.
        if let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: []) {
            for case let file as URL in files { total += size(file.path) }
        }
        return total
    }
}

/// What removing a model does, in order. HostModel implements it; the order is tested with a fake.
protocol ModelRemovalSteps {
    /// check and measure; throws when nothing may be removed
    func plan(_ unit: ModelInstallUnit) throws -> ModelRemovalPlan
    /// stop the servers and conversations that use the model
    func stopUsers(of unit: ModelInstallUnit)
    func delete(_ plan: ModelRemovalPlan) -> ModelRemovalResult
    /// make the app's state say what is on disk now
    func settle(_ unit: ModelInstallUnit, result: ModelRemovalResult)
}

enum ModelRemoval {
    enum Outcome: Equatable {
        /// nothing was stopped and nothing was deleted
        case refused(ModelRemovalError)
        case removed(freedBytes: Int64)
        /// what used the model was stopped, and some files are still there
        case partial(freedBytes: Int64)
    }

    /// Check first; only then stop what uses the model; then delete; then settle. The plan, and with it
    /// the installer's lock, lives until the delete is done.
    static func run(_ unit: ModelInstallUnit, installBusy: Bool, steps: ModelRemovalSteps) -> Outcome {
        guard !installBusy else { return .refused(.busy) }
        let plan: ModelRemovalPlan
        do {
            plan = try steps.plan(unit)
        } catch {
            return .refused(error as? ModelRemovalError ?? .unsafePath(String(describing: error)))
        }
        steps.stopUsers(of: unit)
        let result = steps.delete(plan)
        steps.settle(unit, result: result)
        return result.failed.isEmpty ? .removed(freedBytes: result.freedBytes) : .partial(freedBytes: result.freedBytes)
    }
}

/// Whether Remove is offered. HostModel supplies the values; the rule is here so a host test holds it.
enum ModelRemovalGate {
    struct State: Equatable {
        /// a made-up Models page (a fixture): nothing on it is real
        var fixture = false
        /// an Inkling folder is being imported
        var importing = false
        /// a speech download a phone asked for is running
        var downloading = false
        /// the installer has something active or queued
        var installerBusy = false
        /// the voice environment is the one in the app's support folder, not a developer checkout's
        var ownsEnvironment = true
    }

    /// An install, import or download is running: removal waits for it.
    static func installBusy(_ state: State) -> Bool { state.importing || state.downloading || state.installerBusy }

    /// `hasAnything` looks at the disk, and is asked only when nothing else rules the removal out.
    static func canRemove(_ unit: ModelInstallUnit?, state: State, hasAnything: (ModelInstallUnit) -> Bool) -> Bool {
        guard let unit, !state.fixture, !installBusy(state) else { return false }
        // A developer checkout's environment is not Settings' to delete, and Speech is nothing without one.
        if unit == .speechStack, !state.ownsEnvironment { return false }
        return hasAnything(unit)
    }
}

/// One thing a removal stops before any file is deleted.
enum ModelRemovalStop: String, Equatable, Sendable {
    /// an app Inkling is writing: ended as a stopped build, so nothing stays "building"
    case build
    /// the conversation: the voice server and its backend
    case voice
    /// the local builder's worker
    case builder
    /// Inkling as the model phone apps ask
    case appAnswers
    /// the Inkling server: a phone's place among its users, or (in the host's list) the Mac's own
    case inklingServer
    /// the host's: local setup is marked paused, so the next launch downloads nothing by itself
    case pauseLocalSetup
    /// the host's: every phone's own stops, as `phone` lists them
    case phones
    /// the host's: the Mac's own loading of the speech models, then the process that holds them, shared by
    /// every phone
    case speechDaemon
}

/// What each removal stops, and in what order. AgentModel and HostModel carry the list out and decide
/// nothing themselves.
enum ModelRemovalStops {
    enum Backend: Equatable, Sendable { case local, chatGPT, bro }

    struct Phone: Equatable, Sendable {
        var backend: Backend
        /// an app is being built with Inkling right now
        var buildingWithInkling = false
        /// app builds and phone apps' questions go to ChatGPT, not Inkling
        var chatGPTBuilds = false
    }

    /// Inkling starts only beside Speech on the local backend, so there Remove Speech stops it too:
    /// it must not go on showing Ready and answering while the app says it will not start.
    static func phone(_ unit: ModelInstallUnit, _ phone: Phone) -> [ModelRemovalStop] {
        // Inkling runs without the speech weights: only removing Inkling stops it.
        let inklingStops = unit == .inkling
        var out: [ModelRemovalStop] = []
        // First, while the voice server still runs and can be told the build is over.
        if inklingStops && phone.buildingWithInkling { out.append(.build) }
        if phone.backend == .local || (unit == .speechStack && phone.backend == .chatGPT) { out.append(.voice) }
        if inklingStops {
            out.append(.builder)
            if !phone.chatGPTBuilds { out.append(.appAnswers) }
            out.append(.inklingServer)
        }
        return out
    }

    /// The Mac itself keeps the Inkling server and the speech models running, phone or no phone, so it stops its
    /// own after the phones' and before anything is deleted. Removing Speech stops Inkling too: the app says
    /// Inkling does not run without Speech.
    static func host(_ unit: ModelInstallUnit) -> [ModelRemovalStop] {
        unit == .speechStack ? [.pauseLocalSetup, .phones, .speechDaemon]
                             : [.pauseLocalSetup, .phones, .inklingServer]
    }
}

/// What the owner reads before and after a removal. No paths.
enum ModelRemovalCopy {
    struct Facts: Equatable {
        /// an app is being built with Inkling right now, and this removal stops it
        var buildInProgress = false
        /// for Speech: Inkling is installed, and stays
        var inklingInstalled = false
        /// for Speech: every phone's voice is OpenAI's, which carries on without it
        var voiceCarriesOn = false
    }

    static func name(_ unit: ModelInstallUnit) -> String { unit == .inkling ? "Inkling" : "Speech" }

    private static func size(_ bytes: Int64) -> String? { bytes > 0 ? ModelRemovalCopy.bytes(bytes) : nil }

    /// "3.9 GB", "17 GB", "420 MB": the same figures the Disk column shows.
    static func bytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 10 { return "\(Int(gb.rounded())) GB" }
        if gb >= 1 {
            let tenths = (gb * 10).rounded() / 10
            return tenths == tenths.rounded() ? "\(Int(tenths)) GB" : String(format: "%.1f GB", tenths)
        }
        let mb = Double(bytes) / 1_000_000
        return mb >= 1 ? "\(Int(mb.rounded())) MB" : "\(max(1, Int((Double(bytes) / 1_000).rounded()))) KB"
    }

    /// Three short sentences: what goes and the space it frees, what stops, and that it can come back.
    /// Only what is true is said: chat in text through ChatGPT needs no local model and carries on.
    static func confirmation(unit: ModelInstallUnit, plan: ModelRemovalPlan?, facts: Facts) -> String {
        let freed = plan.flatMap { size($0.bytes) }
        let first = "This removes \(name(unit))" + (freed.map { " and frees \($0)." } ?? " from this Mac.")
        let stops: String
        switch unit {
        case .speechStack:
            // Inkling starts only beside Speech (MacLocalModels.startAnswer).
            let voice = facts.voiceCarriesOn ? "Local voice will not run" : "Violet will not hear you or speak"
            stops = voice + "."
        case .inkling:
            stops = facts.buildInProgress ? "Local chat stops, and so does the app being built now."
                : "Local chat and local app builds stop."
        }
        return [first, stops, "You can install it again."].joined(separator: " ")
    }

    /// One part of Speech (Silero VAD, …), in at most three short sentences: what goes and the space it
    /// frees, that Speech stops until it is installed again, and Inkling with it where Inkling is installed.
    static func partConfirmation(name: String, plan: ModelRemovalPlan?, facts: Facts) -> String {
        let freed = plan.flatMap { size($0.bytes) }
        var out = ["This removes \(name)" + (freed.map { " and frees \($0)." } ?? " from this Mac."), speechStops]
        // Inkling starts only beside Speech (MacLocalModels.startAnswer).
        return out.joined(separator: " ")
    }

    static let speechStops = "Speech stops until you install it again."
    /// how the line after a part's removal ends; it is taken down once Speech is installed again
    static let installSpeechAgain = "Install Speech to use it again."

    static func partResult(name: String, outcome: ModelRemoval.Outcome) -> String {
        switch outcome {
        case .refused(let error):
            return error.errorDescription ?? "Nothing was removed."
        case .removed(let freed):
            return (["\(name) removed."] + (size(freed).map { ["\($0) freed."] } ?? []) + [installSpeechAgain]).joined(separator: " ")
        case .partial:
            return "Speech was stopped, but some of \(name)'s files could not be removed. Try Remove again."
        }
    }

    /// how the line after a removal begins
    static func removed(_ unit: ModelInstallUnit) -> String { "\(name(unit)) removed." }

    static func result(unit: ModelInstallUnit, outcome: ModelRemoval.Outcome) -> String {
        switch outcome {
        case .refused(let error):
            return error.errorDescription ?? "Nothing was removed."
        case .removed(let freed):
            return ([removed(unit)] + (size(freed).map { ["\($0) freed."] } ?? []) + ["You can install it again."]).joined(separator: " ")
        case .partial:
            return "\(name(unit)) was stopped, but some of its files could not be removed. Try Remove again."
        }
    }

    /// Remove is not offered, and something asked for it anyway.
    static let notNow = "This model cannot be removed while an installation is running."
}

// MARK: - Public Contract Types

/// Speech is installed when its environment's marker is there AND each of the speech repositories in
/// speech_models.json has a snapshot in the Hugging Face cache the speech process reads (shared weights can be
/// deleted under a marker). An unreadable list leaves the marker alone to decide.
enum SpeechInstalled {
    static func hubCache(environment folder: URL, env: [String: String] = ProcessInfo.processInfo.environment,
                         home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let merged = env.merging(AgentIsolation.speechCache(folder)) { _, new in new }
        if let hub = merged["HF_HUB_CACHE"], !hub.isEmpty { return URL(fileURLWithPath: hub, isDirectory: true) }
        if let hfHome = merged["HF_HOME"], !hfHome.isEmpty {
            return URL(fileURLWithPath: hfHome, isDirectory: true).appendingPathComponent("hub", isDirectory: true)
        }
        return home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    static func weightsCached(list: URL, hub: URL) -> Bool {
        guard let downloads = try? SpeechModelDownloads.load(list) else { return true }
        let fm = FileManager.default
        return downloads.allSatisfy { download in
            let snapshots = hub.appendingPathComponent(download.cacheFolderName).appendingPathComponent("snapshots")
            return ((try? fm.contentsOfDirectory(atPath: snapshots.path)) ?? []).contains { !$0.hasPrefix(".") }
        }
    }

    static func here(environment folder: URL?, repo: URL, env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let folder, FileManager.default.fileExists(atPath: folder.appendingPathComponent(ModelAssetRemover.speechMarker).path)
        else { return false }
        return weightsCached(list: SpeechModelDownloads.listFile(repo: repo), hub: hubCache(environment: folder, env: env))
    }

    /// A load that found no cached snapshot: the marker goes, so Settings offers Install again.
    static func forgetIfWeightsMissing(environment folder: URL?, loadError: String) {
        guard let folder, loadError.contains("cached snapshot") || loadError.contains("HF_HUB_OFFLINE") else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(ModelAssetRemover.speechMarker))
    }
}

/// Inkling is installed when its weights and the Python environment it starts from are both here. Weights alone
/// (shared from another profile) make an Inkling install that only adds the environment.
enum InklingInstalled {
    static func counts(weights: Bool, environment: Bool) -> Bool { weights && environment }
}

enum ModelInstallUnit: String, CaseIterable, Codable, Sendable {
    case speechStack
    case inkling

    var modelIDs: [String] {
        switch self {
        case .inkling:
            return ["inkling-llm"]
        case .speechStack:
            return ["voice-vad", "voice-asr-stream", "voice-asr-final", "voice-turn", "voice-tts"]
        }
    }

    var displayName: String {
        switch self {
        case .inkling:
            return "Inkling 2 Mini"
        case .speechStack:
            return "Local voice models"
        }
    }

    static func unit(for modelID: String) -> ModelInstallUnit? {
        switch modelID {
        case "inkling-llm", "local-builder":
            return .inkling
        case "voice-vad", "voice-asr-stream", "voice-asr-final", "voice-turn", "voice-tts":
            return .speechStack
        default:
            return nil
        }
    }
}

enum ModelInstallPhase: Equatable, Codable, Sendable {
    case idle
    case queued
    case preparing
    case downloading
    case verifying
    case installing
    case readyToStart
    case readyToUse
    case cancelling
    case cancelled
    case failed(String)

    var isActive: Bool {
        switch self {
        case .queued, .preparing, .downloading, .verifying, .installing, .cancelling:
            return true
        case .idle, .readyToStart, .readyToUse, .cancelled, .failed:
            return false
        }
    }

    var isTerminalReady: Bool {
        switch self {
        case .readyToStart, .readyToUse:
            return true
        default:
            return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "Not installed"
        case .queued: return "Queued"
        case .preparing: return "Preparing"
        case .downloading: return "Downloading"
        case .verifying: return "Verifying"
        case .installing: return "Installing"
        case .readyToStart: return "Ready to start"
        case .readyToUse: return "Ready to use"
        case .cancelling: return "Cancelling"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        }
    }

    var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}

struct ModelInstallProgress: Equatable, Codable, Sendable {
    var downloadedBytes: Int64?
    var totalBytes: Int64?
    var bytesPerSecond: Double?
    var currentItem: String?
    var completedItems: Int?
    var totalItems: Int?

    /// Non-nil only when both downloadedBytes and totalBytes (> 0) are measured.
    /// A nil fraction signals honest indeterminate progress.
    var fraction: Double? {
        guard let downloadedBytes, let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    var percent: Int? {
        fraction.map { Int(($0 * 100.0).rounded()) }
    }

    var formattedBytes: String? {
        if let downloadedBytes, let totalBytes, totalBytes > 0 {
            let clamped = min(max(0, downloadedBytes), totalBytes)
            let doneStr = ByteCountFormatter.string(fromByteCount: clamped, countStyle: .file)
            let totalStr = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(doneStr) of \(totalStr)"
        }
        if let downloadedBytes, downloadedBytes > 0 {
            return ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)
        }
        return nil
    }

    var formattedSpeed: String? {
        guard let bytesPerSecond, bytesPerSecond >= 1024 else { return nil }
        let rate = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond.rounded()), countStyle: .file)
        return "\(rate)/s"
    }
}

struct ModelInstallState: Equatable, Sendable {
    let modelID: String
    var phase: ModelInstallPhase
    var progress: ModelInstallProgress?
    var detail: String?
    var errorMessage: String?
    var hasResumableData: Bool
    var canCancel: Bool
    var canResume: Bool
    var canRetry: Bool

    init(
        modelID: String,
        phase: ModelInstallPhase = .idle,
        progress: ModelInstallProgress? = nil,
        detail: String? = nil,
        errorMessage: String? = nil,
        hasResumableData: Bool = false,
        canCancel: Bool = false,
        canResume: Bool = false,
        canRetry: Bool = false
    ) {
        self.modelID = modelID
        self.phase = phase
        self.progress = progress
        self.detail = detail
        self.errorMessage = errorMessage
        self.hasResumableData = hasResumableData
        self.canCancel = canCancel
        self.canResume = canResume
        self.canRetry = canRetry
    }
}

struct ModelGroupInstallState: Equatable, Sendable {
    var phase: ModelInstallPhase = .idle
    var activeModelID: String? = nil
    var activeModelName: String? = nil
    var completedCount: Int = 0
    var totalCount: Int = 6
    var progress: ModelInstallProgress? = nil
    var detail: String? = nil
    var errorMessage: String? = nil
    var canCancel: Bool = false
    var canResume: Bool = false
    var canRetry: Bool = false
}

struct InstallAllScope: Equatable, Sendable {
    static let localVoiceRequiredIDs: [String] = [
        "inkling-llm",
        "voice-vad",
        "voice-asr-stream",
        "voice-asr-final",
        "voice-turn",
        "voice-tts",
    ]

    static let optionalExcludedNames: [String] = ["Locomo Music"]

    var requiredModelIDs: [String] = InstallAllScope.localVoiceRequiredIDs
    var missingModelIDs: [String] = []
    var missingModelNames: [String] = []
    var includesInkling: Bool = false
    var includesSpeechStack: Bool = false
    var buttonTitle: String = "Install All"
    var scopeSubtitle: String = ""
    var excludedOptionalNames: [String] = InstallAllScope.optionalExcludedNames
    var isInstalling: Bool = false
    var canInstall: Bool = false
    var canCancel: Bool = false
    var canResume: Bool = false
}

struct ModelInstallAnnouncement: Equatable, Sendable {
    let id: UUID
    let message: String
    let phase: ModelInstallPhase

    init(id: UUID = UUID(), message: String, phase: ModelInstallPhase) {
        self.id = id
        self.message = message
        self.phase = phase
    }
}

struct ModelInstallSnapshot: Equatable, Sendable {
    var byModelID: [String: ModelInstallState] = [:]
    var localVoiceGroup = ModelGroupInstallState()
    var installAllScope = InstallAllScope()
    var activeUnit: ModelInstallUnit? = nil
    var queuedUnits: [ModelInstallUnit] = []
    var lastAnnouncement: ModelInstallAnnouncement? = nil

    func state(for modelID: String) -> ModelInstallState? {
        byModelID[modelID]
    }
}

// MARK: - Runtime Inputs & Display Metadata

struct ModelInstallRuntimeState: Equatable, Sendable {
    var inklingInstalled: Bool = false
    var inklingReady: Bool = false
    var inklingStarting: Bool = false
    var speechInstalled: Bool = false
    var speechReady: Bool = false
    var speechStarting: Bool = false
    var speechEnabled: Bool = true
    var modelSetupEnabled: Bool = true
    var voiceBackendIsBro: Bool = false
    var inklingHasPartialDownload: Bool = false
    var speechHasPartialDownload: Bool = false
}

enum ModelInstallCatalog {
    // Decimal bytes. Progress reported by installers takes precedence over estimates.
    static let estimatedInklingBytes: Int64 = 17_335_000_000
    static let estimatedSpeechBytes: Int64 = 3_900_000_000
    /// The shared Python environment Speech and Inkling both start from: part of Speech's figure above.
    static let estimatedEnvironmentBytes: Int64 = 600_000_000
    /// Speech's weights alone, without the environment.
    static let estimatedSpeechWeightsBytes: Int64 = estimatedSpeechBytes - estimatedEnvironmentBytes
    /// the two together, from the same bytes, so a total never disagrees with its parts
    static let downloadSize = String(format: "%.1f GB", Double(estimatedInklingBytes + estimatedSpeechBytes) / 1_000_000_000)

    static let displayNames: [String: String] = [
        "inkling-llm": "Inkling 2 Mini",
        "voice-vad": "Silero VAD",
        "voice-asr-stream": "Nemotron Streaming ASR",
        "voice-asr-final": "Parakeet TDT 0.6B v3",
        "voice-turn": "Smart-Turn v3",
        "voice-tts": "Phonon 31M TTS",
        "local-builder": "Local App Builder",
        "locomo-music": "Locomo Music",
    ]

    static func displayName(for modelID: String) -> String {
        displayNames[modelID] ?? modelID
    }
}

// MARK: - Structured Progress Payload & Error Classification

struct InstallerProgressPayload: Decodable, Equatable, Sendable {
    var phase: String?
    var title: String?
    var detail: String?
    var modelId: String?
    var bytes: Int64?
    var downloadedBytes: Int64?
    var totalBytes: Int64?
    var bytesPerSecond: Double?
    var currentFile: String?
    var completedFiles: Int?
    var totalFiles: Int?
    var completedItems: Int?
    var totalItems: Int?
    var step: Int?
    var stages: Int?
    var resumable: Bool?
    var error: String?
    var errorCode: String?

    var effectiveDownloadedBytes: Int64? {
        downloadedBytes ?? bytes
    }

    var effectiveCompletedItems: Int? {
        completedItems ?? completedFiles
    }

    var effectiveTotalItems: Int? {
        totalItems ?? totalFiles
    }
}

enum ModelInstallErrorClassifier {
    static func classify(
        unit: ModelInstallUnit,
        payload: InstallerProgressPayload?,
        exitCode: Int32,
        logTail: String?
    ) -> (message: String, resumable: Bool) {
        let resumable = payload?.resumable ?? (unit == .inkling)
        if unit == .speechStack && payload?.errorCode?.lowercased() == "missing_tool" {
            return (SpeechSetupPython.unavailableMessage, false)
        }
        if let msg = payload?.error?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            return (msg, resumable)
        }
        if let code = payload?.errorCode?.lowercased() {
            switch code {
            case "offline":
                return ("Unable to reach the download server. Check your internet connection and retry.", resumable)
            case "disk_full":
                return ("Not enough free disk space to finish installing \(unit.displayName). Free up space and retry.", resumable)
            case "http_error":
                return ("The download server returned an error while fetching \(unit.displayName). Retry in a moment.", resumable)
            case "checksum":
                return ("A downloaded file failed verification. Retry to download it again.", resumable)
            case "incomplete_dir":
                return ("An incomplete \(unit.displayName) folder is already present. Remove it and retry.", false)
            case "locked":
                return ("Another installation for \(unit.displayName) is already running.", resumable)
            case "cancelled":
                return ("Installation was cancelled.", resumable)
            default:
                break
            }
        }
        let lower = (logTail ?? "").lowercased()
        if lower.contains("no space left on device") || lower.contains("enospc") || lower.contains("not enough free space") {
            return ("Not enough free disk space to install \(unit.displayName). Free up space and retry.", resumable)
        }
        if lower.contains("could not resolve host")
            || lower.contains("failed to connect")
            || lower.contains("nodename nor servname")
            || lower.contains("connection reset")
            || lower.contains("timed out")
            || lower.contains("offline") {
            return ("Unable to reach the download server. Check your internet connection and retry.", resumable)
        }
        if lower.contains("checksum") || lower.contains("verification failed") {
            return ("A downloaded file failed verification. Retry to download it again.", resumable)
        }
        if lower.contains("python 3.12 not found") || lower.contains("python3.12: command not found") {
            return (SpeechSetupPython.unavailableMessage, false)
        }
        if lower.contains("401") || lower.contains("403") || lower.contains("404") || lower.contains("500") || lower.contains("502") || lower.contains("503") {
            return ("The download server returned an error while fetching \(unit.displayName). Retry in a moment.", resumable)
        }
        if exitCode == 130 || exitCode == 143 {
            return ("Installation was cancelled.", resumable)
        }
        return ("Couldn’t finish installing \(unit.displayName). Check your connection and retry.", resumable)
    }
}

// MARK: - Injectable Executor Protocol & Events

protocol ModelInstallCancelToken: AnyObject, Sendable {
    func cancel()
}

struct ModelInstallEvent: Equatable, Sendable {
    var phase: ModelInstallPhase
    var targetModelID: String?
    var completedModelIDs: Set<String>
    var progress: ModelInstallProgress?
    var detail: String?
    var hasResumableData: Bool

    init(
        phase: ModelInstallPhase,
        targetModelID: String? = nil,
        completedModelIDs: Set<String> = [],
        progress: ModelInstallProgress? = nil,
        detail: String? = nil,
        hasResumableData: Bool = false
    ) {
        self.phase = phase
        self.targetModelID = targetModelID
        self.completedModelIDs = completedModelIDs
        self.progress = progress
        self.detail = detail
        self.hasResumableData = hasResumableData
    }
}

enum ModelInstallOutcome: Equatable, Sendable {
    case completed
    case cancelled(resumable: Bool)
    case failed(message: String, resumable: Bool)
}

protocol ModelInstallExecutor: Sendable {
    func start(
        unit: ModelInstallUnit,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
        onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void
    ) -> any ModelInstallCancelToken

    func verifyInstalled(unit: ModelInstallUnit) -> Bool
    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool
}

// Shared by the installer coordinator and the legacy voice setup entry point.
// A distributed app carries its interpreter. Only checkout builds search host tools.
enum SpeechSetupPython {
    static let unavailableMessage = "The speech installer is missing a component. Update Violet and try again."

    static func executable(
        repo: URL,
        support: URL,
        bundleURL: URL = Bundle.main.bundleURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        for key in ["VOICE_PYTHON", "ROSE_PYTHON"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        let fm = FileManager.default
        let development = fm.fileExists(atPath: repo.appendingPathComponent(".git").path)
            || bundleURL.pathExtension != "app"
        if let value = environment["VIOLET_TOOLCHAIN_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            let root = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
            for name in ["python-speech", "python3.12"] {
                let path = root.appendingPathComponent("bin/" + name).path
                if fm.isExecutableFile(atPath: path) { return path }
            }
        }
        var roots = [bundleURL.appendingPathComponent("Contents/Helpers/toolchain"),
                     support.appendingPathComponent("toolchain/active")]
        if development { roots.append(repo.appendingPathComponent("build/toolchain/staged")) }
        for root in roots {
            // The speech helper permits loading the signed app's native ML packages.
            // General build Python keeps its stricter signing configuration.
            for name in development ? ["python-speech", "python3.12"] : ["python-speech"] {
                let path = root.appendingPathComponent("bin/" + name).path
                if fm.isExecutableFile(atPath: path) { return path }
            }
        }
        guard development else { return nil }
        var candidates = [repo.appendingPathComponent("build/sel4/venv/bin/python3.12").path]
        candidates += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/python3.12" }
        candidates += ["/opt/homebrew/bin/python3.12", "/usr/local/bin/python3.12"]
        return candidates.first { $0.hasPrefix("/") && fm.isExecutableFile(atPath: $0) }
    }
}

// MARK: - Live Process Executor

final class LiveModelInstallExecutor: ModelInstallExecutor, @unchecked Sendable {
    struct Configuration: Sendable {
        let repo: URL
        let support: URL
        let voiceEnvironmentTarget: URL
        let inklingAssetsDirectory: URL
        let environment: [String: String]
        let pollIntervalSeconds: TimeInterval
        let bundleURL: URL

        init(
            repo: URL,
            support: URL,
            voiceEnvironmentTarget: URL,
            inklingAssetsDirectory: URL,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            pollIntervalSeconds: TimeInterval = 0.2,
            bundleURL: URL = Bundle.main.bundleURL
        ) {
            self.repo = repo
            self.support = support
            self.voiceEnvironmentTarget = voiceEnvironmentTarget
            self.inklingAssetsDirectory = inklingAssetsDirectory
            self.environment = environment
            self.pollIntervalSeconds = pollIntervalSeconds
            self.bundleURL = bundleURL
        }
    }

    private final class ProcessCancelToken: ModelInstallCancelToken, @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var process: Process?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func attach(_ proc: Process) {
            lock.lock()
            process = proc
            let shouldKill = cancelled
            lock.unlock()
            if shouldKill {
                terminate(proc)
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let proc = process
            lock.unlock()
            if let proc {
                terminate(proc)
            }
        }

        private func terminate(_ proc: Process) {
            guard proc.isRunning else { return }
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5) {
                if proc.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private let config: Configuration
    private static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    init(config: Configuration) {
        self.config = config
    }

    func verifyInstalled(unit: ModelInstallUnit) -> Bool {
        let fm = FileManager.default
        switch unit {
        case .inkling:
            let assets = config.inklingAssetsDirectory
            let runtime = assets.appendingPathComponent(InklingAssetProbe.runtimeDirectoryName, isDirectory: true)
            let adapterPath = config.environment["VIOLET_NANO_ADAPTER"]
                ?? runtime.appendingPathComponent("tools/inkling_adapter.py").path
            let binaryPath = config.environment["VIOLET_NANO_BINARY"]
                ?? runtime.appendingPathComponent("nano").path
            let checkpointPath = config.environment["VIOLET_INKLING_SNAPSHOT"]
                ?? assets.appendingPathComponent("checkpoint").path
            let checkpointURL = URL(fileURLWithPath: checkpointPath, isDirectory: true)
            let configOK = fm.isReadableFile(atPath: checkpointURL.appendingPathComponent("config.json").path)
            let runtimeOK = fm.isReadableFile(atPath: adapterPath) && fm.isExecutableFile(atPath: binaryPath)
            let environmentOK = fm.isExecutableFile(atPath: config.voiceEnvironmentTarget.appendingPathComponent("bin/python").path)
            return InklingInstalled.counts(weights: configOK && runtimeOK, environment: environmentOK)
        case .speechStack:
            let candidates = [
                config.voiceEnvironmentTarget,
                config.repo.appendingPathComponent("build/voice-env", isDirectory: true),
                config.support.appendingPathComponent("voice-env", isDirectory: true),
            ]
            for envDir in candidates {
                let pythonOK = fm.isExecutableFile(atPath: envDir.appendingPathComponent("bin/python").path)
                let markerOK = SpeechInstalled.here(environment: envDir, repo: config.repo, env: config.environment)
                if pythonOK && markerOK {
                    return true
                }
            }
            return false
        }
    }

    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool {
        let fm = FileManager.default
        switch unit {
        case .inkling:
            let stage = config.inklingAssetsDirectory.appendingPathComponent(".checkpoint-download", isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(at: stage, includingPropertiesForKeys: [.fileSizeKey]) else {
                return false
            }
            return items.contains { url in
                (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 0
            }
        case .speechStack:
            // HuggingFace cache preserves downloaded blobs automatically when interrupted.
            return fm.isExecutableFile(atPath: config.voiceEnvironmentTarget.appendingPathComponent("bin/python").path)
        }
    }

    func start(
        unit: ModelInstallUnit,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
        onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void
    ) -> any ModelInstallCancelToken {
        let token = ProcessCancelToken()
        let config = self.config
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let outcome = self.execute(unit: unit, config: config, token: token, onEvent: onEvent)
            onFinish(outcome)
        }
        return token
    }

    private func sanitizedEnvironment(overrides: [String: String]) -> [String: String] {
        var env = config.environment.filter { key, _ in
            !key.hasPrefix("CHARIOT_") && !key.hasPrefix("VIOLET_CHARIOT") && !key.hasPrefix("VIOLET_TRIAL_")
        }
        env["PATH"] = (Self.searchPaths + [env["PATH"] ?? ""]).joined(separator: ":")
        for (k, v) in overrides { env[k] = v }
        return env
    }

    private func execute(
        unit: ModelInstallUnit,
        config: Configuration,
        token: ProcessCancelToken,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void
    ) -> ModelInstallOutcome {
        let fm = FileManager.default
        try? fm.createDirectory(at: config.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let progressFile = config.support.appendingPathComponent("model-progress-\(unit.rawValue)-\(UUID().uuidString).json")
        let logFile = config.support.appendingPathComponent(unit == .inkling ? "inkling-install.log" : "model-setup.log")
        defer {
            try? fm.removeItem(at: progressFile)
            try? fm.removeItem(at: progressFile.appendingPathExtension("tmp"))
        }

        // The Python environment is its own step: Speech's setup makes it on the way to the weights,
        // and Inkling, which starts from it but needs no speech weights, makes it here first.
        if unit == .inkling, let failure = prepareEnvironment(config: config, token: token, progressFile: progressFile,
                                                              logFile: logFile, onEvent: onEvent) {
            return failure
        }

        let executablePath: String
        let arguments: [String]
        let overrides: [String: String]
        switch unit {
        case .inkling:
            let script = config.repo.appendingPathComponent("companion/mac/voice/install_inkling.py")
            let bundled = config.bundleURL.appendingPathComponent("Contents/Helpers/toolchain/bin/python3.12")
            if fm.isExecutableFile(atPath: bundled.path) {
                executablePath = bundled.path
            } else if config.bundleURL.pathExtension != "app" || fm.fileExists(atPath: config.repo.appendingPathComponent(".git").path) {
                executablePath = "/usr/bin/python3"
            } else {
                return .failed(message: "The Inkling installer is missing a component. Update Violet and try again.", resumable: false)
            }
            arguments = [script.path, config.inklingAssetsDirectory.path, "--progress-file", progressFile.path]
            overrides = ["VIOLET_INKLING_PROGRESS_PATH": progressFile.path, "PYTHONDONTWRITEBYTECODE": "1"]
        case .speechStack:
            guard let python = SpeechSetupPython.executable(repo: config.repo, support: config.support,
                bundleURL: config.bundleURL, environment: config.environment) else {
                return .failed(message: SpeechSetupPython.unavailableMessage, resumable: false)
            }
            let script = config.repo.appendingPathComponent("companion/mac/voice/setup.sh")
            // from here on the listed speech repositories in the shared cache are this app's to remove
            ModelAssetRemover.noteSpeechDownload(support: config.support)
            executablePath = "/bin/bash"
            arguments = [script.path]
            overrides = [
                "VIOLET_MODEL_PROGRESS_PATH": progressFile.path,
                "VOICE_ENV": config.voiceEnvironmentTarget.path,
                "VOICE_PYTHON": python,
            ]
        }

        let runResult = runProcess(
            executable: executablePath,
            arguments: arguments,
            logFile: logFile,
            append: false,
            environment: sanitizedEnvironment(overrides: overrides),
            progressFile: progressFile,
            unit: unit,
            token: token,
            onEvent: onEvent
        )

        let lastPayload = readPayload(from: progressFile)
        if token.isCancelled || lastPayload?.phase == "cancelled" || runResult.exitCode == 130 || runResult.exitCode == 143 {
            let resumable = lastPayload?.resumable ?? hasResumablePartialData(unit: unit)
            return .cancelled(resumable: resumable)
        }
        if runResult.exitCode == 0 {
            return .completed
        }
        let logTail = readLogTail(from: logFile)
        let classified = ModelInstallErrorClassifier.classify(
            unit: unit,
            payload: lastPayload,
            exitCode: runResult.exitCode,
            logTail: logTail
        )
        return .failed(message: classified.message, resumable: classified.resumable || hasResumablePartialData(unit: unit))
    }

    /// Makes or refreshes the shared Python environment without any speech weights. An environment made for
    /// Inkling alone carries the kept-for-Inkling record, so Remove Inkling takes it and Settings reads
    /// Speech as not installed; a later speech download makes it Speech's.
    private func prepareEnvironment(
        config: Configuration,
        token: ProcessCancelToken,
        progressFile: URL,
        logFile: URL,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void
    ) -> ModelInstallOutcome? {
        guard let python = SpeechSetupPython.executable(repo: config.repo, support: config.support,
            bundleURL: config.bundleURL, environment: config.environment) else {
            return .failed(message: SpeechSetupPython.unavailableMessage, resumable: false)
        }
        let env = config.voiceEnvironmentTarget
        let result = runProcess(
            executable: "/bin/bash",
            arguments: [config.repo.appendingPathComponent("companion/mac/voice/setup.sh").path],
            logFile: logFile,
            append: false,
            environment: sanitizedEnvironment(overrides: [
                "VIOLET_MODEL_PROGRESS_PATH": progressFile.path,
                "VOICE_ENV": env.path,
                "VOICE_PYTHON": python,
                "VIOLET_ENVIRONMENT_ONLY": "1",
            ]),
            progressFile: progressFile,
            unit: .inkling,
            token: token,
            onEvent: onEvent
        )
        if token.isCancelled || result.exitCode == 130 || result.exitCode == 143 {
            return .cancelled(resumable: hasResumablePartialData(unit: .inkling))
        }
        guard result.exitCode == 0 else {
            return .failed(message: "Violet Agent could not set up the local Python tools Inkling runs on. Try again.", resumable: false)
        }
        let fm = FileManager.default
        let speechOwns = fm.fileExists(atPath: env.appendingPathComponent(ModelAssetRemover.speechMarker).path)
            || fm.fileExists(atPath: config.support.appendingPathComponent(ModelAssetRemover.speechRecord).path)
        if !speechOwns {
            let fd = open(env.appendingPathComponent(ModelAssetRemover.keptForInklingRecord).path,
                          O_CREAT | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
            if fd >= 0 { close(fd) }
        }
        try? fm.removeItem(at: progressFile)
        return nil
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        logFile: URL,
        append: Bool,
        environment: [String: String],
        progressFile: URL?,
        unit: ModelInstallUnit,
        token: ProcessCancelToken,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void
    ) -> (exitCode: Int32, lastPayload: InstallerProgressPayload?) {
        do {
            if !append || !FileManager.default.fileExists(atPath: logFile.path) {
                try Data().write(to: logFile)
            }
            let output = try FileHandle(forWritingTo: logFile)
            defer { try? output.close() }
            if append { try output.seekToEnd() }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = output

            let doneSemaphore = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in doneSemaphore.signal() }
            try process.run()
            token.attach(process)

            var lastPayload: InstallerProgressPayload?
            var completedSpeechIDs: Set<String> = []
            var lastActiveSpeechID: String?

            while doneSemaphore.wait(timeout: .now() + config.pollIntervalSeconds) == .timedOut {
                if let progressFile, let payload = readPayload(from: progressFile), payload != lastPayload {
                    lastPayload = payload
                    if let event = translatePayload(
                        payload,
                        unit: unit,
                        completedSpeechIDs: &completedSpeechIDs,
                        lastActiveSpeechID: &lastActiveSpeechID
                    ) {
                        onEvent(event)
                    }
                }
            }
            if let progressFile, let payload = readPayload(from: progressFile), payload != lastPayload {
                lastPayload = payload
                if let event = translatePayload(
                    payload,
                    unit: unit,
                    completedSpeechIDs: &completedSpeechIDs,
                    lastActiveSpeechID: &lastActiveSpeechID
                ) {
                    onEvent(event)
                }
            }
            return (process.terminationStatus, lastPayload)
        } catch {
            return (1, nil)
        }
    }

    private func translatePayload(
        _ payload: InstallerProgressPayload,
        unit: ModelInstallUnit,
        completedSpeechIDs: inout Set<String>,
        lastActiveSpeechID: inout String?
    ) -> ModelInstallEvent? {
        let phase: ModelInstallPhase
        switch payload.phase?.lowercased() {
        case "preparing": phase = .preparing
        case "downloading": phase = .downloading
        case "verifying": phase = .verifying
        case "installing": phase = .installing
        case "cancelling": phase = .cancelling
        case "cancelled": phase = .cancelled
        case "failed":
            phase = .failed(payload.error ?? payload.detail ?? "Installation failed.")
        case "completed":
            phase = .verifying
        default:
            phase = .downloading
        }

        let targetID: String?
        if unit == .inkling {
            targetID = "inkling-llm"
        } else {
            let inferred = payload.modelId ?? inferSpeechModelID(from: payload.title)
            if let prev = lastActiveSpeechID, let inferred, prev != inferred {
                completedSpeechIDs.insert(prev)
            }
            if let inferred { lastActiveSpeechID = inferred }
            targetID = inferred
        }

        let hasAnyProgress = payload.effectiveDownloadedBytes != nil
            || payload.totalBytes != nil
            || payload.currentFile != nil
            || payload.effectiveTotalItems != nil
        let progress: ModelInstallProgress? = hasAnyProgress
            ? ModelInstallProgress(
                downloadedBytes: payload.effectiveDownloadedBytes,
                totalBytes: payload.totalBytes,
                bytesPerSecond: payload.bytesPerSecond,
                currentItem: payload.currentFile ?? payload.title,
                completedItems: payload.effectiveCompletedItems,
                totalItems: payload.effectiveTotalItems
            )
            : nil

        return ModelInstallEvent(
            phase: phase,
            targetModelID: targetID,
            completedModelIDs: completedSpeechIDs,
            progress: progress,
            detail: payload.detail ?? payload.title,
            hasResumableData: payload.resumable ?? (unit == .inkling)
        )
    }

    private func inferSpeechModelID(from title: String?) -> String? {
        guard let lower = title?.lowercased(), !lower.isEmpty else { return nil }
        if lower.contains("speech detection") || lower.contains("silero") || lower.contains("vad") { return "voice-vad" }
        if lower.contains("conversation timing") || lower.contains("smart-turn") || lower.contains("turn") { return "voice-turn" }
        if lower.contains("speech recognition") || lower.contains("nemotron") { return "voice-asr-stream" }
        if lower.contains("transcription") || lower.contains("parakeet") { return "voice-asr-final" }
        if lower.contains("voice") || lower.contains("phonon") || lower.contains("tts") { return "voice-tts" }
        return nil
    }

    private func readPayload(from url: URL) -> InstallerProgressPayload? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(InstallerProgressPayload.self, from: data)
    }

    private func readLogTail(from url: URL, maxBytes: Int = 4096) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let slice = data.count > maxBytes ? data.suffix(maxBytes) : data
        return String(data: slice, encoding: .utf8)
    }
}

// MARK: - Fixture Mode Support (Tests & Dev Preview)

enum ModelInstallFixtureMode: String, CaseIterable, Sendable {
    case idle
    case downloading
    case failed
    case resumable
    case cancelled
    case stopped
    case ready

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ModelInstallFixtureMode? {
        let raw = (env["VIOLET_MODELS_FIXTURE"] ?? env["VIOLET_MODELS_FIXTURE_MODE"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !raw.isEmpty else { return nil }
        return ModelInstallFixtureMode(rawValue: raw)
    }
}

final class FixtureModelInstallExecutor: ModelInstallExecutor, @unchecked Sendable {
    final class Token: ModelInstallCancelToken, @unchecked Sendable {
        var onCancel: (() -> Void)?
        private(set) var cancelled = false
        func cancel() {
            cancelled = true
            onCancel?()
        }
    }

    var installedUnits: Set<ModelInstallUnit>
    var resumableUnits: Set<ModelInstallUnit>
    var failUnits: [ModelInstallUnit: String]
    var stepDelaySeconds: TimeInterval

    init(
        installedUnits: Set<ModelInstallUnit> = [],
        resumableUnits: Set<ModelInstallUnit> = [],
        failUnits: [ModelInstallUnit: String] = [:],
        stepDelaySeconds: TimeInterval = 0.25
    ) {
        self.installedUnits = installedUnits
        self.resumableUnits = resumableUnits
        self.failUnits = failUnits
        self.stepDelaySeconds = stepDelaySeconds
    }

    func verifyInstalled(unit: ModelInstallUnit) -> Bool {
        installedUnits.contains(unit)
    }

    func hasResumablePartialData(unit: ModelInstallUnit) -> Bool {
        resumableUnits.contains(unit)
    }

    func start(
        unit: ModelInstallUnit,
        onEvent: @escaping @Sendable (ModelInstallEvent) -> Void,
        onFinish: @escaping @Sendable (ModelInstallOutcome) -> Void
    ) -> any ModelInstallCancelToken {
        let token = Token()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let delay = self.stepDelaySeconds
            func waitStep() -> Bool {
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                return !token.cancelled
            }

            onEvent(ModelInstallEvent(phase: .preparing, detail: "Checking files and disk space…", hasResumableData: self.resumableUnits.contains(unit)))
            guard waitStep() else {
                self.resumableUnits.insert(unit)
                onFinish(.cancelled(resumable: true))
                return
            }

            let total: Int64 = unit == .inkling ? ModelInstallCatalog.estimatedInklingBytes : ModelInstallCatalog.estimatedSpeechBytes
            let startBytes: Int64 = self.resumableUnits.contains(unit) ? total / 3 : 0
            let targetID = unit == .inkling ? "inkling-llm" : "voice-asr-final"
            for frac in [0.35, 0.72, 1.0] {
                let bytes = max(startBytes, Int64(Double(total) * frac))
                onEvent(ModelInstallEvent(
                    phase: .downloading,
                    targetModelID: targetID,
                    progress: ModelInstallProgress(
                        downloadedBytes: bytes,
                        totalBytes: total,
                        bytesPerSecond: 68_000_000,
                        currentItem: unit == .inkling ? "model-00001-of-00004.safetensors" : "parakeet-tdt-0.6b-v3",
                        completedItems: frac >= 1.0 ? 4 : 2,
                        totalItems: 4
                    ),
                    detail: "Downloading \(unit.displayName)…",
                    hasResumableData: true
                ))
                guard waitStep() else {
                    self.resumableUnits.insert(unit)
                    onFinish(.cancelled(resumable: true))
                    return
                }
                if let failure = self.failUnits[unit] {
                    self.resumableUnits.insert(unit)
                    onFinish(.failed(message: failure, resumable: true))
                    return
                }
            }

            onEvent(ModelInstallEvent(
                phase: .verifying,
                targetModelID: targetID,
                progress: ModelInstallProgress(downloadedBytes: total, totalBytes: total),
                detail: "Verifying checksums…",
                hasResumableData: true
            ))
            guard waitStep() else {
                self.resumableUnits.insert(unit)
                onFinish(.cancelled(resumable: true))
                return
            }

            onEvent(ModelInstallEvent(
                phase: .installing,
                targetModelID: targetID,
                progress: ModelInstallProgress(downloadedBytes: total, totalBytes: total),
                detail: "Finalizing installation…",
                hasResumableData: false
            ))
            guard waitStep() else {
                onFinish(.cancelled(resumable: false))
                return
            }

            self.installedUnits.insert(unit)
            self.resumableUnits.remove(unit)
            onFinish(.completed)
        }
        return token
    }
}

// MARK: - Pure-Foundation Installer State Machine

final class ModelInstallCoordinator {
    private struct UnitState {
        var phase: ModelInstallPhase = .idle
        var targetModelID: String? = nil
        var completedModelIDs: Set<String> = []
        var progress: ModelInstallProgress? = nil
        var detail: String? = nil
        var errorMessage: String? = nil
        var hasResumableData: Bool = false
    }

    private let executor: any ModelInstallExecutor
    private let dispatchToMain: (@escaping () -> Void) -> Void
    private var runtime = ModelInstallRuntimeState()
    private var units: [ModelInstallUnit: UnitState] = [
        .speechStack: UnitState(),
        .inkling: UnitState(),
    ]
    private var activeUnit: ModelInstallUnit? = nil
    private var queuedUnits: [ModelInstallUnit] = []
    private var activeToken: (any ModelInstallCancelToken)? = nil
    private var activeRunID: UUID? = nil
    private var lastAnnouncement: ModelInstallAnnouncement? = nil
    private var lastAnnouncedPhaseByUnit: [ModelInstallUnit: String] = [:]

    private(set) var snapshot = ModelInstallSnapshot()
    var onChange: ((ModelInstallSnapshot) -> Void)?
    var onUnitInstalled: ((ModelInstallUnit) -> Void)?

    init(
        executor: any ModelInstallExecutor,
        dispatchToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() }
            else { DispatchQueue.main.async(execute: block) }
        }
    ) {
        self.executor = executor
        self.dispatchToMain = dispatchToMain
        rebuildSnapshot()
    }

    /// An install is running, queued or being cancelled: nothing may be removed under it.
    var isBusy: Bool { activeUnit != nil || !queuedUnits.isEmpty }

    /// A removal ended. The unit's state starts over from what is on disk now: after a full removal
    /// it is not installed and can be installed again; after a partial one it is whatever is left.
    func unitRemoved(_ unit: ModelInstallUnit) {
        guard !isBusy else { return }
        let stillInstalled = executor.verifyInstalled(unit: unit)
        let partial = !stillInstalled && executor.hasResumablePartialData(unit: unit)
        switch unit {
        case .inkling:
            runtime.inklingInstalled = stillInstalled
            runtime.inklingReady = false
            runtime.inklingStarting = false
            runtime.inklingHasPartialDownload = partial
        case .speechStack:
            runtime.speechInstalled = stillInstalled
            runtime.speechReady = false
            runtime.speechStarting = false
            runtime.speechHasPartialDownload = false
        }
        units[unit] = UnitState(phase: stillInstalled ? .readyToStart : .idle,
                                hasResumableData: unit == .inkling && partial)
        rebuildSnapshot()
    }

    func applyFixture(_ mode: ModelInstallFixtureMode) {
        activeToken?.cancel()
        activeToken = nil
        activeRunID = nil
        activeUnit = nil
        queuedUnits = []
        lastAnnouncedPhaseByUnit = [:]

        switch mode {
        case .idle:
            runtime = ModelInstallRuntimeState(
                inklingInstalled: false,
                inklingReady: false,
                speechInstalled: false,
                speechReady: false
            )
            units[.inkling] = UnitState()
            units[.speechStack] = UnitState()
        case .downloading:
            runtime = ModelInstallRuntimeState(
                inklingInstalled: false,
                inklingReady: false,
                speechInstalled: false,
                speechReady: false,
                inklingHasPartialDownload: true
            )
            activeUnit = .inkling
            queuedUnits = [.speechStack]
            units[.inkling] = UnitState(
                phase: .downloading,
                targetModelID: "inkling-llm",
                progress: ModelInstallProgress(
                    downloadedBytes: 6_934_000_000,
                    totalBytes: ModelInstallCatalog.estimatedInklingBytes,
                    bytesPerSecond: 54_200_000,
                    currentItem: "model-00002-of-00004.safetensors",
                    completedItems: 1,
                    totalItems: 4
                ),
                detail: "Downloading model-00002-of-00004.safetensors (2 of 4)",
                hasResumableData: true
            )
            units[.speechStack] = UnitState(
                phase: .queued,
                detail: "Queued after Inkling 2 Mini"
            )
        case .failed:
            runtime = ModelInstallRuntimeState(
                inklingInstalled: false,
                inklingReady: false,
                speechInstalled: true,
                speechReady: false,
                inklingHasPartialDownload: true
            )
            units[.inkling] = UnitState(
                phase: .failed("Unable to reach the download server. Check your internet connection and retry."),
                progress: ModelInstallProgress(downloadedBytes: 4_100_000_000, totalBytes: ModelInstallCatalog.estimatedInklingBytes),
                detail: "Partial download preserved (4.1 GB of 17.3 GB).",
                errorMessage: "Unable to reach the download server. Check your internet connection and retry.",
                hasResumableData: true
            )
            units[.speechStack] = UnitState(phase: .readyToStart)
        case .resumable, .cancelled:
            runtime = ModelInstallRuntimeState(
                inklingInstalled: false,
                inklingReady: false,
                speechInstalled: true,
                speechReady: false,
                inklingHasPartialDownload: true
            )
            units[.inkling] = UnitState(
                phase: .cancelled,
                progress: ModelInstallProgress(downloadedBytes: 5_200_000_000, totalBytes: ModelInstallCatalog.estimatedInklingBytes),
                detail: "Download paused. Partial files were kept so you can resume.",
                hasResumableData: true
            )
            units[.speechStack] = UnitState(phase: .readyToStart)
        case .stopped:
            runtime = ModelInstallRuntimeState(
                inklingInstalled: true,
                inklingReady: false,
                speechInstalled: true,
                speechReady: false
            )
            units[.inkling] = UnitState(phase: .readyToStart)
            units[.speechStack] = UnitState(phase: .readyToStart)
        case .ready:
            runtime = ModelInstallRuntimeState(
                inklingInstalled: true,
                inklingReady: true,
                speechInstalled: true,
                speechReady: true
            )
            units[.inkling] = UnitState(phase: .readyToUse)
            units[.speechStack] = UnitState(phase: .readyToUse)
        }
        rebuildSnapshot()
    }

    func reconcileRuntime(_ newRuntime: ModelInstallRuntimeState) {
        runtime = newRuntime
        // Clear stale failed/cancelled states if the user imported or installed assets externally.
        if runtime.inklingInstalled && activeUnit != .inkling && !queuedUnits.contains(.inkling) {
            units[.inkling] = UnitState(phase: runtime.inklingReady ? .readyToUse : .readyToStart)
        } else if !runtime.inklingInstalled && units[.inkling]?.phase.isTerminalReady == true {
            units[.inkling] = UnitState(phase: .idle, hasResumableData: runtime.inklingHasPartialDownload)
        } else if !runtime.inklingInstalled && units[.inkling]?.phase == .idle {
            units[.inkling]?.hasResumableData = runtime.inklingHasPartialDownload || executor.hasResumablePartialData(unit: .inkling)
        }

        if runtime.speechInstalled && activeUnit != .speechStack && !queuedUnits.contains(.speechStack) {
            units[.speechStack] = UnitState(phase: runtime.speechReady ? .readyToUse : .readyToStart)
        } else if !runtime.speechInstalled && units[.speechStack]?.phase.isTerminalReady == true {
            units[.speechStack] = UnitState(phase: .idle, hasResumableData: runtime.speechHasPartialDownload)
        }

        rebuildSnapshot()
    }

    func install(modelID: String) {
        guard let unit = ModelInstallUnit.unit(for: modelID) else { return }
        enqueue(units: [unit])
    }

    func installAllLocalVoice() {
        guard runtime.modelSetupEnabled, !runtime.voiceBackendIsBro else { return }
        var toInstall: [ModelInstallUnit] = []
        if !runtime.speechInstalled {
            toInstall.append(.speechStack)
        }
        if !runtime.inklingInstalled {
            toInstall.append(.inkling)
        }
        guard !toInstall.isEmpty else { return }
        enqueue(units: toInstall)
    }

    func resume(modelID: String) {
        guard let unit = ModelInstallUnit.unit(for: modelID) else { return }
        enqueue(units: [unit])
    }

    func retry(modelID: String) {
        guard let unit = ModelInstallUnit.unit(for: modelID) else { return }
        enqueue(units: [unit])
    }

    func cancel(modelID: String? = nil) {
        if let modelID, let target = ModelInstallUnit.unit(for: modelID) {
            if activeUnit == target {
                if units[target]?.phase == .cancelling { return }
                units[target]?.phase = .cancelling
                units[target]?.detail = "Stopping \(target.displayName) download…"
                announce("Cancelling \(target.displayName) installation.", phase: .cancelling)
                rebuildSnapshot()
                activeToken?.cancel()
                return
            }
            if let idx = queuedUnits.firstIndex(of: target) {
                queuedUnits.remove(at: idx)
                let resumable = executor.hasResumablePartialData(unit: target)
                units[target] = UnitState(
                    phase: .cancelled,
                    detail: resumable ? "Cancelled. Partial files kept for resume." : "Cancelled.",
                    hasResumableData: resumable
                )
                announce("Cancelled queued \(target.displayName) installation.", phase: .cancelled)
                rebuildSnapshot()
            }
            return
        }

        // Cancel everything active + queued.
        let hadQueued = !queuedUnits.isEmpty
        for queued in queuedUnits {
            let resumable = executor.hasResumablePartialData(unit: queued)
            units[queued] = UnitState(
                phase: .cancelled,
                detail: resumable ? "Cancelled. Partial files kept for resume." : "Cancelled.",
                hasResumableData: resumable
            )
        }
        queuedUnits.removeAll()

        if let active = activeUnit {
            if units[active]?.phase != .cancelling {
                units[active]?.phase = .cancelling
                units[active]?.detail = "Stopping \(active.displayName) download…"
                announce("Cancelling model installation.", phase: .cancelling)
                rebuildSnapshot()
                activeToken?.cancel()
            } else if hadQueued {
                rebuildSnapshot()
            }
        } else if hadQueued {
            rebuildSnapshot()
        }
    }

    // MARK: - Internal Queue & Execution

    private func enqueue(units requested: [ModelInstallUnit]) {
        var addedAny = false
        for unit in requested {
            // Idempotent duplicate-click protection.
            if activeUnit == unit || queuedUnits.contains(unit) {
                continue
            }
            if isUnitAlreadyInstalled(unit) {
                continue
            }
            let resumable = (units[unit]?.hasResumableData ?? false) || executor.hasResumablePartialData(unit: unit)
            if activeUnit == nil {
                activeUnit = unit
                units[unit] = UnitState(
                    phase: .preparing,
                    targetModelID: unit.modelIDs.first,
                    detail: resumable ? "Resuming \(unit.displayName)…" : "Preparing \(unit.displayName)…",
                    hasResumableData: resumable
                )
                addedAny = true
            } else {
                queuedUnits.append(unit)
                units[unit] = UnitState(
                    phase: .queued,
                    detail: "Queued for installation",
                    hasResumableData: resumable
                )
                addedAny = true
            }
        }
        guard addedAny else { return }

        if let active = activeUnit, activeToken == nil {
            startActiveUnit(active)
        } else {
            rebuildSnapshot()
        }
    }

    private func isUnitAlreadyInstalled(_ unit: ModelInstallUnit) -> Bool {
        switch unit {
        case .inkling: return runtime.inklingInstalled
        case .speechStack: return runtime.speechInstalled
        }
    }

    private func startActiveUnit(_ unit: ModelInstallUnit) {
        let runID = UUID()
        activeRunID = runID
        lastAnnouncedPhaseByUnit[unit] = "preparing"
        announce("Preparing \(unit.displayName) installation.", phase: .preparing)
        rebuildSnapshot()

        activeToken = executor.start(
            unit: unit,
            onEvent: { [weak self] event in
                self?.dispatchToMain {
                    self?.handleEvent(event, for: unit, runID: runID)
                }
            },
            onFinish: { [weak self] outcome in
                self?.dispatchToMain {
                    self?.handleFinish(outcome, for: unit, runID: runID)
                }
            }
        )
    }

    private func handleEvent(_ event: ModelInstallEvent, for unit: ModelInstallUnit, runID: UUID) {
        guard activeUnit == unit, activeRunID == runID else { return }
        if units[unit]?.phase == .cancelling && event.phase != .cancelled {
            return
        }
        units[unit] = UnitState(
            phase: event.phase,
            targetModelID: event.targetModelID ?? units[unit]?.targetModelID,
            completedModelIDs: event.completedModelIDs,
            progress: event.progress ?? units[unit]?.progress,
            detail: event.detail ?? units[unit]?.detail,
            errorMessage: event.phase.failureReason,
            hasResumableData: event.hasResumableData
        )
        let phaseKey = event.phase.label
        if lastAnnouncedPhaseByUnit[unit] != phaseKey {
            lastAnnouncedPhaseByUnit[unit] = phaseKey
            switch event.phase {
            case .downloading:
                announce("Downloading \(unit.displayName).", phase: .downloading)
            case .verifying:
                announce("Verifying \(unit.displayName).", phase: .verifying)
            case .installing:
                announce("Installing \(unit.displayName).", phase: .installing)
            default:
                break
            }
        }
        rebuildSnapshot()
    }

    private func handleFinish(_ outcome: ModelInstallOutcome, for unit: ModelInstallUnit, runID: UUID) {
        guard activeUnit == unit, activeRunID == runID else { return }
        activeToken = nil
        activeRunID = nil
        activeUnit = nil
        lastAnnouncedPhaseByUnit.removeValue(forKey: unit)

        switch outcome {
        case .completed:
            // Never report readyToStart / readyToUse until actual requirements are verified met.
            let verified = executor.verifyInstalled(unit: unit)
            if verified {
                switch unit {
                case .inkling: runtime.inklingInstalled = true
                case .speechStack: runtime.speechInstalled = true
                }
                let readyPhase: ModelInstallPhase = {
                    switch unit {
                    case .inkling: return runtime.inklingReady ? .readyToUse : .readyToStart
                    case .speechStack: return runtime.speechReady ? .readyToUse : .readyToStart
                    }
                }()
                units[unit] = UnitState(
                    phase: readyPhase,
                    detail: readyPhase == .readyToUse ? "Ready to use." : "Installed and verified. Ready to start.",
                    hasResumableData: false
                )
                announce("\(unit.displayName) installed and ready.", phase: readyPhase)
                onUnitInstalled?(unit)
            } else {
                let reason = "\(unit.displayName) finished, but required model files could not be verified. Retry to reinstall."
                let resumable = executor.hasResumablePartialData(unit: unit)
                units[unit] = UnitState(
                    phase: .failed(reason),
                    detail: reason,
                    errorMessage: reason,
                    hasResumableData: resumable
                )
                announce("\(unit.displayName) verification failed.", phase: .failed(reason))
            }

        case .cancelled(let resumable):
            let hasPartial = resumable || executor.hasResumablePartialData(unit: unit)
            units[unit] = UnitState(
                phase: .cancelled,
                progress: units[unit]?.progress,
                detail: hasPartial ? "Download cancelled. Partial files kept so you can resume." : "Installation cancelled.",
                hasResumableData: hasPartial
            )
            announce("\(unit.displayName) installation cancelled.", phase: .cancelled)

        case .failed(let message, let resumable):
            let hasPartial = resumable || executor.hasResumablePartialData(unit: unit)
            units[unit] = UnitState(
                phase: .failed(message),
                progress: units[unit]?.progress,
                detail: message,
                errorMessage: message,
                hasResumableData: hasPartial
            )
            announce("\(unit.displayName) installation failed: \(message)", phase: .failed(message))
        }

        // Advance queue unless user cancelled.
        if case .cancelled = outcome {
            queuedUnits.removeAll()
        } else if let next = queuedUnits.first {
            queuedUnits.removeFirst()
            let resumable = (units[next]?.hasResumableData ?? false) || executor.hasResumablePartialData(unit: next)
            activeUnit = next
            units[next] = UnitState(
                phase: .preparing,
                targetModelID: next.modelIDs.first,
                detail: resumable ? "Resuming \(next.displayName)…" : "Preparing \(next.displayName)…",
                hasResumableData: resumable
            )
            startActiveUnit(next)
            return
        }

        rebuildSnapshot()
    }

    private func announce(_ message: String, phase: ModelInstallPhase) {
        lastAnnouncement = ModelInstallAnnouncement(message: message, phase: phase)
    }

    // MARK: - Snapshot Synthesis

    private func rebuildSnapshot() {
        var byModelID: [String: ModelInstallState] = [:]

        // 1. Inkling 2 Mini
        let inklingUnit = units[.inkling] ?? UnitState()
        let inklingState = buildInklingState(inklingUnit)
        byModelID["inkling-llm"] = inklingState

        // 2. Speech Stack (5 models)
        let speechUnit = units[.speechStack] ?? UnitState()
        for modelID in ModelInstallUnit.speechStack.modelIDs {
            byModelID[modelID] = buildSpeechModelState(modelID: modelID, unitState: speechUnit)
        }

        // 3. Aggregated Local Voice & Chat group state
        let group = buildLocalVoiceGroupState(byModelID: byModelID, inklingUnit: inklingUnit, speechUnit: speechUnit)

        // 4. Explicit Install All scope (excludes optional models like Locomo Music)
        let scope = buildInstallAllScope(byModelID: byModelID)

        let next = ModelInstallSnapshot(
            byModelID: byModelID,
            localVoiceGroup: group,
            installAllScope: scope,
            activeUnit: activeUnit,
            queuedUnits: queuedUnits,
            lastAnnouncement: lastAnnouncement
        )
        if next != snapshot {
            snapshot = next
            onChange?(next)
        }
    }

    private func buildInklingState(_ unit: UnitState) -> ModelInstallState {
        if activeUnit == .inkling || queuedUnits.contains(.inkling) {
            return ModelInstallState(
                modelID: "inkling-llm",
                phase: unit.phase,
                progress: unit.progress,
                detail: unit.detail,
                errorMessage: unit.errorMessage,
                hasResumableData: unit.hasResumableData,
                canCancel: unit.phase != .cancelling,
                canResume: false,
                canRetry: false
            )
        }
        if runtime.inklingInstalled {
            let phase: ModelInstallPhase = runtime.inklingReady ? .readyToUse : .readyToStart
            return ModelInstallState(
                modelID: "inkling-llm",
                phase: phase,
                detail: runtime.inklingReady ? "Running and ready to use" : (runtime.inklingStarting ? "Starting…" : "Installed · ready to start"),
                hasResumableData: false,
                canCancel: false,
                canResume: false,
                canRetry: false
            )
        }
        switch unit.phase {
        case .failed(let reason):
            return ModelInstallState(
                modelID: "inkling-llm",
                phase: .failed(reason),
                progress: unit.progress,
                detail: unit.detail ?? reason,
                errorMessage: reason,
                hasResumableData: unit.hasResumableData,
                canCancel: false,
                canResume: unit.hasResumableData,
                canRetry: true
            )
        case .cancelled:
            return ModelInstallState(
                modelID: "inkling-llm",
                phase: .cancelled,
                progress: unit.progress,
                detail: unit.detail ?? (unit.hasResumableData ? "Download paused. Resume to continue." : "Cancelled."),
                hasResumableData: unit.hasResumableData,
                canCancel: false,
                canResume: unit.hasResumableData,
                canRetry: !unit.hasResumableData
            )
        default:
            let hasPartial = unit.hasResumableData || runtime.inklingHasPartialDownload
            return ModelInstallState(
                modelID: "inkling-llm",
                phase: .idle,
                progress: unit.progress,
                detail: hasPartial ? "Partial download found · resume to finish" : "Not installed (~17.3 GB download)",
                hasResumableData: hasPartial,
                canCancel: false,
                canResume: hasPartial,
                canRetry: false
            )
        }
    }

    private func buildSpeechModelState(modelID: String, unitState: UnitState) -> ModelInstallState {
        if activeUnit == .speechStack {
            if unitState.phase == .cancelling {
                return ModelInstallState(
                    modelID: modelID,
                    phase: .cancelling,
                    detail: "Stopping download…",
                    hasResumableData: unitState.hasResumableData,
                    canCancel: false
                )
            }
            if unitState.phase == .preparing || unitState.phase == .installing || unitState.phase == .verifying {
                return ModelInstallState(
                    modelID: modelID,
                    phase: unitState.phase,
                    progress: unitState.progress,
                    detail: unitState.detail,
                    hasResumableData: unitState.hasResumableData,
                    canCancel: true
                )
            }
            if unitState.targetModelID == modelID {
                return ModelInstallState(
                    modelID: modelID,
                    phase: unitState.phase,
                    progress: unitState.progress,
                    detail: unitState.detail,
                    hasResumableData: unitState.hasResumableData,
                    canCancel: true
                )
            }
            if unitState.completedModelIDs.contains(modelID) {
                // Downloaded, but stack isn't verified ready until all 5 models + marker complete.
                return ModelInstallState(
                    modelID: modelID,
                    phase: .verifying,
                    detail: "Downloaded · waiting for voice stack verification",
                    hasResumableData: true,
                    canCancel: true
                )
            }
            return ModelInstallState(
                modelID: modelID,
                phase: .queued,
                detail: "Queued in voice stack",
                hasResumableData: unitState.hasResumableData,
                canCancel: true
            )
        }

        if queuedUnits.contains(.speechStack) {
            return ModelInstallState(
                modelID: modelID,
                phase: .queued,
                detail: "Queued for installation",
                hasResumableData: unitState.hasResumableData,
                canCancel: true
            )
        }

        if runtime.speechInstalled {
            let phase: ModelInstallPhase = runtime.speechReady ? .readyToUse : .readyToStart
            return ModelInstallState(
                modelID: modelID,
                phase: phase,
                detail: runtime.speechReady ? "Loaded and ready to use" : (runtime.speechStarting ? "Starting…" : "Installed · ready to start")
            )
        }

        switch unitState.phase {
        case .failed(let reason):
            return ModelInstallState(
                modelID: modelID,
                phase: .failed(reason),
                detail: reason,
                errorMessage: reason,
                hasResumableData: unitState.hasResumableData,
                canResume: unitState.hasResumableData,
                canRetry: true
            )
        case .cancelled:
            return ModelInstallState(
                modelID: modelID,
                phase: .cancelled,
                detail: unitState.detail ?? "Download cancelled.",
                hasResumableData: unitState.hasResumableData,
                canResume: unitState.hasResumableData,
                canRetry: !unitState.hasResumableData
            )
        default:
            return ModelInstallState(
                modelID: modelID,
                phase: .idle,
                detail: "Not installed",
                hasResumableData: unitState.hasResumableData,
                canResume: unitState.hasResumableData
            )
        }
    }

    private func buildLocalVoiceGroupState(
        byModelID: [String: ModelInstallState],
        inklingUnit: UnitState,
        speechUnit: UnitState
    ) -> ModelGroupInstallState {
        let requiredIDs = InstallAllScope.localVoiceRequiredIDs
        let states = requiredIDs.compactMap { byModelID[$0] }
        let readyCount = states.filter { $0.phase.isTerminalReady }.count
        let readyToUseCount = states.filter { $0.phase == .readyToUse }.count

        if let active = activeUnit {
            let unitState = active == .inkling ? inklingUnit : speechUnit
            let activeID = unitState.targetModelID ?? active.modelIDs.first
            let activeName = activeID.map(ModelInstallCatalog.displayName(for:))
            return ModelGroupInstallState(
                phase: unitState.phase,
                activeModelID: activeID,
                activeModelName: activeName,
                completedCount: readyCount,
                totalCount: requiredIDs.count,
                progress: unitState.progress,
                detail: unitState.detail ?? "\(unitState.phase.label) \(activeName ?? active.displayName)…",
                errorMessage: nil,
                canCancel: unitState.phase != .cancelling,
                canResume: false,
                canRetry: false
            )
        }

        if let failed = states.first(where: { $0.phase.failureReason != nil && $0.canResume })
            ?? states.first(where: { $0.phase.failureReason != nil }) {
            let anyResumable = states.contains { $0.canResume }
            return ModelGroupInstallState(
                phase: failed.phase,
                activeModelID: failed.modelID,
                activeModelName: ModelInstallCatalog.displayName(for: failed.modelID),
                completedCount: readyCount,
                totalCount: requiredIDs.count,
                progress: failed.progress,
                detail: failed.errorMessage ?? failed.detail,
                errorMessage: failed.errorMessage,
                canCancel: false,
                canResume: anyResumable,
                canRetry: true
            )
        }

        if let cancelled = states.first(where: { $0.phase == .cancelled && $0.canResume })
            ?? states.first(where: { $0.phase == .cancelled }) {
            let anyResumable = states.contains { $0.canResume }
            return ModelGroupInstallState(
                phase: .cancelled,
                activeModelID: cancelled.modelID,
                activeModelName: ModelInstallCatalog.displayName(for: cancelled.modelID),
                completedCount: readyCount,
                totalCount: requiredIDs.count,
                progress: cancelled.progress,
                detail: cancelled.detail,
                errorMessage: nil,
                canCancel: false,
                canResume: anyResumable,
                canRetry: !anyResumable && states.contains { $0.canRetry }
            )
        }

        if readyToUseCount == requiredIDs.count {
            return ModelGroupInstallState(
                phase: .readyToUse,
                completedCount: readyCount,
                totalCount: requiredIDs.count,
                detail: "All \(requiredIDs.count) local voice models ready to use"
            )
        }

        if readyCount == requiredIDs.count {
            return ModelGroupInstallState(
                phase: .readyToStart,
                completedCount: readyCount,
                totalCount: requiredIDs.count,
                detail: "All \(requiredIDs.count) local voice models installed · ready to start"
            )
        }

        let resumable = states.contains { $0.hasResumableData }
        return ModelGroupInstallState(
            phase: .idle,
            completedCount: readyCount,
            totalCount: requiredIDs.count,
            detail: "\(readyCount) of \(requiredIDs.count) installed",
            canResume: resumable
        )
    }

    private func buildInstallAllScope(byModelID: [String: ModelInstallState]) -> InstallAllScope {
        let requiredIDs = InstallAllScope.localVoiceRequiredIDs
        let missingIDs = requiredIDs.filter { id in
            guard let state = byModelID[id] else { return true }
            return !state.phase.isTerminalReady
        }
        let missingNames = missingIDs.map(ModelInstallCatalog.displayName(for:))
        let includesInkling = missingIDs.contains("inkling-llm")
        let speechMissingCount = ModelInstallUnit.speechStack.modelIDs.filter { missingIDs.contains($0) }.count
        let includesSpeech = speechMissingCount > 0
        let isInstalling = activeUnit != nil || !queuedUnits.isEmpty
        let canResume = !isInstalling && missingIDs.contains { byModelID[$0]?.hasResumableData == true }

        let buttonTitle: String
        let scopeSubtitle: String
        if missingIDs.isEmpty {
            buttonTitle = "Installed"
            scopeSubtitle = "All \(requiredIDs.count) required Local Voice and Chat models are installed."
        } else if includesInkling && includesSpeech {
            buttonTitle = canResume ? "Resume All (\(missingIDs.count))" : "Install All (\(missingIDs.count))"
            scopeSubtitle = "Installs Inkling 2 Mini and \(speechMissingCount) speech models (~\(ModelInstallCatalog.downloadSize))."
        } else if includesSpeech {
            buttonTitle = canResume ? "Resume Voice Models (\(speechMissingCount))" : "Install All (\(speechMissingCount))"
            scopeSubtitle = "Installs \(speechMissingCount) speech models (VAD, ASR, Smart-Turn, TTS). Inkling 2 Mini is installed; optional plugins stay separate."
        } else {
            buttonTitle = canResume ? "Resume Inkling" : "Install Inkling"
            scopeSubtitle = "Installs Inkling 2 Mini (~17.3 GB). Speech models are installed."
        }

        return InstallAllScope(
            requiredModelIDs: requiredIDs,
            missingModelIDs: missingIDs,
            missingModelNames: missingNames,
            includesInkling: includesInkling,
            includesSpeechStack: includesSpeech,
            buttonTitle: buttonTitle,
            scopeSubtitle: scopeSubtitle,
            excludedOptionalNames: InstallAllScope.optionalExcludedNames,
            isInstalling: isInstalling,
            canInstall: !missingIDs.isEmpty && !isInstalling && runtime.modelSetupEnabled && !runtime.voiceBackendIsBro,
            canCancel: isInstalling && activeUnit.map { units[$0]?.phase != .cancelling } ?? true,
            canResume: canResume
        )
    }
}
