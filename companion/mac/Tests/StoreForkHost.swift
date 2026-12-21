// swiftc VioletAgent/GitHubApps.swift Tests/StoreForkHost.swift -o /tmp/store-fork-test
import Foundation

@main
struct StoreForkHost {
    static func main() throws {
        let repo = "test/app", pin = String(repeating: "a", count: 40)
        precondition((try? StoreFork.github(nil, ["user"])) == nil)
        var posts = 0, account = "owner", visibility = "public"
        let api: StoreFork.API = { args in
            switch args.first {
            case "user": return ["login": account]
            case "repos/test/app": return ["full_name": repo, "visibility": visibility, "topics": ["violetos"]]
            case "repos/test/app/commits/" + pin: return ["sha": pin]
            case "--method":
                precondition(args == ["--method","POST","repos/test/app/forks","-f","name=app-violet"])
                posts += 1
                return ["fork": true, "visibility": "public", "full_name": "owner/app-violet"]
            default: throw URLError(.badURL)
            }
        }
        let review = try StoreFork.review(repo: repo, commit: pin, api: api)
        precondition(posts == 0 && review.destination == "app-violet")
        account = "someone-else"
        precondition((try? review.create(api: api)) == nil && posts == 0)
        account = "owner"
        visibility = "private"
        precondition((try? review.create(api: api)) == nil && posts == 0)
        visibility = "public"
        try review.create(api: api)
        precondition(posts == 1)
        print("Fork review, cancellation, account and visibility changes, and confirmed POST passed")
    }
}
