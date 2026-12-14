// Independent tests for handset send identity, persistence and storage failures.
import Foundation

@main
enum HandsetTextQueueAdversarialHost {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("handset-queue-adversarial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try testIdentityAndIsolation(root)
        try testRestartBoundaries(root)
        try testMissionPassesWaitingChat(root)
        try testDates(root)
        try check(HandsetTextQueue.replyError(text: "half", interrupted: true) != nil, "partial answer cannot suppress interruption")
        try check(HandsetTextQueue.replyError(text: "", interrupted: false) != nil, "empty reply cannot silently succeed")
        try check(HandsetTextQueue.replyError(text: "done", interrupted: false) == nil, "completed reply must reach the phone")
        try testUTF8AndCapacity(root)
        try testStorageFailures(root)
        try testLongCompletedConversation(root)
        print("HandsetTextQueueAdversarialHost: all tests passed")
    }

    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw NSError(domain: "HandsetTextQueueAdversarialHost", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    static func testIdentityAndIsolation(_ root: URL) throws {
        let queue = HandsetTextQueue(file: root.appendingPathComponent("identity.json"))
        try check(try queue.establish("phone_A_chat_1"), "first conversation must establish")
        try check(queue.submit(id: "one", scope: "phone_A_chat_1", text: "repeat") == .queued, "first message must queue")
        try check(queue.submit(id: "two", scope: "phone_A_chat_1", text: "repeat") == .queued, "same words with new ID must queue again")
        try check(queue.turns.count == 2, "repeated text must keep two turns")
        if case .replay(let turn) = queue.submit(id: "one", scope: "phone_A_chat_1", text: "repeat") {
            try check(turn.id == "one", "receipt replay must preserve ID")
        } else { try check(false, "same message ID must replay") }
        if case .rejected = queue.submit(id: "one", scope: "phone_A_chat_1", text: "changed") {} else { try check(false, "ID reuse with different text must fail") }
        if case .rejected = queue.submit(id: "wrong", scope: "phone_B_chat_1", text: "private") {} else { try check(false, "wrong scope must fail") }
        let other = HandsetTextQueue(file: root.appendingPathComponent("other-phone.json"))
        try check(try other.establish("phone_A_chat_1"), "independent profile may use same scope")
        try check(other.turns.isEmpty, "different profile must contain no old words")
        try check(try queue.reset("phone_A_chat_2"), "new conversation must reset")
        try check(!(try queue.reset("phone_A_chat_1")), "retired reset must not revive old chat")
        try check(queue.turns.isEmpty && queue.conversation == "phone_A_chat_2", "late reset must keep new chat empty")
    }

    static func testRestartBoundaries(_ root: URL) throws {
        let file = root.appendingPathComponent("restart.json")
        let queue = HandsetTextQueue(file: file)
        _ = try queue.establish("restart_scope")
        for id in ["done", "active", "waiting"] { _ = queue.submit(id: id, scope: "restart_scope", text: id) }
        try queue.update("done", state: "complete", reply: "saved reply")
        try queue.update("active", state: "working")
        let restored = HandsetTextQueue(file: file)
        try check(restored.storageError == nil, "valid queue must restore")
        try check(restored.turns.map(\.state) == ["complete", "error", "queued"], "restart must preserve queued work and expose interrupted dispatch")
        try check(restored.next?.id == "waiting", "only undisbursed work resumes")
        try check(restored.turns[1].error?.isEmpty == false, "interrupted turn must explain failure")
        if case .replay(let turn) = restored.submit(id: "active", scope: "restart_scope", text: "active") {
            try check(turn.state == "error", "replayed dispatched work must not execute twice")
        } else { try check(false, "interrupted turn must replay terminal receipt") }
        try check(restored.history.count == 2, "provider history must contain completed exchange only")
        let secondRestore = HandsetTextQueue(file: file)
        try check(secondRestore.turns == restored.turns, "interruption status must persist")
    }

    static func testMissionPassesWaitingChat(_ root: URL) throws {
        let queue = HandsetTextQueue(file: root.appendingPathComponent("mission.json"))
        _ = try queue.establish("scope")
        for (id, text) in [("chat", "hello"), ("mission", "Mission: A timer"), ("more", "are you there")] {
            _ = queue.submit(id: id, scope: "scope", text: text)
        }
        let mission: (String) -> Bool = { $0.hasPrefix("Mission:") }
        func step(held: Bool = false, refusal: String? = nil, ready: Bool = true, starting: Bool = false) -> HandsetTextQueue.Step {
            queue.step(held: held, refusal: refusal, ready: ready, starting: starting, isMission: mission)
        }
        func turn(_ id: String) -> HandsetTextQueue.Step { .send(queue.turns.first { $0.id == id }!) }
        try check(step() == turn("chat"), "in order while the chat can answer")
        for (waits, why) in [(step(held: true), "held"), (step(refusal: "no"), "refused"), (step(ready: false, starting: true), "the voice starts"),
                             (step(ready: false), "there is no voice")] {
            try check(waits == turn("mission"), "an app to build does not wait behind a message while \(why)")
        }
        try check(queue.chats(isMission: mission).map(\.id) == ["chat", "more"], "nor fails with the messages of a chat that cannot answer")
        try queue.update("mission", state: "complete", reply: "submitted")
        try check(step(held: true, refusal: "no") == .wait && step(refusal: "no") == .refused("no"), "the others wait")
        try check(step(ready: false, starting: true) == .later && step(ready: false) == .unavailable, "or try again, or fail")
        try check(queue.next?.id == "chat", "and keep their place")
        try check(queue.occupies(held: false, refusal: nil), "what goes next keeps its agent")
        try check(!queue.occupies(held: true, refusal: nil) && !queue.occupies(held: false, refusal: "no"),
                  "what waits for a choice does not stop that choice")
        for id in ["chat", "more"] { try queue.update(id, state: "error", error: "x") }
        try check(step() == .wait && step(ready: false) == .wait && step(refusal: "no") == .wait, "nothing in line, nothing to say")
        try check(!queue.occupies(held: false, refusal: nil), "nor anything to wait for")
    }

    static func testDates(_ root: URL) throws {
        let file = root.appendingPathComponent("dates.json"), sent = Date(timeIntervalSince1970: 1000)
        // a queue saved before dates were kept
        let old = #"{"conversation":"scope","retired":[],"turns":[{"id":"old","text":"before","state":"complete","reply":"yes"}]}"#
        try Data(old.utf8).write(to: file)
        let queue = HandsetTextQueue(file: file)
        try check(queue.storageError == nil, "still opens")
        _ = queue.submit(id: "new", scope: "scope", text: "after", at: sent)
        try queue.update("new", state: "complete", reply: "fine")
        let said = HandsetTextQueue(file: file).said
        try check(said.map(\.text) == ["before", "yes", "after", "fine"], "everything said, in order")
        try check(said.map(\.at) == [nil, nil, sent, sent], "with when it was sent, or that nobody knows")
    }

    static func testUTF8AndCapacity(_ root: URL) throws {
        let queue = HandsetTextQueue(file: root.appendingPathComponent("limits.json"))
        _ = try queue.establish("limits")
        for id in ["", "with space", "../escape", String(repeating: "x", count: 129), "é"] {
            if case .rejected = queue.submit(id: id, scope: "limits", text: "hello") {} else { try check(false, "invalid identifier accepted") }
        }
        try check(queue.submit(id: "utf8", scope: "limits", text: String(repeating: "😀", count: 1024)) == .queued, "4096 byte UTF-8 message must fit")
        if case .rejected = queue.submit(id: "too_long", scope: "limits", text: String(repeating: "😀", count: 1025)) {} else { try check(false, "4097+ byte message accepted") }
        if case .rejected = queue.submit(id: "empty", scope: "limits", text: " \n\t") {} else { try check(false, "whitespace message accepted") }
        for i in 1..<HandsetTextQueue.limit { _ = queue.submit(id: "n_\(i)", scope: "limits", text: "turn \(i)") }
        if case .rejected = queue.submit(id: "overflow", scope: "limits", text: "must stay visible") {} else { try check(false, "overflow silently accepted") }
        if case .replay = queue.submit(id: "utf8", scope: "limits", text: String(repeating: "😀", count: 1024)) {} else { try check(false, "full queue must still replay receipts") }
    }

    static func testLongCompletedConversation(_ root: URL) throws {
        let file = root.appendingPathComponent("long-conversation.json")
        let queue = HandsetTextQueue(file: file)
        _ = try queue.establish("long_scope")
        for i in 0..<140 {
            let id = "completed_\(i)"
            try check(queue.submit(id: id, scope: "long_scope", text: "question \(i)") == .queued, "completed history must not exhaust pending capacity")
            try queue.update(id, state: "complete", reply: "reply \(i)")
        }
        let restored = HandsetTextQueue(file: file)
        try check(restored.storageError == nil, "valid long conversation must reopen after Mac restart")
        try check(restored.turns.count == 140, "completed dedup receipts must survive restart")
        if case .replay(let turn) = restored.submit(id: "completed_0", scope: "long_scope", text: "question 0") {
            try check(turn.reply == "reply 0", "old receipt must replay without executing")
        } else { try check(false, "completed message must remain deduplicated after restart") }
    }

    static func testStorageFailures(_ root: URL) throws {
        let blockedParent = root.appendingPathComponent("blocked-parent")
        try Data("file".utf8).write(to: blockedParent)
        let blockedQueue = HandsetTextQueue(file: blockedParent.appendingPathComponent("queue.json"))
        do { _ = try blockedQueue.establish("failed_scope"); try check(false, "unwritable establish must throw") }
        catch let error as NSError where error.domain == "HandsetTextQueueAdversarialHost" { throw error }
        catch {}
        try check(blockedQueue.conversation == nil, "failed establish must restore prior scope")
        try FileManager.default.removeItem(at: blockedParent)
        try check(try blockedQueue.establish("replacement_scope"), "failed establish must not lock future valid scope")

        let directory = root.appendingPathComponent("transactional")
        let file = directory.appendingPathComponent("queue.json")
        let queue = HandsetTextQueue(file: file)
        _ = try queue.establish("old_scope")
        _ = queue.submit(id: "pending", scope: "old_scope", text: "keep my message")
        try FileManager.default.removeItem(at: directory)
        try Data("file".utf8).write(to: directory)
        do { _ = try queue.reset("new_scope"); try check(false, "unwritable reset must throw") }
        catch let error as NSError where error.domain == "HandsetTextQueueAdversarialHost" { throw error }
        catch {}
        try check(queue.conversation == "old_scope" && queue.next?.id == "pending", "failed reset must preserve pending request and old conversation")
        queue.fail("pending", "the disk is full")
        try check(queue.next == nil && queue.turns.first?.error == "the disk is full", "what the phone was told had failed must not run when storage returns")
        try FileManager.default.removeItem(at: directory)
        try check(try queue.reset("new_scope"), "reset must recover after storage returns")
        try check(!(try queue.reset("old_scope")), "successful reset must retire previous conversation")
    }
}
