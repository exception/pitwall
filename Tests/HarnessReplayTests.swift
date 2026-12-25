import XCTest
@testable import Pitwall

/// Replays recorded engine sessions (Tests/Fixtures/harness, captured from real
/// Claude Code and Codex runs) through the engines, and checks the chat they build
/// and what Pitwall would send back.
final class HarnessReplayTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/harness")

    private var sent: [[String: Any]] = []

    private func session(_ engine: ChatEngine) -> HarnessSession {
        let s = HarnessSession(record: HarnessSessionRecord(agentID: "a-test"), boardID: "b-test", engine: engine)
        s.outputSink = { [unowned self] out in
            for d in out {
                let line = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] { sent.append(o) }
            }
        }
        return s
    }

    private func rows(_ name: String) throws -> [(dir: String, msg: [String: Any])] {
        let text = try String(contentsOf: Self.fixtures.appendingPathComponent(name), encoding: .utf8)
        return text.split(separator: "\n").compactMap { l in
            guard let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any],
                  let dir = o["dir"] as? String, dir == "send" || dir == "recv",
                  let msg = o["msg"] as? [String: Any] else { return nil }
            return (dir, msg)
        }
    }

    /// Feeds a fixture to the session, as the daemon's log would (sent lines tagged
    /// "i"). Stops after the first row `until` matches, and returns how many it fed.
    @discardableResult
    private func replay(_ name: String, into s: HarnessSession, from start: Int = 0,
                        until: (([String: Any]) -> Bool)? = nil) throws -> Int {
        let all = try rows(name)
        var i = start
        while i < all.count {
            let r = all[i]
            s.engine.ingest(tag: r.dir == "send" ? "i" : "o", json: r.msg, session: s)
            i += 1
            if let until, until(r.msg) { break }
        }
        return i
    }

    private func asks(_ s: HarnessSession) -> [PermissionAsk] {
        s.items.compactMap { if case .ask(let a) = $0.kind { return a }; return nil }
    }

    private func texts(_ s: HarnessSession) -> [String] {
        s.items.compactMap { if case .assistant(let t) = $0.kind, $0.parent == nil { return t }; return nil }
    }

    // MARK: Claude

    func testHarnessSlashCommands() {
        let c = ClaudeEngine(), x = CodexEngine()
        XCTAssertEqual(HarnessSlash.action("/new", engine: c, model: nil), .newChat)
        XCTAssertEqual(HarnessSlash.action("/clear", engine: c, model: nil), .newChat)
        XCTAssertEqual(HarnessSlash.action("/model op", engine: c, model: nil), .setModel("opus"))
        XCTAssertEqual(HarnessSlash.action("/model Sonnet", engine: c, model: nil), .setModel("sonnet"))
        XCTAssertEqual(HarnessSlash.action("/effort extra high", engine: c, model: nil), .setEffort("xhigh"))
        XCTAssertEqual(HarnessSlash.action("/effort xhigh", engine: x, model: nil), .setEffort("xhigh"))
        if case .invalid = HarnessSlash.action("/model nope", engine: c, model: nil) {} else { XCTFail("bad model accepted") }
        // Not Pitwall's: goes to the agent as typed.
        XCTAssertNil(HarnessSlash.action("/compact", engine: c, model: nil))
        XCTAssertNil(HarnessSlash.action("/pr-review 12", engine: c, model: nil))
        XCTAssertNil(HarnessSlash.action("hello /new", engine: c, model: nil))
        // Codex gets only Pitwall's commands; Claude adds compact and its skills.
        let cs = session(c), xs = session(x)
        let loaded = [SlashCommand(name: "pr-review", description: "Review a PR", source: .user)]
        XCTAssertTrue(HarnessSlash.commands(for: cs, loaded: loaded).map(\.name).contains("pr-review"))
        XCTAssertTrue(HarnessSlash.commands(for: cs, loaded: loaded).map(\.name).contains("compact"))
        XCTAssertFalse(HarnessSlash.commands(for: xs, loaded: loaded).map(\.name).contains("pr-review"))
    }

    func testWallAgentModelAndEffort() {
        let claude = AgentKind.claude.command(task: "t", model: "opus", effort: "high") ?? ""
        XCTAssertTrue(claude.contains(" --model 'opus'") || claude.contains(" --model opus"), claude)
        XCTAssertTrue(claude.contains("--effort"), claude)
        let codex = AgentKind.codex.command(task: "t", model: "gpt-5.5", effort: "high") ?? ""
        XCTAssertTrue(codex.hasPrefix(CodexEngine.terminalCommand + " -m "), codex)
        XCTAssertTrue(codex.contains("model_reasoning_effort=high"), codex)
        XCTAssertEqual(AgentKind.codex.command(task: "t"), CodexEngine.terminalCommand + " t")
    }

    func testCodexNotificationOverridesAreLimitedToWarp() {
        let s = session(CodexEngine())
        let argv = s.engine.launch(s, resume: false).argv
        let overrides = ["-c", "plugins.warp@claude-code-warp.enabled=false",
                         "-c", "plugins.warp@codex-warp.enabled=false"]
        XCTAssertEqual(Array(argv.dropFirst()), ["app-server"] + overrides)
        XCTAssertEqual(CodexEngine.terminalCommand, (["codex"] + overrides).joined(separator: " "))
        XCTAssertFalse(AgentKind.claude.command(task: "check")?.contains("plugins.warp") == true)
        XCTAssertEqual(AgentKind.shell.command(task: "echo ok"), "echo ok")
    }

    func testClaudePermissionWaitsThenAnswers() throws {
        let s = session(ClaudeEngine())
        try replay("claude/04_permissions_allow_deny_always.jsonl", into: s) { $0["type"] as? String == "control_request" }
        XCTAssertEqual(s.state, .waiting)
        XCTAssertEqual(s.openAsks.count, 1)
        let ask = try XCTUnwrap(s.openAsks.first)
        XCTAssertEqual(ask.tool, "Bash")
        XCTAssertTrue(s.isInline(ask), "the approval shows in its tool row")
        XCTAssertEqual(s.activity?.verb, "Waiting for you")

        s.answer(ask.requestID, .allow)
        let reply = try XCTUnwrap(sent.last?["response"] as? [String: Any])
        XCTAssertEqual(reply["request_id"] as? String, ask.requestID)
        XCTAssertEqual((reply["response"] as? [String: Any])?["behavior"] as? String, "allow")
    }

    func testClaudeAlwaysAllowSendsOnlySessionRules() throws {
        let s = session(ClaudeEngine())
        let all = try rows("claude/04_permissions_allow_deny_always.jsonl")
        // Up to the third permission request (the "always" one).
        var seen = 0
        try replay("claude/04_permissions_allow_deny_always.jsonl", into: s) { m in
            if m["type"] as? String == "control_request" { seen += 1 }
            return seen == 3
        }
        XCTAssertFalse(all.isEmpty)
        let ask = try XCTUnwrap(s.openAsks.first)
        XCTAssertTrue(ask.canAlways)
        s.answer(ask.requestID, .allowAlways)
        let inner = try XCTUnwrap((sent.last?["response"] as? [String: Any])?["response"] as? [String: Any])
        let rules = try XCTUnwrap(inner["updatedPermissions"] as? [[String: Any]])
        XCTAssertFalse(rules.isEmpty)
        XCTAssertTrue(rules.allSatisfy { $0["type"] as? String == "addRules" && $0["destination"] as? String == "session" })
    }

    func testClaudePermissionsFullReplay() throws {
        let s = session(ClaudeEngine())
        try replay("claude/04_permissions_allow_deny_always.jsonl", into: s)
        XCTAssertEqual(asks(s).map(\.answer), [.allow, .deny, .allowAlways])
        XCTAssertEqual(s.state, .done)
        XCTAssertTrue(s.openAsks.isEmpty)
        XCTAssertTrue(texts(s).contains("DENIED"))
    }

    func testClaudeQuestionCard() throws {
        let s = session(ClaudeEngine())
        try replay("claude/12_ask_user_question.jsonl", into: s) { $0["type"] as? String == "control_request" }
        let ask = try XCTUnwrap(s.openAsks.first)
        XCTAssertTrue(ask.isQuestion)
        XCTAssertEqual(ask.questions?.first?.options.map(\.label), ["Red", "Blue"])
        XCTAssertEqual(s.activity?.verb, "Waiting for your answer")

        s.answerQuestions(ask.requestID, [ask.questions![0].id: ["Blue"]])
        let inner = try XCTUnwrap((sent.last?["response"] as? [String: Any])?["response"] as? [String: Any])
        XCTAssertEqual(inner["behavior"] as? String, "allow")
        let answers = (inner["updatedInput"] as? [String: Any])?["answers"] as? [String: String]
        XCTAssertEqual(answers, ["Which colour do you prefer?": "Blue"])
    }

    func testClaudeQuestionReplayKeepsTheAnswer() throws {
        let s = session(ClaudeEngine())
        try replay("claude/12_ask_user_question.jsonl", into: s)
        let ask = try XCTUnwrap(asks(s).first)
        XCTAssertEqual(ask.answers?["Which colour do you prefer?"], ["Blue"])
        XCTAssertEqual(texts(s).last, "Blue")
        XCTAssertEqual(s.state, .done)
    }

    func testClaudeSubagentNestsUnderItsCall() throws {
        let s = session(ClaudeEngine())
        try replay("claude/13_subagent.jsonl", into: s)
        let agentCall = try XCTUnwrap(s.items.first { if case .tool(let t) = $0.kind { return t.name == "Agent" }; return false })
        guard case .tool(let call) = agentCall.kind else { return XCTFail() }
        let sub = try XCTUnwrap(call.sub)
        XCTAssertEqual(sub.kind, "general-purpose")
        XCTAssertEqual(sub.status, .completed)
        XCTAssertEqual(call.status, .done)

        let steps = s.children(of: agentCall.id)
        XCTAssertTrue(steps.contains { if case .tool(let t) = $0.kind { return t.name == "Bash" }; return false })
        XCTAssertTrue(steps.contains { if case .assistant = $0.kind { return true }; return false })
        // Its steps aren't in the main transcript.
        XCTAssertFalse(s.items.contains { if case .tool(let t) = $0.kind { return t.name == "Bash" && $0.parent == nil }; return false })
        XCTAssertEqual(s.state, .done)
        XCTAssertFalse(s.runningSubagents)
    }

    func testClaudeSubagentKeepsTheChatWorking() throws {
        let s = session(ClaudeEngine())
        // Stop at the first turn's end: the subagent is still going.
        try replay("claude/13_subagent.jsonl", into: s) { $0["type"] as? String == "task_progress" || ($0["subtype"] as? String) == "task_progress" }
        XCTAssertTrue(s.runningSubagents)
        XCTAssertEqual(s.activity?.verb, "Delegating")
    }

    // MARK: Codex

    func testCodexApprovalWaitsThenAccepts() throws {
        let s = session(CodexEngine())
        try replay("codex/05_approvals_command_filechange.jsonl", into: s) { $0["method"] as? String == "item/commandExecution/requestApproval" }
        XCTAssertEqual(s.state, .waiting)
        let ask = try XCTUnwrap(s.openAsks.first)
        XCTAssertTrue(ask.summary.contains("touch cx_accept.txt"))
        s.answer(ask.requestID, .allow)
        XCTAssertEqual((sent.last?["result"] as? [String: Any])?["decision"] as? String, "accept")
    }

    func testCodexApprovalsFullReplay() throws {
        let s = session(CodexEngine())
        try replay("codex/05_approvals_command_filechange.jsonl", into: s)
        XCTAssertEqual(Array(asks(s).map(\.answer).prefix(3)), [.allow, .deny, .allowAlways])
        XCTAssertTrue(texts(s).contains("DECLINED"))
    }

    func testCodexSteerAndInterrupt() throws {
        let s = session(CodexEngine())
        try replay("codex/03_steer.jsonl", into: s)
        let ends = s.items.compactMap { if case .turnEnd(let t) = $0.kind { return t }; return nil }
        XCTAssertEqual(ends.map(\.interrupted), [false, true, false])
        XCTAssertTrue(texts(s).contains("STEERED"))
        XCTAssertEqual(texts(s).last, "PAPRIKA")
    }

    func testCodexQueuesWhileBusyThenSendsAsOneTurn() throws {
        let s = session(CodexEngine())
        let n = try replay("codex/02_thread_start_turn_stream.jsonl", into: s) { $0["method"] as? String == "turn/started" }
        XCTAssertEqual(s.state, .working)
        sent.removeAll()
        s.send("first follow-up")
        s.send("second follow-up")
        XCTAssertEqual(s.queued, ["first follow-up", "second follow-up"])
        XCTAssertTrue(sent.isEmpty, "nothing goes out while a turn runs")

        try replay("codex/02_thread_start_turn_stream.jsonl", into: s, from: n) { $0["method"] as? String == "turn/completed" }
        XCTAssertTrue(s.queued.isEmpty)
        let start = try XCTUnwrap(sent.first { $0["method"] as? String == "turn/start" })
        let input = ((start["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertEqual(input, "first follow-up\n\nsecond follow-up")
    }

    /// No recording has Codex asking with choices (it isn't on by default), so this
    /// one is built from the app-server schema (ToolRequestUserInputParams).
    func testCodexQuestionWithChoicesUsesTheCard() throws {
        let s = session(CodexEngine())
        try replay("codex/06_request_user_input_gpt-6-luna.jsonl", into: s) { $0["method"] as? String == "turn/started" }
        let request: [String: Any] = [
            "id": 7, "method": "item/tool/requestUserInput",
            "params": ["threadId": "t", "turnId": "u", "itemId": "i", "isBlocking": true,
                       "questions": [["id": "style", "header": "Naming", "question": "Which name style do you prefer?", "isOther": false,
                                      "options": [["label": "snake_case", "description": "words_like_this"],
                                                  ["label": "camelCase", "description": "wordsLikeThis"]]]]]]
        s.engine.ingest(tag: "o", json: request, session: s)
        let ask = try XCTUnwrap(s.openAsks.first)
        XCTAssertTrue(ask.isQuestion)
        XCTAssertEqual(ask.questions?.first?.options.map(\.label), ["snake_case", "camelCase"])
        XCTAssertEqual(ask.questions?.first?.allowsOther, false)
        XCTAssertEqual(s.state, .waiting)

        s.answerQuestions(ask.requestID, ["style": ["camelCase"]])
        let reply = try XCTUnwrap(sent.last)
        XCTAssertEqual(reply["id"] as? Int, 7)
        let answers = (reply["result"] as? [String: Any])?["answers"] as? [String: [String: [String]]]
        XCTAssertEqual(answers, ["style": ["answers": ["camelCase"]]])

        // As the log replays it: the card shows its answer and the turn goes on.
        s.engine.ingest(tag: "i", json: reply, session: s)
        XCTAssertTrue(s.openAsks.isEmpty)
        XCTAssertEqual(asks(s).first?.answers, ["style": ["camelCase"]])
        XCTAssertEqual(s.state, .working)
    }

    func testCodexQuestionAnsweredByTyping() throws {
        let s = session(CodexEngine())
        try replay("codex/06_request_user_input_gpt-6-luna.jsonl", into: s) { $0["method"] as? String == "turn/started" }
        s.engine.ingest(tag: "o", json: ["id": 8, "method": "item/tool/requestUserInput",
                                         "params": ["questions": [["id": "q", "header": "", "question": "Pick",
                                                                   "options": [["label": "A", "description": ""]]]]]], session: s)
        sent.removeAll()
        s.send("Something else entirely")
        XCTAssertEqual(((sent.last?["result"] as? [String: Any])?["answers"] as? [String: [String: [String]]]),
                       ["q": ["answers": ["Something else entirely"]]])
    }

    func testLoadoutChangeLeavesOneDivider() throws {
        let s = session(ClaudeEngine())
        try replay("claude/12_ask_user_question.jsonl", into: s) { $0["type"] as? String == "control_request" }
        XCTAssertEqual(s.state, .waiting)
        s.setModel("sonnet")
        s.setModel("haiku")   // replaces the note it just left
        s.setEffort("low")
        let notes = s.items.compactMap { if case .divider(let t) = $0.kind { return t }; return nil }
        XCTAssertEqual(notes, ["Model set to Haiku · from next turn", "Effort set to low · from next turn"])
        s.setEffort("low")    // no change, no note
        XCTAssertEqual(s.items.filter { if case .divider = $0.kind { return true }; return false }.count, 2)
    }

    // MARK: Rendering

    func testMessageBlocksSplitCodeFences() {
        let b = MessageText.blocks("Output:\n\n```text\ndone\n```\nAfter.")
        XCTAssertEqual(b, [.prose("Output:"), .code(language: "text", "done"), .prose("After.")])
        // Still streaming: an open fence runs to the end.
        XCTAssertEqual(MessageText.blocks("```swift\nlet x"), [.code(language: "swift", "let x")])
    }

    func testAgentReorderTarget() {
        // Three agents 50pt tall: A 0–50, B 50–100, C 100–150.
        let f: [String: CGRect] = ["A": CGRect(x: 0, y: 0, width: 200, height: 50),
                                   "B": CGRect(x: 0, y: 50, width: 200, height: 50),
                                   "C": CGRect(x: 0, y: 100, width: 200, height: 50)]
        let o = ["A", "B", "C"]
        XCTAssertEqual(HarnessSidebar.reorderTarget("A", pointerY: 30, order: o, frames: f), 0)   // not past B's middle
        XCTAssertEqual(HarnessSidebar.reorderTarget("A", pointerY: 80, order: o, frames: f), 1)   // past B
        XCTAssertEqual(HarnessSidebar.reorderTarget("A", pointerY: 140, order: o, frames: f), 2)  // past C: last
        XCTAssertEqual(HarnessSidebar.reorderTarget("C", pointerY: 10, order: o, frames: f), 0)   // above A: first
        XCTAssertEqual(HarnessSidebar.reorderTarget("C", pointerY: 60, order: o, frames: f), 1)   // between A and B
    }

    func testMessageBlocksMarkdown() {
        typealias Item = MessageText.ListItem
        let md = """
        ## How it would work
        Intro with **bold**.
        - one
          wrapped
        - [x] done
            - nested
        1. first
        2) second
        > quoted
        > more
        ---
        | Name | Size |
        |------|-----:|
        | a | 1 |
        | b | 2 |
        """
        XCTAssertEqual(MessageText.blocks(md), [
            .heading(2, "How it would work"),
            .prose("Intro with **bold**."),
            .list([Item(indent: 0, marker: .bullet, text: "one wrapped"),
                   Item(indent: 0, marker: .task(true), text: "done"),
                   Item(indent: 2, marker: .bullet, text: "nested"),
                   Item(indent: 0, marker: .number(1), text: "first"),
                   Item(indent: 0, marker: .number(2), text: "second")]),
            .quote("quoted\nmore"),
            .rule,
            .table(header: ["Name", "Size"], rows: [["a", "1"], ["b", "2"]]),
        ])
        // Not headings, rules or lists: hashtags, a lone dash, "1.5 hours".
        XCTAssertEqual(MessageText.blocks("#tag here\n1.5 hours -- ok"), [.prose("#tag here\n1.5 hours -- ok")])
        // A table without its |---| line yet (still streaming) is prose.
        XCTAssertEqual(MessageText.blocks("| a | b |"), [.prose("| a | b |")])
    }
}

extension HarnessReplayTests {
    func testReviewerIsOptInAndSandboxRemainsOn() throws {
        for mode in ["untrusted", "on-request", "auto_review", "read-only", "unknown"] {
            let reviewer = mode == "auto_review" ? "auto_review" : "user"
            XCTAssertEqual(CodexEngine.policy(mode)["approvalsReviewer"] as? String, reviewer)
            let turn = CodexEngine.turnPolicy(mode)
            XCTAssertEqual(turn["approvalsReviewer"] as? String, reviewer)
            let sandbox = try XCTUnwrap(turn["sandboxPolicy"] as? [String: Any])
            XCTAssertEqual(sandbox["type"] as? String, mode == "read-only" ? "readOnly" : "workspaceWrite")
            if mode == "auto_review" {
                XCTAssertEqual(turn["approvalPolicy"] as? String, "on-request")
                XCTAssertEqual(sandbox["networkAccess"] as? Bool, false)
            }
        }
    }

    func testConcurrentConnectors() throws {
        let s = session(CodexEngine())
        s.setState(.working)
        for (index, name) in ["mcp__claude-in-chrome__navigate", "mcp__linear__list_issues",
                              "mcp__linear__search_issues", "Shell", "mcp__pitwall__open"].enumerated() {
            s.append(ChatItem(id: String(index), kind: .tool(ToolCall(name: name, summary: "Notion"))))
        }
        XCTAssertEqual(s.connectors.map(\.name), ["Linear", "Chrome"])
        XCTAssertEqual(s.connectors.first?.action, "Searching issues")
        XCTAssertEqual(s.connectors.first?.itemID, "2")
        s.setState(.done)
        XCTAssertTrue(s.connectors.isEmpty)
        let dynamic = try XCTUnwrap(CodexEngine.toolCall(["type": "dynamicToolCall", "namespace": "notion", "tool": "get_page"]))
        XCTAssertEqual(ConnectorUse(dynamic, itemID: "d")?.name, "Notion")
    }

    @MainActor func testLongEffortPickerAndTimer() {
        // Efforts are a vertical list now (any count fits); the sidebar and environment helpers:
        XCTAssertTrue(TileRow.looksLikeCommit("e48df67"))
        XCTAssertFalse(TileRow.looksLikeCommit("feature/sidebar"))
        XCTAssertFalse(TileRow.looksLikeCommit("main"))
        XCTAssertEqual(EnvironmentCard.baseLabel("origin/main"), "main (remote)")
        XCTAssertEqual(EnvironmentCard.baseLabel("main"), "main")
        XCTAssertEqual(ChatPane.prettyModel("gpt-6.3-astra"), "GPT-6.3 Astra")
        XCTAssertEqual(ElapsedText.format(39200), "10h 53m 20s")
    }

    func testPersistentTurnResumesWithOriginalClock() {
        let engine = CodexEngine()
        let s = session(engine)
        engine.ingest(tag: "i", json: ["method": "turn/start", "params": ["effort": "persistent"]], session: s)
        engine.ingest(tag: "o", json: ["method": "turn/started", "params": ["turn": ["id": "turn", "startedAt": 1700000000.0]]], session: s)
        XCTAssertEqual(s.turnEffort, "persistent")
        XCTAssertEqual(s.turnStartedAt, Date(timeIntervalSince1970: 1700000000))
        s.setState(.done)
        XCTAssertNil(s.turnEffort)
    }
}

extension HarnessReplayTests {
    func testImageReadPreviewsOnlyCompletedImages() throws {
        let path = "/tmp/first folder/screen.png"
        var call = try XCTUnwrap(CodexEngine.toolCall(["type": "imageView", "path": path]))
        XCTAssertEqual(call.summary, "screen.png")
        XCTAssertNil(call.imageURL(cwd: nil))
        call.status = .done
        XCTAssertEqual(call.imageURL(cwd: nil)?.path, path)
        call.readPath = "relative/screen.JPG"
        XCTAssertNil(call.imageURL(cwd: nil))
        XCTAssertEqual(call.imageURL(cwd: "/tmp/project")?.path, "/tmp/project/relative/screen.JPG")
        call.status = .denied
        XCTAssertNil(call.imageURL(cwd: "/tmp/project"))
        call.status = .done
        call.readPath = "/tmp/script.swift"
        XCTAssertNil(call.imageURL(cwd: nil))
    }
}
