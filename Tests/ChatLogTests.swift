import XCTest
@testable import Pitwall

/// Opening a long chat reads only its last turns; the ones before come later.
/// Both parts together must be the chat that reading all of it builds.
final class ChatLogTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("chatlog-\(UUID().uuidString).log")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: url) }

    private func write(_ lines: [(String, [String: Any])]) throws {
        var d = Data()
        for (tag, o) in lines {
            d.append(Data((tag + "\t").utf8))
            // Claude Code and Codex write the type (or method) first.
            var rest = o
            var head = ""
            for k in ["type", "subtype", "method"] {
                if let v = rest.removeValue(forKey: k) as? String { head += (head.isEmpty ? "" : ",") + "\"\(k)\":\"\(v)\"" }
            }
            let body = String(decoding: try JSONSerialization.data(withJSONObject: rest, options: .sortedKeys), as: UTF8.self).dropFirst()
            d.append(Data(("{" + head + (head.isEmpty || body == "}" ? "" : ",") + body + "\n").utf8))
        }
        try d.write(to: url)
    }

    private func session(_ kind: EngineKind) -> HarnessSession {
        let s = HarnessSession(record: HarnessSessionRecord(agentID: "a-test"), boardID: "b-test", engine: HarnessSessions.engine(kind))
        s.outputSink = { _ in }
        return s
    }

    /// A pre-0.3 daemon sends its ack before it has even read the log.
    /// A pause here used to turn every subsequent record into a live message.
    @MainActor func testSlowLegacyReplayStopsExactlyAtTheSavedCursor() async throws {
        let id = "h-" + UUID().uuidString
        let file = ChatLog.url(id)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("i\t{}\no\t{}\nm\t{}\n".utf8).write(to: file)
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail("socketpair") }
        let peer = pair[1]
        defer { close(peer) }
        var seen: [String] = []
        let attached = expectation(description: "old daemon acknowledged")
        let received = expectation(description: "live event arrived")
        let link = ChatLink(fd: pair[0], id: id, fromLine: 1, spawn: nil) { event in
            switch event {
            case .attached(_, _, _, let count):
                XCTAssertEqual(count, 2)
                attached.fulfill()
            case .line(let tag, _):
                seen.append(String(tag))
                if tag == "i" { received.fulfill() }
            case .caughtUp: seen.append("ready")
            case .failed(let error): XCTFail(error)
            case .closed: break
            }
        }
        defer { link.close() }
        XCTAssertTrue(UnixSocket.writeAll(peer, Wire.line(DaemonResponse(ok: true))))
        await fulfillment(of: [attached], timeout: 3)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(seen.isEmpty)
        XCTAssertTrue(UnixSocket.writeAll(peer, Data("o\t{}\ne\t{}\nm\t{}\ni\t{}\n".utf8)))
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(seen, ["o", "e", "m", "ready", "i"])
    }

    @MainActor func testOpeningKeepsSavedUsageAndPreviewUntilCaughtUp() {
        let board = Store.shared.addBoard(name: "Restore", root: nil, switchTo: false)
        defer { Store.shared.removeBoard(board.id) }
        let r = HarnessSessionRecord(agentID: "a", state: .done, costUSD: 4, contextPct: 40, preview: "Saved")
        Store.shared.update(board.id) { $0.harness = HarnessData(sessions: [r]) }
        let s = HarnessSession(record: r, boardID: board.id, engine: ClaudeEngine())
        s.handle(.attached(alive: true, created: false, pid: 1, replayLines: 4))
        var changes = 0
        let observation = s.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        func turn(_ tokens: Int, _ cost: Double, _ text: String) {
            s.handle(.line(tag: "o", json: ["type": "assistant", "message": [
                "content": [["type": "text", "text": text]], "usage": ["input_tokens": tokens]
            ]]))
            s.handle(.line(tag: "o", json: ["type": "result", "result": text, "total_cost_usd": cost]))
        }
        turn(20000, 1, "Earlier")
        XCTAssertFalse(s.loaded)
        XCTAssertEqual(s.record, r)
        XCTAssertEqual(s.contextPct, 40)
        XCTAssertEqual(s.costUSD, 4)
        turn(80000, 5, "Latest")
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(s.record, r)
        s.handle(.caughtUp)
        XCTAssertTrue(s.loaded)
        XCTAssertEqual(s.contextPct, 40, "final usage can equal the saved value")
        XCTAssertEqual(s.costUSD, 5)
        XCTAssertEqual(s.record?.preview, "Latest")
        XCTAssertEqual(s.record?.lastActiveAt, r.lastActiveAt)
        turn(100000, 6, "Live")
        XCTAssertEqual(s.contextPct, 50)
        XCTAssertEqual(s.record?.preview, "Live")
    }

    func testCodexUsageAndConnectorsAppearOnlyInTheirCurrentState() {
        let s = session(.codex)
        func usage(_ percent: Int) {
            s.handle(.line(tag: "o", json: ["method": "thread/tokenUsage/updated", "params": [
                "tokenUsage": ["modelContextWindow": 100, "last": ["inputTokens": percent]]
            ]]))
        }
        s.handle(.attached(alive: true, created: false, pid: 1, replayLines: 2))
        s.setState(.working)
        usage(5)
        let first = ToolCall(name: "mcp__linear__list_issues", summary: "Issues")
        s.append(ChatItem(id: "old", kind: .tool(first)))
        XCTAssertTrue(s.connectors.isEmpty)
        s.update("old") { item in var done = first; done.status = .done; item.kind = .tool(done) }
        s.append(ChatItem(id: "active", kind: .tool(ToolCall(name: "mcp__github__search", summary: "Search"))))
        usage(65)
        XCTAssertNil(s.contextPct)
        XCTAssertTrue(s.connectors.isEmpty)
        s.handle(.caughtUp)
        XCTAssertEqual(s.contextPct, 65)
        XCTAssertEqual(s.connectors.map(\.itemID), ["active"])
        usage(70)
        XCTAssertEqual(s.contextPct, 70)
    }

    private func full(_ log: ChatLog, _ kind: EngineKind) -> HarnessSession {
        let s = session(kind)
        log.events(from: .start, to: end(log)).forEach(s.handle)
        return s
    }

    private func end(_ log: ChatLog) -> ChatLog.Mark { .init(line: log.lines, offset: log.size, usage: nil) }

    private func tail(_ log: ChatLog, _ kind: EngineKind, from m: ChatLog.Mark) -> HarnessSession {
        let s = session(kind)
        s.begin(log, at: m, usage: m.usage.flatMap(log.json))
        log.events(from: m, to: end(log)).forEach(s.handle)
        return s
    }

    /// What a chat shows, without ids that depend on how it was read.
    private func shown(_ s: HarnessSession, _ items: ArraySlice<ChatItem>) -> [String] {
        items.map { i in
            var what: String
            switch i.kind {
            case .tool(let t):
                what = "tool \(t.name) \(t.summary) \(t.status) \(t.result ?? "") diffs=\(t.diffs?.count ?? -1)"
                if let u = t.sub { what += " sub=\(u.status) \(u.tokens ?? 0) \(u.outputFile ?? "")" }
            case .ask(let a): what = "ask \(a.summary) \(String(describing: a.answer)) \((a.answers ?? [:]).sorted { $0.key < $1.key })"
            default: what = "\(i.kind)"
            }
            return "\(i.parent ?? "") | \(what)"
        }
    }

    /// Says where two chats first differ, not all they hold.
    private func same(_ a: [String], _ b: [String], _ name: String, _ file: StaticString, _ line: UInt) {
        XCTAssertEqual(a.count, b.count, name, file: file, line: line)
        guard let i = zip(a, b).enumerated().first(where: { $1.0 != $1.1 })?.offset else { return }
        let at = zip(a[i], b[i]).prefix { $0 == $1 }.count
        func near(_ s: String) -> String { "\(s.prefix(60)) … \(s.dropFirst(max(0, at - 20)).prefix(80))" }
        XCTFail("\(name): item \(i) of \(a.count): \(near(a[i])) ≠ \(near(b[i]))", file: file, line: line)
    }

    private func check(_ log: ChatLog, _ kind: EngineKind, from m: ChatLog.Mark, _ name: String = "",
                       file: StaticString = #filePath, line: UInt = #line) {
        let whole = full(log, kind), part = tail(log, kind, from: m)
        XCTAssertTrue(part.hasOlder, name, file: file, line: line)
        same(shown(part, part.items[...]), shown(whole, whole.items.suffix(part.items.count)), "tail \(name)", file, line)
        XCTAssertEqual(part.state, whole.state, name, file: file, line: line)
        XCTAssertEqual(part.openAsks.count, whole.openAsks.count, name, file: file, line: line)
        XCTAssertEqual(part.runningTaskIDs, whole.runningTaskIDs, name, file: file, line: line)
        XCTAssertEqual(part.lines, whole.lines, name, file: file, line: line)
        part.loadOlderNow { false }
        XCTAssertFalse(part.hasOlder, name, file: file, line: line)
        same(shown(part, part.items[...]), shown(whole, whole.items[...]), "all \(name)", file, line)
        XCTAssertEqual(part.sidebarSubagents.map(\.id), whole.sidebarSubagents.map(\.id), name, file: file, line: line)
        for (n, i) in part.items.enumerated() { XCTAssertEqual(part.position(of: i.id), n, name, file: file, line: line) }
    }

    // MARK: Claude

    private func user(_ t: String) -> (String, [String: Any]) { ("i", ["type": "user", "message": ["role": "user", "content": t]]) }
    private func said(_ t: String, _ n: String) -> (String, [String: Any]) {
        ("o", ["type": "assistant", "uuid": "u-\(n)", "message": ["content": [["type": "text", "text": t]]]])
    }
    private func result(_ n: String) -> (String, [String: Any]) { ("o", ["type": "result", "subtype": "success", "uuid": "r-\(n)"]) }
    private func turn(_ n: Int) -> [(String, [String: Any])] {
        [user("prompt \(n)"),
         ("o", ["type": "assistant", "uuid": "t-\(n)", "message": ["content": [["type": "tool_use", "id": "tool-\(n)", "name": "Bash", "input": ["command": "ls \(n)"]]]]]),
         ("o", ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "tool-\(n)", "content": "out \(n)"]]]]),
         said("answer \(n)", "\(n)"), result("\(n)")]
    }

    func testBeginsAFewTurnsBeforeTheEnd() throws {
        try write([("m", ["start": "x"])] + (0..<40).flatMap(turn))
        let log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        XCTAssertEqual(log.lines, 201)
        XCTAssertEqual(log.marks.count, 41)
        let m = log.start()
        XCTAssertEqual(m.line, 1 + 32 * 5)
        check(log, .claude, from: m)
        XCTAssertEqual(log.start(before: m).line, 1 + 24 * 5)
        XCTAssertEqual(log.start(before: log.marks[3]), .start)
    }

    func testNothingStillOpenIsLeftOut() throws {
        let started: [(String, [String: Any])] = [
            user("start"),
            ("o", ["type": "assistant", "uuid": "a", "message": ["content": [["type": "tool_use", "id": "bg", "name": "Agent", "input": ["prompt": "dig", "subagent_type": "x"]]]]]),
            ("o", ["type": "system", "subtype": "task_started", "task_id": "k", "tool_use_id": "bg", "description": "dig"]),
            result("s")]
        let turns = (0..<20).flatMap(turn)
        // Its subagent runs on: the chat opens from where it was started.
        try write((100..<110).flatMap(turn) + started + turns)
        var log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        XCTAssertEqual(log.marks.last?.line, 50)
        check(log, .claude, from: log.marks.last!)
        XCTAssertEqual(tail(log, .claude, from: log.marks.last!).runningTaskIDs, ["k"])
        // Once it has reported and that turn ended, later messages are fine again.
        try write(started + turns + [("o", ["type": "system", "subtype": "task_notification", "task_id": "k", "status": "completed"]), result("w")] + turn(50) + turn(51))
        log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        XCTAssertEqual(log.marks.map(\.line).suffix(2), [log.lines - 10, log.lines - 5])
        check(log, .claude, from: log.marks.last!)
        // A process that stopped took it along.
        try write(started + [("m", ["exit": 0]), ("m", ["start": "x"])] + turns)
        log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        XCTAssertEqual(log.marks.count, 21)
        check(log, .claude, from: log.start())
    }

    func testAnOpenApprovalIsKept() throws {
        let ask: (String, [String: Any]) = ("o", ["type": "control_request", "request_id": "q", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "rm"]]])
        try write((0..<12).flatMap(turn) + [user("go"), ask])
        var log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        let s = tail(log, .claude, from: log.start())
        XCTAssertEqual(s.openAsks.map(\.requestID), ["q"])
        XCTAssertEqual(s.state, .waiting)
        // Messages sent while it's open aren't places to begin.
        try write((0..<12).flatMap(turn) + [user("go"), ask, user("well?"), user("hello?")])
        log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        XCTAssertEqual(log.marks.last?.line, 60)
    }

    func testUnreportedTurnsAndPendingReportsAreReadAgain() throws {
        try write((0..<10).flatMap(turn) + [user("[from x; report h-1-9]"), result("z")] + (20..<40).flatMap(turn))
        XCTAssertEqual(ChatLog.scan(url, engine: .claude, atLatest: 23)?.start().line, 0)
        XCTAssertEqual(ChatLog.scan(url, engine: .claude, atLatest: 23)?.marks.last?.line, 20)
        XCTAssertEqual(ChatLog.scan(url, engine: .claude, including: ["; report h-1-9"])?.marks.last?.line, 50)
    }

    func testALineStillBeingWrittenWaits() throws {
        try write((0..<3).flatMap(turn))
        let h = try FileHandle(forWritingTo: url)
        h.seekToEndOfFile(); h.write(Data("i\t{\"type\":\"user\"".utf8)); try h.close()
        XCTAssertEqual(ChatLog.scan(url, engine: .claude)?.lines, 15)
    }

    func testRetryOfTheFirstTurnShownFindsTheOneBefore() throws {
        try write((0..<20).flatMap(turn))
        let log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        let s = tail(log, .claude, from: log.start())
        XCTAssertEqual(s.transferHistory(), ConversationTransfer.history(full(log, .claude).items))
        let t = tail(log, .claude, from: log.start())
        XCTAssertTrue(t.transferHistory(limit: 100).hasPrefix("User\nprompt 0"))
    }

    func testLoadingInTheBackground() throws {
        try write((0..<40).flatMap(turn))
        let log = try XCTUnwrap(ChatLog.scan(url, engine: .claude))
        let s = tail(log, .claude, from: log.start())
        let whole = full(log, .claude), all = expectation(description: "all")
        s.loadOlder()
        s.loadOlder(all: true) { all.fulfill() }
        s.loadOlderNow { s.items.count > 40 }   // overtakes both
        wait(for: [all], timeout: 5)
        XCTAssertFalse(s.hasOlder)
        XCTAssertFalse(s.loadingOlder)
        XCTAssertEqual(shown(s, s.items[...]), shown(whole, whole.items[...]))
    }

    // MARK: Codex

    private func codexTurn(_ n: Int, thread: String = "main", total: Int) -> [(String, [String: Any])] {
        [("i", ["id": 1000 + n, "method": "turn/start", "params": ["threadId": thread, "input": [["type": "text", "text": "prompt \(n)"]]]]),
         ("o", ["method": "turn/started", "params": ["threadId": thread, "turn": ["id": "t\(n)"]]]),
         ("o", ["method": "item/completed", "params": ["threadId": thread, "item": ["type": "agentMessage", "id": "m\(n)", "text": "answer \(n)"]]]),
         ("o", ["method": "thread/tokenUsage/updated", "params": ["threadId": thread, "tokenUsage": ["total": ["outputTokens": total]]]]),
         ("o", ["method": "turn/completed", "params": ["threadId": thread, "turn": ["id": "t\(n)", "status": "completed"]]])]
    }

    func testCodexCountsTheFirstTurnReadFromTheOneBefore() throws {
        try write((0..<20).flatMap { codexTurn($0, total: ($0 + 1) * 100) })
        let log = try XCTUnwrap(ChatLog.scan(url, engine: .codex))
        XCTAssertEqual(log.marks.count, 20)
        check(log, .codex, from: log.start())
        let s = tail(log, .codex, from: log.start())
        guard case .turnEnd(let end)? = s.items.first(where: { if case .turnEnd = $0.kind { return true }; return false })?.kind else { return XCTFail() }
        XCTAssertEqual(end.outputTokens, 100)
        // It knows its thread without having read where it started.
        XCTAssertFalse(s.engine.message("next", session: s).isEmpty)
    }

    func testCodexCommandThatOutlastsItsTurnStaysWhereItStarted() throws {
        func command(_ method: String, _ status: String) -> (String, [String: Any]) {
            ("o", ["method": method, "params": ["threadId": "main", "item": ["type": "commandExecution", "id": "srv", "command": "serve", "status": status]]])
        }
        var first = codexTurn(1, total: 1), last = codexTurn(30, total: 300)
        first.insert(command("item/started", "inProgress"), at: 2)
        last.insert(command("item/completed", "failed"), at: 2)
        try write(first + (2..<30).flatMap { codexTurn($0, total: $0 * 10) } + last)
        let log = try XCTUnwrap(ChatLog.scan(url, engine: .codex))
        let s = tail(log, .codex, from: log.start()), whole = full(log, .codex)
        s.loadOlderNow { false }
        same(shown(s, s.items[...]), shown(whole, whole.items[...]), "", #filePath, #line)
        XCTAssertEqual(s.position(of: "srv"), 1)
    }

    func testCodexSubagentWokenLaterIsReadFromItsStart() throws {
        let spawn: (String, [String: Any]) = ("o", ["method": "item/started", "params": ["threadId": "main", "item": ["type": "subAgentActivity", "id": "sa", "kind": "started", "agentThreadId": "kid", "agentPath": "/dig"]]])
        var first = codexTurn(9, total: 10)
        first.insert(spawn, at: 2)
        let kid = codexTurn(50, thread: "kid", total: 5).dropFirst()
        let turns = (20..<32).flatMap { codexTurn($0, total: $0 * 10) }
        try write(codexTurn(1, total: 1) + first + kid + turns)
        XCTAssertEqual(try XCTUnwrap(ChatLog.scan(url, engine: .codex)).marks.count, 14)
        try write(codexTurn(1, total: 1) + first + kid + turns + kid)
        let log = try XCTUnwrap(ChatLog.scan(url, engine: .codex))
        XCTAssertEqual(log.marks.map(\.line), [0, 5])
        check(log, .codex, from: log.marks[1])
    }

    /// The logs in a folder (TEST_RUNNER_CHAT_LOGS=<copy of chats/>), from every kind of real chat.
    func testRealLogs() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHAT_LOGS"] else { throw XCTSkip("no logs given") }
        var report = ""
        for f in try FileManager.default.contentsOfDirectory(atPath: dir).sorted() where f.hasSuffix(".log") {
            let u = URL(fileURLWithPath: dir).appendingPathComponent(f)
            let kind: EngineKind = try Data(contentsOf: u, options: .alwaysMapped).prefix(3000).range(of: Data("app-server".utf8)) == nil ? .claude : .codex
            var t = Date()
            func ms() -> Int { defer { t = Date() }; return Int(Date().timeIntervalSince(t) * 1000) }
            let log = try XCTUnwrap(ChatLog.scan(u, engine: kind))
            let scan = ms(), m = log.start()
            let s = tail(log, kind, from: m)
            report += "\(f) \(kind) \(log.size >> 20)MB lines=\(log.lines) marks=\(log.marks.count) scan=\(scan)ms tail=\(log.lines - m.line) lines, \((log.size - m.offset) >> 10)KB, \(ms())ms items=\(s.items.count)"
            _ = full(log, kind)
            report += " whole=\(ms())ms\n"
            if m != .start { check(log, kind, from: m, f) }
        }
        try report.write(toFile: dir + "/report.txt", atomically: true, encoding: .utf8)
    }
}
