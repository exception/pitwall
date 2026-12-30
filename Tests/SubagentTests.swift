import XCTest
@testable import Pitwall

/// Everything a chat starts can be opened, read, messaged and stopped.
final class SubagentTests: XCTestCase {
    private var sent: [[String: Any]] = []

    private func session(_ engine: ChatEngine) -> HarnessSession {
        sent = []
        let s = HarnessSession(record: HarnessSessionRecord(agentID: "a-test"), boardID: "b-test", engine: engine)
        s.outputSink = { [unowned self] out in
            for d in out { if let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { sent.append(o) } }
        }
        s.running = true
        return s
    }

    private func feed(_ s: HarnessSession, _ tag: Character, _ o: [String: Any]) { s.engine.ingest(tag: tag, json: o, session: s) }
    private func note(_ s: HarnessSession, _ method: String, _ thread: String, _ p: [String: Any] = [:]) {
        feed(s, "o", ["method": method, "params": p.merging(["threadId": thread]) { $1 }])
    }

    /// Shaped like a real recording: a Codex chat whose agent started one of its own.
    private func codexWithChild() -> HarnessSession {
        let s = session(CodexEngine())
        feed(s, "o", ["method": "thread/started", "params": ["thread": ["id": "main"]]])
        note(s, "turn/started", "main", ["turn": ["id": "t1"]])
        let item: [String: Any] = ["type": "subAgentActivity", "id": "call_1", "kind": "started", "model": "gpt-6.3-astra",
                                   "agentThreadId": "kid", "agentPath": "/root/crypto_economics", "startedAtMs": 1_798_035_606_794.0]
        note(s, "item/started", "main", ["item": item])
        note(s, "item/completed", "main", ["item": item])
        note(s, "turn/started", "kid", ["turn": ["id": "k1"]])
        return s
    }

    func testCodexSubagentStaysOutOfItsParentsTurn() throws {
        let s = codexWithChild()
        XCTAssertEqual(s.sidebarSubagents.map(\.sub.description), ["Crypto economics"])
        note(s, "item/started", "kid", ["item": ["type": "commandExecution", "id": "x1", "command": "/bin/zsh -lc 'ls'"]])
        XCTAssertEqual(s.subagent("call_1")?.sub.doing, "Running ls")
        note(s, "item/completed", "kid", ["item": ["type": "commandExecution", "id": "x1", "command": "/bin/zsh -lc 'ls'", "exitCode": 0, "aggregatedOutput": "a"]])
        note(s, "item/completed", "kid", ["item": ["type": "agentMessage", "id": "m1", "text": "Found it."]])
        note(s, "item/completed", "reviewer", ["item": ["type": "agentMessage", "id": "g1", "text": "{\"outcome\":\"allow\"}"]])
        note(s, "turn/completed", "kid", ["turn": ["id": "k1", "status": "completed"]])

        XCTAssertEqual(s.children(of: "call_1").map(\.id), ["x1", "m1"])
        XCTAssertNil(s.item("g1"), "Codex's own reviewer isn't part of the chat")
        XCTAssertEqual(s.subagent("call_1")?.sub.status, .completed)
        XCTAssertEqual(s.state, .working, "the parent is still in its turn")
        XCTAssertTrue(s.engine.turnRunning)
        XCTAssertNil(s.currentAnswer, "a subagent's words aren't the chat's answer")
    }

    /// Codex refuses direct input to a subagent, so its parent is steered; stopping is direct.
    func testCodexSubagentTakesMessagesAndStops() throws {
        let s = codexWithChild()
        XCTAssertEqual(s.messageSubagent("call_1", "also check fees"), .sent)
        let steer = try XCTUnwrap(sent.last), p = try XCTUnwrap(steer["params"] as? [String: Any])
        XCTAssertEqual(steer["method"] as? String, "turn/steer")
        XCTAssertEqual(p["threadId"] as? String, "main")
        XCTAssertTrue(((p["input"] as? [[String: Any]])?.first?["text"] as? String)?.contains("/root/crypto_economics") == true)
        feed(s, "i", steer)
        XCTAssertEqual(s.children(of: "call_1").last?.kind, .user("also check fees"), "shown among its steps, from the log")

        sent = []
        s.stopSubagent("call_1")
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["turn/interrupt", "turn/steer"])
        XCTAssertEqual((sent[0]["params"] as? [String: Any])?["turnId"] as? String, "k1")
        note(s, "turn/completed", "kid", ["turn": ["id": "k1", "status": "interrupted"]])
        XCTAssertEqual(s.subagent("call_1")?.sub.status, .stopped)
        XCTAssertTrue(s.engine.turnRunning)
    }

    func testCodexRestartEndsItsSubagents() {
        let s = codexWithChild()
        feed(s, "m", ["exit": 0])
        XCTAssertEqual(s.subagent("call_1")?.sub.status, .stopped)
        XCTAssertTrue(s.engine.stop(s.subagent("call_1")!.sub, session: s).isEmpty)
    }

    // MARK: Claude

    private func claude(_ type: String, result: String = "Started.") -> HarnessSession {
        let s = session(ClaudeEngine())
        feed(s, "i", ["type": "user", "message": ["role": "user", "content": "go"]])
        let input: [String: Any] = type == "local_bash" ? ["command": "make", "run_in_background": true] : ["description": "Look", "prompt": "Look hard", "subagent_type": "Explore"]
        feed(s, "o", ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "c1", "name": type == "local_bash" ? "Bash" : "Agent", "input": input]]]])
        feed(s, "o", ["type": "system", "subtype": "task_started", "task_id": "b1", "tool_use_id": "c1", "description": "Look",
                      "task_type": type, "is_backgrounded": false, "written_at": "2026-12-25T17:42:55.624Z"])
        feed(s, "o", ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "c1", "content": result]]]])
        return s
    }

    func testClaudeSubagentMessageGoesThroughItsParent() {
        let s = claude("local_agent")
        XCTAssertEqual(s.subagent("c1")?.call.prompt, "Look hard")
        XCTAssertEqual(s.messageSubagent("c1", "hurry"), .queued, "mid-turn it waits")
        XCTAssertTrue(s.queued[0].contains("(b1)") && s.queued[0].hasSuffix("hurry"))
        s.stopSubagent("c1")
        XCTAssertEqual((sent.last?["request"] as? [String: Any])?["subtype"] as? String, "stop_task")
    }

    /// A slow command Claude Code moves to the background shows up too, with its output file.
    func testCommandMovedToTheBackgroundIsListed() {
        let s = claude("local_bash", result: "Command did not complete within its 120s timeout and was moved to the background (ID: b1). Output is being written to: /private/tmp/x y/tasks/b1.output. You will be notified.")
        XCTAssertEqual(s.sidebarSubagents.map(\.id), ["c1"])
        XCTAssertEqual(s.subagent("c1")?.sub.outputFile, "/private/tmp/x y/tasks/b1.output")
        XCTAssertEqual(s.subagent("c1")?.sub.startedAt.timeIntervalSince1970 ?? 0, 1_798_220_575.624, accuracy: 0.01)
    }

    func testOutputFollowsARedirect() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let own = dir.appendingPathComponent("b1.output"), log = dir.appendingPathComponent("run.log")
        try Data().write(to: own)
        try Data("Reading additional input from stdin...\n".utf8).write(to: log)
        let t = OutputTail()
        await t.follow(own.path, command: "cat > /tmp/x.md <<'EOF'\nhi\nEOF\ntool > run.log 2>&1", cwd: dir.path, since: Date())
        XCTAssertEqual(t.text, "Reading additional input from stdin...")
        XCTAssertEqual(t.redirected, log.path)
        XCTAssertNil(OutputTail.redirect(in: "make > /dev/null 2>&1", cwd: "/"))
        XCTAssertNil(OutputTail.redirect(in: "make 2>&1", cwd: "/"))
    }

    // MARK: Permissions

    func testAgentsOnAutoStartAgentsOnAuto() throws {
        var h = HarnessData()
        let claude = h.addAgent(engine: .claude), codex = h.addAgent(engine: .codex)
        h.agents[0].permissionMode = "auto"
        // Even when the Codex agent is set to ask.
        h.agents[1].permissionMode = "untrusted"
        h.sessions = [HarnessSessionRecord(id: "p", agentID: claude), HarnessSessionRecord(id: "q", agentID: codex)]
        func start(_ from: String, _ e: EngineKind) throws -> String {
            try XCTUnwrap(h.delegate(from: from, engine: e, task: "Look", cwd: "/tmp", branch: "pw/x", model: nil, effort: nil))
        }
        let kid = try start("p", .codex), grandkid = try start(kid, .claude), asker = try start("q", .claude)
        XCTAssertEqual(h.permissionMode(of: kid), "auto_review")
        XCTAssertEqual(h.permissionMode(of: grandkid), "auto", "through the Codex one between them")
        XCTAssertNil(h.inheritedPermissionMode(of: asker), "a parent that asks passes nothing on")
        XCTAssertEqual(h.permissionMode(of: "q"), "untrusted", "chats nobody started keep their agent's mode")

        func set(_ id: String, _ m: String?) { h.sessions[h.sessions.firstIndex { $0.id == id }!].permissionMode = m }
        set("p", "default")
        XCTAssertEqual(h.permissionMode(of: kid), "untrusted", "it follows its parent both ways")
        set("p", "plan")
        XCTAssertEqual(h.permissionMode(of: kid), "read-only", "a child cannot write when its parent can only plan")
        set("p", nil); set(kid, "read-only")
        XCTAssertEqual(h.permissionMode(of: kid), "read-only", "its own choice wins")
        set("q", "on-request")
        let twin = try start("q", .codex)
        XCTAssertEqual(h.permissionMode(of: twin), "on-request", "same engine, same mode")
        XCTAssertEqual(h.permissionMode(of: asker), "auto")
    }

    private func strictCodex() -> HarnessSession {
        let s = session(CodexEngine())
        feed(s, "o", ["method": "thread/started", "params": ["thread": ["id": "main"]]])
        feed(s, "i", ["id": 1, "method": "turn/start", "params": ["threadId": "main", "approvalPolicy": "untrusted", "input": [["type": "text", "text": "go"]]]])
        note(s, "turn/started", "main", ["turn": ["id": "t1"]])
        return s
    }
    private func approval(_ s: HarnessSession, _ id: Int) {
        feed(s, "o", ["id": id, "method": "item/commandExecution/requestApproval", "params": ["threadId": "main", "itemId": "x\(id)", "command": "ls"]])
    }

    /// Codex can't loosen a running turn: it's cut at the approval and goes on in a new one.
    func testSwitchingAStrictCodexTurnToAutoStopsTheAsking() {
        let s = strictCodex()
        approval(s, 7)
        XCTAssertEqual(s.state, .waiting)
        s.setPermissionMode("auto_review")
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["turn/interrupt"])
        note(s, "turn/completed", "main", ["turn": ["id": "t1", "status": "interrupted"]])
        XCTAssertEqual(sent.last?["method"] as? String, "turn/start")
        XCTAssertFalse(s.items.contains { if case .turnEnd = $0.kind { return true }; return false })
    }

    func testSwitchWaitsForTheNextApproval() {
        let s = strictCodex()
        s.setPermissionMode("on-request")
        XCTAssertTrue(sent.isEmpty, "work that isn't asking goes on")
        approval(s, 8)
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["turn/interrupt"])
        XCTAssertTrue(s.openAsks.isEmpty)

        let stopped = strictCodex()
        stopped.setPermissionMode("on-request")
        stopped.interrupt()
        note(stopped, "turn/completed", "main", ["turn": ["id": "t1", "status": "interrupted"]])
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["turn/interrupt"], "Stop means stop")
        XCTAssertEqual(stopped.state, .idle)
    }

    // MARK: Headless agents

    /// Reopening Pitwall replays each chat's log: agents that finished long ago
    /// must not pass through the sidebar, and one still running shows at the end.
    func testReplayedSubagentsDontFlashInTheSidebar() {
        let s = session(ClaudeEngine())
        func line(_ tag: Character, _ o: [String: Any]) {
            s.handle(.line(tag: tag, json: o))
            XCTAssertTrue(s.sidebarSubagents.isEmpty, "nothing shows while history loads")
        }
        func start(_ id: String) {
            line("i", ["type": "user", "message": ["role": "user", "content": "go \(id)"]])
            line("o", ["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": "Agent",
                                                                     "input": ["description": id, "prompt": "Look"]]]]])
            line("o", ["type": "system", "subtype": "task_started", "task_id": "t-\(id)", "tool_use_id": id,
                       "description": id, "task_type": "local_agent"])
        }
        s.handle(.attached(alive: true, created: false, pid: 1, replayLines: 7))
        start("old")
        line("o", ["type": "system", "subtype": "task_notification", "task_id": "t-old", "tool_use_id": "old", "status": "completed"])
        start("current")
        s.handle(.caughtUp)
        XCTAssertEqual(s.sidebarSubagents.map(\.id), ["current"])

        s.handle(.line(tag: "o", json: ["type": "assistant", "message": ["content": [
            ["type": "tool_use", "id": "live", "name": "Agent", "input": ["description": "live", "prompt": "Look"]]]]]))
        s.handle(.line(tag: "o", json: ["type": "system", "subtype": "task_started", "task_id": "t-live", "tool_use_id": "live",
                                        "description": "live", "task_type": "local_agent"]))
        XCTAssertEqual(s.sidebarSubagents.map(\.id), ["current", "live"], "new ones show right away")
    }

    func testHeadlessAgentsAreSpotted() {
        for c in ["codex exec 'do it'",
                  "cat > /tmp/d.md <<'EOF'\nBuild it; don't stop.\nEOF\ncd ~/x && codex exec -C . -s workspace-write \"$(cat /tmp/d.md)\" > /tmp/d.log 2>&1",
                  "FOO=1 nohup timeout 60 /opt/homebrew/bin/codex -c a=b exec hi &"] {
            XCTAssertEqual(HeadlessAgent.detect(c), "codex", c)
        }
        XCTAssertEqual(HeadlessAgent.detect("git diff | claude -p 'review'"), "claude")
        for c in ["codex exec --help | grep json", "codex --version", "claude mcp list", "pgrep -fl 'codex exec' || echo none",
                  "git commit -m \"Stop codex exec; claude -p\"", "cat > a.md <<EOF\ncodex exec foo\nEOF", "# codex exec\nls",
                  "PITWALL_HEADLESS_OK=1 codex exec hi", "mkdir -p codex exec"] {
            XCTAssertNil(HeadlessAgent.detect(c), c)
        }
    }

    private func tool(_ id: String, parent: String? = nil) -> ChatItem {
        ChatItem(id: id, kind: .tool(ToolCall(name: "Bash", summary: id)), parent: parent)
    }
    private func ask(_ id: String, tool: String, _ answer: PermissionAsk.Answer? = nil) -> ChatItem {
        ChatItem(id: id, kind: .ask(PermissionAsk(requestID: id, toolUseID: tool, tool: "Bash", summary: "", raw: [:], canAlways: false, answer: answer)))
    }

    func testStepsAndApprovalsFollowTheTranscript() {
        let s = session(ClaudeEngine())
        s.append(tool("a")); s.append(tool("b"))
        s.append(tool("a1", parent: "a")); s.append(tool("b1", parent: "b")); s.append(tool("a2", parent: "a"))
        XCTAssertEqual(s.children(of: "a").map(\.id), ["a1", "a2"])
        XCTAssertNil(s.ask(forTool: "a1"))
        XCTAssertFalse(s.needsAnswer(under: "a"))

        s.append(ask("q1", tool: "a1"))
        XCTAssertTrue(s.needsAnswer(under: "a"))
        XCTAssertFalse(s.needsAnswer(under: "b"))
        s.update("q1") { $0 = self.ask("q1", tool: "a1", .allow) }
        XCTAssertFalse(s.needsAnswer(under: "a"))
        s.append(ask("q2", tool: "a1"))
        XCTAssertEqual(s.ask(forTool: "a1")?.requestID, "q2", "the latest approval wins")

        // Replacing an item keeps its place; one that moves, moves in order.
        s.append(tool("a1", parent: "a"))
        XCTAssertEqual(s.children(of: "a").map(\.id), ["a1", "a2"])
        s.append(tool("b1", parent: "a"))
        XCTAssertEqual(s.children(of: "a").map(\.id), ["a1", "b1", "a2"])
        XCTAssertEqual(s.children(of: "b"), [])
    }

    /// Pitwall hung for seconds per update in a chat like this one.
    func testRowsStayCheapInALongChat() {
        let s = session(ClaudeEngine())
        for a in 0..<30 {
            s.append(tool("s\(a)"))
            for i in 0..<120 { s.append(tool("s\(a)-\(i)", parent: "s\(a)")) }
        }
        let start = Date()
        for a in 0..<30 {
            XCTAssertEqual(s.children(of: "s\(a)").count, 120)
            XCTAssertFalse(s.needsAnswer(under: "s\(a)"))
        }
        // Walking the transcript per step took seconds here; this takes a few ms.
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
    }

    func testTranscriptRowsKeepStandaloneApprovalsUntilTheirToolArrives() {
        let s = session(ClaudeEngine())
        s.append(tool("parent"))
        s.append(ask("request", tool: "step"))
        XCTAssertEqual(s.transcriptRows.map(\.id), ["parent", "request"])

        s.append(tool("step", parent: "parent"))
        XCTAssertEqual(s.transcriptRows.map(\.id), ["parent"])
        XCTAssertTrue(s.needsAnswer(under: "parent"))
        s.append(tool("step"))
        XCTAssertEqual(s.transcriptRows.map(\.id), ["parent", "step"])
        XCTAssertEqual(s.ask(forTool: "step")?.requestID, "request")
    }

    func testStreamingLeavesTranscriptObserversIdleUntilAStepChanges() {
        let s = session(ClaudeEngine())
        s.setState(.working)
        s.append(tool("parent"))
        var transcriptChanges = 0
        var liveChanges = 0
        let transcript = s.objectWillChange.sink { transcriptChanges += 1 }
        let live = s.live.objectWillChange.sink { liveChanges += 1 }
        defer { transcript.cancel(); live.cancel() }

        s.liveThinking = true
        s.stream("Planning", tokens: 2)
        XCTAssertEqual(s.live.text, "Planning")
        XCTAssertEqual(s.live.tokens, 2)
        XCTAssertEqual(s.activity?.phase, .thinking)
        s.liveThinking = false
        s.liveText = "Reply"
        XCTAssertEqual(s.activity?.phase, .writing)
        let beforeTokens = liveChanges
        s.turnTokens = 10
        XCTAssertGreaterThan(liveChanges, beforeTokens)
        XCTAssertEqual(transcriptChanges, 0, "Streaming should not wake the historical rows")

        s.append(tool("step", parent: "parent"))
        XCTAssertGreaterThan(transcriptChanges, 0)
        let beforeAsk = transcriptChanges
        s.append(ask("request", tool: "step"))
        XCTAssertGreaterThan(transcriptChanges, beforeAsk)
        XCTAssertTrue(s.needsAnswer(under: "parent"))
        let beforeAnswer = transcriptChanges
        s.update("request") { $0 = self.ask("request", tool: "step", .allow) }
        XCTAssertGreaterThan(transcriptChanges, beforeAnswer)
        XCTAssertFalse(s.needsAnswer(under: "parent"))
    }

    func testStreamedTextShowsInBatchesAndNeverAfterItsMessage() {
        let s = session(ClaudeEngine())
        func delta(_ t: String) {
            feed(s, "o", ["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": t]]])
        }
        var published = 0
        let watch = s.live.$text.dropFirst().sink { _ in published += 1 }
        defer { watch.cancel() }
        delta("a")
        XCTAssertEqual(s.liveText, "a", "the first words show right away")
        for _ in 0..<200 { delta("b") }
        let shown = expectation(description: "batch")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { shown.fulfill() }
        wait(for: [shown], timeout: 3)
        XCTAssertEqual(s.liveText, "a" + String(repeating: "b", count: 200), "nothing is lost")
        XCTAssertLessThan(published, 20)

        // The finished message replaces the live text; a late batch must not bring it back.
        delta("c"); delta("d")
        feed(s, "o", ["type": "assistant", "uuid": "m", "message": ["content": [["type": "text", "text": "done"]]]])
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 3)
        XCTAssertEqual(s.liveText, "")
    }

    /// Shaped like the request Codex sent when Computer Use wanted Chrome.
    private func elicit(_ s: HarnessSession, _ id: Int, properties: [String: Any] = [:]) {
        feed(s, "o", ["method": "mcpServer/elicitation/request", "id": id, "params": [
            "threadId": "main", "turnId": "t1", "serverName": "cua_repl", "mode": "form",
            "_meta": ["connector_name": "Computer Use", "persist": ["session", "always"], "subtitle": "Risky.",
                      "tool_params_display": [["display_name": "App", "name": "app", "value": "Google Chrome"]]],
            "message": "Allow Computer Use to use \"Google Chrome\"?",
            "requestedSchema": ["type": "object", "properties": properties]]])
    }

    func testAllowingComputerUseReachesCodex() throws {
        let s = codexWithChild()
        for (id, answer) in [(1, PermissionAsk.Answer.allow), (2, .allowAlways), (3, .deny)] {
            elicit(s, id)
            let ask = try XCTUnwrap(s.openAsks.first)
            XCTAssertEqual(ask.tool, "Computer Use")
            XCTAssertEqual(ask.detail, "Risky.")
            XCTAssertTrue(ask.canAlways)
            sent = []
            s.answer(ask.requestID, answer)
            let reply = try XCTUnwrap(sent.first)
            XCTAssertNil(reply["error"])
            XCTAssertEqual(reply["id"] as? Int, id)
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            XCTAssertEqual(result["action"] as? String, answer == .deny ? "decline" : "accept")
            XCTAssertEqual((result["_meta"] as? [String: Any])?["persist"] as? String, answer == .allowAlways ? "session" : nil)
            feed(s, "i", reply)
            XCTAssertTrue(s.openAsks.isEmpty)
            guard case .ask(let done)? = s.item("ask-\(id)")?.kind else { return XCTFail("no ask") }
            XCTAssertEqual(done.answer, answer)
        }
    }

    func testRequestsPitwallCantAnswerAreDeclinedNotOffered() {
        let s = codexWithChild()
        s.handle(.attached(alive: true, created: false, pid: 1, replayLines: 0))
        s.handle(.caughtUp)
        sent = []
        elicit(s, 7, properties: ["email": ["type": "string"]])
        XCTAssertTrue(s.openAsks.isEmpty)
        XCTAssertEqual((sent.first?["result"] as? [String: Any])?["action"] as? String, "decline")
        guard case .notice(let t, true)? = s.item("no-7")?.kind else { return XCTFail("the user is told") }
        XCTAssertTrue(t.contains("Google Chrome"))
    }

    func testBrowserDirectivesAreNotShownRaw() {
        let s = codexWithChild()
        let raw = "::browser-complete{title=\"Checked Google report access\"}"
        note(s, "item/started", "main", ["item": ["type": "agentMessage", "id": "m"]])
        for c in raw { note(s, "item/agentMessage/delta", "main", ["delta": String(c)]) }
        XCTAssertEqual(s.liveText, "")
        note(s, "item/completed", "main", ["item": ["type": "agentMessage", "id": "m", "text": raw]])
        XCTAssertNil(s.item("m"))
        XCTAssertEqual(s.item("m-d0")?.kind, .notice("Checked Google report access", isError: false))

        XCTAssertEqual(CodexEngine.splitDirectives("Done.\n" + raw).text, "Done.")
        let css = "Use `::before{content:''}` here"
        XCTAssertEqual(CodexEngine.splitDirectives(css).text, css)
        note(s, "item/started", "main", ["item": ["type": "agentMessage", "id": "n"]])
        note(s, "item/agentMessage/delta", "main", ["delta": "::before is CSS"])
        let shown = expectation(description: "batch")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { shown.fulfill() }
        wait(for: [shown], timeout: 3)
        XCTAssertEqual(s.liveText, "::before is CSS")
    }

    /// A picture with no words still counts as attached, whichever way the message starts.
    func testFilesStayAttachedBehindTheRelayHeader() {
        for status in [Subagent.Status.running, .completed] {
            var sub = Subagent(kind: "Explore", description: "Trace it")
            sub.status = status
            let sent = Attachments.compose(HarnessSession.relayHeader(sub), [URL(fileURLWithPath: "/tmp/a.png")])
            XCTAssertEqual(Attachments.split(sent).files, ["/tmp/a.png"])
            let shown = Attachments.split(String(sent.dropFirst(HarnessSession.relayHeader(sub).count)))
            XCTAssertEqual(shown.files, ["/tmp/a.png"])
            XCTAssertEqual(shown.text, "")
        }
    }
}
