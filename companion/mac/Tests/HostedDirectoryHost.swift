import Foundation
final class CatalogHTTP: URLProtocol {
    static var status = 200
    static var bytes = Data()
    static var length: Int? = nil
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        precondition(request.url == HostedDirectory.endpoint)
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        let headers = Self.length.map { ["Content-Length": String($0)] } ?? [:]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!,statusCode:Self.status,httpVersion:nil,headerFields:headers)!,
                           cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Self.bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogHTTP.self]
        return URLSession(configuration:config,delegate:HostedDirectory.Transport(),delegateQueue:nil)
    }
}
@main struct HostedDirectoryHost {
    static let now = Date()
    static func item(_ repo: String = "maker/moonlander", privateRepo: Bool = false,
                     download: String = "https://github.com/maker/moonlander/releases/download/v1/moonlander-violet-aarch64.elf") -> [String: Any] {
        ["full_name":repo, "name":"moonlander", "owner":["login":"maker"], "private":privateRepo,
         "topics":["violetos"], "description":"A game",
         "releases":[["draft":false,"prerelease":false,"published_at":"2026-12-20T00:00:00Z",
                      "assets":[["name":"moonlander-violet-aarch64.elf","size":1000,"browser_download_url":download]]]]]
    }
    static func catalog(_ items: [[String:Any]], date: Date = now, version: Int = 1) -> Data {
        try! JSONSerialization.data(withJSONObject:["version":version,"generatedAt":ISO8601DateFormatter().string(from:date),"items":items])
    }
    static func rejects(_ data: Data) {
        do { _ = try HostedDirectory.parse(data, now:now); preconditionFailure("bad catalog accepted") } catch {}
    }
    @MainActor static func main() async throws {
        let good = catalog([item()])
        CatalogHTTP.bytes = good
        let downloaded = try await HostedDirectory.request(session:CatalogHTTP.session())
        precondition(downloaded == good)
        for status in [404,429,503] {
            CatalogHTTP.status = status
            do { _ = try await HostedDirectory.request(session:CatalogHTTP.session()); preconditionFailure() } catch {}
        }
        CatalogHTTP.status = 200
        CatalogHTTP.length = HostedDirectory.maximumBytes + 1
        do { _ = try await HostedDirectory.request(session:CatalogHTTP.session()); preconditionFailure() } catch {}
        CatalogHTTP.length = nil
        CatalogHTTP.bytes = Data(repeating:0x20,count:HostedDirectory.maximumBytes+1)
        do { _ = try await HostedDirectory.request(session:CatalogHTTP.session()); preconditionFailure() } catch {}

        let apps = try HostedDirectory.parse(good, now:now).apps
        precondition(apps.count == 1 && apps[0].package == "moonlander")
        precondition(apps[0].release?.url.absoluteString.contains("/maker/moonlander/releases/download/") == true)
        precondition((try! HostedDirectory.parse(catalog([item(privateRepo:true),item()]),now:now).apps.count) == 1)
        var missingPublic = item(); missingPublic.removeValue(forKey:"private")
        rejects(catalog([missingPublic]))
        var missingTopic = item();missingTopic["topics"]=[]
        precondition((try! HostedDirectory.parse(catalog([missingTopic]),now:now).apps.isEmpty))
        var sourceOnly = item();sourceOnly["releases"]=[]
        precondition((try! HostedDirectory.parse(catalog([sourceOnly]),now:now).apps.isEmpty))
        for bad in ["https://evil.example/app", "https://github.com/other/repo/releases/download/v1/moonlander-violet-aarch64.elf",
                    "http://github.com/maker/moonlander/releases/download/v1/moonlander-violet-aarch64.elf"] {
            precondition((try! HostedDirectory.parse(catalog([item(download:bad)]),now:now).apps.isEmpty))
        }
        rejects(catalog([[:]]));rejects(Data("bad".utf8));rejects(catalog([item()], version:2))
        rejects(catalog([item()], date:now.addingTimeInterval(301)))
        let old = catalog([item()], date:now.addingTimeInterval(-86401))
        rejects(old)
        precondition((try! HostedDirectory.parse(old,now:now,allowOld:true).apps.count) == 1)
        rejects(Data(repeating:0x20,count:HostedDirectory.maximumBytes+1))
        rejects(catalog(Array(repeating:item(),count:1001)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let bundle = root.appendingPathComponent("snapshot.json")
        try old.write(to:bundle)
        var calls=0;var direct=0;var reply=good
        let cache=root.appendingPathComponent("app-directory.json")
        let store=AppDirectoryStore(cache:cache,fetch:{direct += 1;throw AppDirectory.Malformed()},
                                    fetchReleases:{_ in preconditionFailure("unexpected Github")},
                                    hosted:{calls += 1;return reply},bundled:bundle)
        precondition(store.apps.count == 1, "bundle gives first-run listing")
        await store.refresh(now:now)
        precondition(calls == 1 && direct == 0 && store.apps.count == 1 && store.status == .idle)
        reply=Data("bad".utf8)
        await store.refresh(force:true,now:now.addingTimeInterval(20))
        precondition(calls == 1,"rate-limit explicit retries")
        await store.refresh(now:now.addingTimeInterval(61))
        precondition(calls == 2 && store.apps == apps)
        guard case .failed = store.status else {preconditionFailure()}
        reply = old
        await store.refresh(now:now.addingTimeInterval(122))
        precondition(calls == 3 && store.apps == apps, "stale remote metadata keeps known releases")
        // Relaunch offline restores downloaded releases and never falls back to per-repo GitHub calls.
        let restarted=AppDirectoryStore(cache:cache,hosted:{throw URLError(.notConnectedToInternet)},bundled:nil)
        precondition(restarted.apps == apps)
        await restarted.refresh(now:now)
        precondition(restarted.apps == apps)
        let firstOffline=AppDirectoryStore(cache:nil,hosted:{throw URLError(.badServerResponse)},bundled:bundle)
        precondition(firstOffline.apps == apps)
        await firstOffline.refresh(now:now);precondition(firstOffline.apps == apps)
        let curated=DirectorySelection(entries:[.init(title:"Other",package:"other",kind:.tools)])
        try JSONEncoder().encode(curated).write(to:root.appendingPathComponent("catalog-selection.json"))
        let selected=AppDirectoryStore(cache:cache,hosted:{good},bundled:bundle)
        await selected.refresh(now:now)
        precondition(selected.apps.isEmpty,"hosted results respect curated selection")
        try FileManager.default.removeItem(at: root.appendingPathComponent("catalog-selection.json"))
        let removed = AppDirectoryStore(cache:cache,hosted:{catalog([])},bundled:bundle)
        await removed.refresh(now:now)
        precondition(removed.apps.isEmpty)
        let emptyOffline = AppDirectoryStore(cache:cache,hosted:{throw URLError(.notConnectedToInternet)},bundled:bundle)
        precondition(emptyOffline.apps.isEmpty,"old bundle must not resurrect removed listings")
        let bundled = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("VioletAgent/catalog-snapshot.json")
        let production=try HostedDirectory.parse(Data(contentsOf:bundled),allowOld:true)
        precondition(!production.apps.isEmpty)
        print("Hosted catalog validation, freshness, retry pacing, offline/relaunch, curated filtering and production snapshot passed")
    }
}
