import XCTest
@testable import Pitwall

/// "Send now" and Stop sometimes did nothing in Claude chats. Claude Code reports
/// background Bash commands as tasks, and every task kept the chat "working"
/// after its turn ended: Stop then interrupted a turn that wasn't running (Claude
/// acks and nothing happens), and messages, Send now included, waited in a
/// queue that only a turn's end sends.
final class ClaudeStopTests: XCTestCase {
    private var sent: [[String: Any]] = []

    private func session() -> HarnessSession {
        let s = HarnessSession(record: HarnessSessionRecord(agentID: "a-test"), boardID: "b-test", engine: ClaudeEngine())
        s.outputSink = { [unowned self] out in
            for d in out {
                if let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { sent.append(o) }
            }
        }
        s.running = true
        return s
    }

    private func feed(_ s: HarnessSession, _ tag: Character, _ o: [String: Any]) { s.engine.ingest(tag: tag, json: o, session: s) }

    private func userSent(_ s: HarnessSession, _ text: String) {
        feed(s, "i", ["type": "user", "message": ["role": "user", "content": text]])
    }

    /// A turn that starts something (`type`: local_bash or local_agent) and ends while it runs.
    private func turnStarting(_ type: String, in s: HarnessSession) {
        userSent(s, "go")
        feed(s, "o", ["type": "assistant", "message": ["content": [
            ["type": "tool_use", "id": "toolu_1", "name": type == "local_bash" ? "Bash" : "Task",
             "input": ["command": "until [ -f ready ]; do sleep 15; done", "run_in_background": true, "description": "Wait for the handoff"]],
        ]]])
        feed(s, "o", ["type": "system", "subtype": "task_started", "task_id": "b1", "tool_use_id": "toolu_1",
                      "description": "Wait for the handoff", "task_type": type, "is_backgrounded": true])
        feed(s, "o", ["type": "user", "message": ["content": [
            ["type": "tool_result", "tool_use_id": "toolu_1", "content": "Command running in background with ID: b1."],
        ]]])
        feed(s, "o", ["type": "result", "subtype": "success", "result": "Started the wait."])
    }

    private func controls(_ subtype: String) -> [[String: Any]] {
        sent.compactMap { o in
            guard o["type"] as? String == "control_request", let r = o["request"] as? [String: Any],
                  r["subtype"] as? String == subtype else { return nil }
            return r
        }
    }

    private var userLines: [String] {
        sent.compactMap { o in
            guard o["type"] as? String == "user", let m = o["message"] as? [String: Any] else { return nil }
            return m["content"] as? String
        }
    }

    func testBackgroundCommandDoesntKeepTheChatWorking() {
        let s = session()
        turnStarting("local_bash", in: s)
        XCTAssertEqual(s.state, .done)
        XCTAssertFalse(s.engine.turnRunning)
        XCTAssertEqual(s.runningTaskIDs, ["b1"])
    }

    func testMessageAfterTheTurnGoesAtOnce() {
        let s = session()
        turnStarting("local_bash", in: s)
        s.send("next")
        XCTAssertEqual(s.queued, [])
        XCTAssertEqual(userLines, ["next"])
    }

    func testStopBetweenTurnsStopsWhatsStillRunning() {
        let s = session()
        turnStarting("local_agent", in: s)
        XCTAssertEqual(s.state, .working, "a subagent still keeps the chat working")
        s.interrupt()
        XCTAssertEqual(controls("interrupt").count, 0, "no turn to interrupt")
        XCTAssertEqual(controls("stop_task").map { $0["task_id"] as? String }, ["b1"])
    }

    func testSendNowBetweenTurnsSendsWithoutStoppingTheSubagent() {
        let s = session()
        turnStarting("local_agent", in: s)
        s.queued = ["also this"]
        s.sendQueuedNow(0)
        XCTAssertTrue(controls("stop_task").isEmpty)
        XCTAssertTrue(controls("interrupt").isEmpty)
        XCTAssertEqual(userLines, ["also this"])
    }

    func testStopAndSendNowDuringATurn() {
        let s = session()
        userSent(s, "go")
        XCTAssertTrue(s.engine.turnRunning)
        s.send("later")
        XCTAssertEqual(s.queued, ["later"], "mid-turn messages still wait for the turn")
        s.sendQueuedNow(0)
        XCTAssertEqual(controls("interrupt").count, 1)
        XCTAssertEqual(s.queued, ["later"], "held until the interrupted turn ends")
        feed(s, "o", ["type": "result", "subtype": "error_during_execution"])
        XCTAssertEqual(userLines, ["later"])
        XCTAssertEqual(s.queued, [])
    }

    /// Claude sends no result after a task the user stopped: the chat mustn't
    /// wait for one (it then queued every message and ignored Stop).
    func testStoppedTaskDoesntStartATurn() {
        let s = session()
        turnStarting("local_agent", in: s)
        s.interrupt()
        feed(s, "o", ["type": "system", "subtype": "task_updated", "task_id": "b1", "patch": ["status": "killed"]])
        feed(s, "o", ["type": "system", "subtype": "task_notification", "task_id": "b1", "tool_use_id": "toolu_1", "status": "stopped"])
        XCTAssertFalse(s.engine.turnRunning)
        XCTAssertEqual(s.state, .idle)
        s.send("next")
        XCTAssertEqual(s.queued, [])
        XCTAssertEqual(userLines, ["next"])
    }

    /// A finished task's report starts a turn; so does Claude starting to answer on its own.
    func testReportsAndSelfStartedTurnsCount() {
        let s = session()
        turnStarting("local_bash", in: s)
        feed(s, "o", ["type": "system", "subtype": "task_notification", "task_id": "b1", "tool_use_id": "toolu_1", "status": "completed"])
        XCTAssertTrue(s.engine.turnRunning)
        feed(s, "o", ["type": "result", "subtype": "success"])
        XCTAssertFalse(s.engine.turnRunning)
        feed(s, "o", ["type": "stream_event", "event": ["type": "message_start"]])
        XCTAssertTrue(s.engine.turnRunning)
        XCTAssertEqual(s.state, .working)
    }

    func testEngineRestartEndsTheTurn() {
        let s = session()
        userSent(s, "go")
        feed(s, "m", ["exit": 143])
        XCTAssertFalse(s.engine.turnRunning)
    }

    /// The CLI echo of what Pitwall sent, then Claude's ack (as the log has them).
    private func interruptAcked(_ s: HarnessSession, _ rid: String) {
        feed(s, "i", ["type": "control_request", "request_id": rid, "request": ["subtype": "interrupt"]])
        feed(s, "o", ["type": "control_response", "response": ["subtype": "success", "request_id": rid, "response": ["still_queued": []]]])
    }

    private func afterGrace() {
        let e = expectation(description: "grace")
        DispatchQueue.main.asyncAfter(deadline: .now() + ClaudeEngine.interruptGrace + 0.1) { e.fulfill() }
        wait(for: [e], timeout: ClaudeEngine.interruptGrace + 2)
    }

    /// Issue #8: the chat thought a turn was running after its last result (a
    /// background subagent streamed on). Stop sent interrupts that Claude acked
    /// with no result, so the chat stayed working and Send now only queued.
    func testInterruptNoTurnAnswersEndsTheTurn() {
        ClaudeEngine.interruptGrace = 0.2
        let s = session()
        turnStarting("local_agent", in: s)
        feed(s, "o", ["type": "stream_event", "event": ["type": "message_start"]])
        XCTAssertTrue(s.engine.turnRunning)
        s.send("also this")
        XCTAssertEqual(s.queued, ["also this"])
        s.interrupt()
        XCTAssertEqual(controls("interrupt").count, 1)
        feed(s, "o", ["type": "system", "subtype": "task_updated", "task_id": "b1", "patch": ["status": "killed"]])
        feed(s, "o", ["type": "system", "subtype": "task_notification", "task_id": "b1", "tool_use_id": "toolu_1", "status": "stopped"])
        interruptAcked(s, "pw-1")
        XCTAssertEqual(s.state, .working, "waits a moment for the interrupted turn's result")
        afterGrace()
        XCTAssertFalse(s.engine.turnRunning)
        XCTAssertEqual(s.state, .idle)
        XCTAssertEqual(s.queued, [])
        XCTAssertEqual(userLines, ["also this"], "what was queued goes")
        s.send("next")
        XCTAssertEqual(userLines, ["also this", "next"])
    }

    /// A real turn's result follows the ack at once; the grace check then does nothing.
    func testInterruptedTurnStillEndsByItsResult() {
        ClaudeEngine.interruptGrace = 0.2
        let s = session()
        userSent(s, "go")
        s.send("later")
        interruptAcked(s, "pw-2")
        feed(s, "o", ["type": "result", "subtype": "error_during_execution"])
        XCTAssertEqual(userLines, ["later"])
        userSent(s, "later")
        XCTAssertTrue(s.engine.turnRunning)
        afterGrace()
        XCTAssertTrue(s.engine.turnRunning, "the next turn isn't cut short")
        XCTAssertEqual(s.state, .working)
        XCTAssertEqual(userLines, ["later"])
    }

    /// A chat already stuck when Pitwall updates: its log ends in acked interrupts, and replaying it frees the chat.
    func testReplayedLogEndingInAckedInterruptsIsIdle() {
        ClaudeEngine.interruptGrace = 0.2
        let s = session()
        userSent(s, "go")
        interruptAcked(s, "pw-3")
        interruptAcked(s, "pw-4")
        afterGrace()
        XCTAssertFalse(s.engine.turnRunning)
        XCTAssertEqual(s.state, .idle)
    }

    // MARK: Sidebar and stale tasks

    func testSidebarListsSubagentsAndRunningBackgroundCommands() {
        let s = session()
        turnStarting("local_agent", in: s)
        XCTAssertEqual(s.sidebarSubagents.map(\.id), ["toolu_1"])
        XCTAssertFalse(s.sidebarSubagents[0].sub.shell)
        var agent = HarnessAgent(name: "Researcher", engine: .claude)
        XCTAssertEqual(s.sidebarSubagents[0].sub.sidebarProvider(for: agent)?.name, "Claude Code")
        agent.local = LocalModel(model: "local")
        XCTAssertEqual(s.sidebarSubagents[0].sub.sidebarProvider(for: agent)?.name, "Ollama")

        let b = session()
        turnStarting("local_bash", in: b)
        XCTAssertEqual(b.sidebarSubagents.map(\.id), ["toolu_1"], "a running background command shows")
        XCTAssertTrue(b.sidebarSubagents[0].sub.background)
        XCTAssertNil(b.sidebarSubagents[0].sub.sidebarProvider(for: agent))
        feed(b, "o", ["type": "system", "subtype": "task_notification", "task_id": "b1", "tool_use_id": "toolu_1", "status": "completed"])
        XCTAssertTrue(b.sidebarSubagents.isEmpty, "a finished background command leaves the sidebar")
    }

    func testForegroundCommandIsNotListed() {
        let s = session()
        userSent(s, "go")
        feed(s, "o", ["type": "assistant", "message": ["content": [
            ["type": "tool_use", "id": "toolu_2", "name": "Bash", "input": ["command": "make", "description": "Build"]],
        ]]])
        feed(s, "o", ["type": "system", "subtype": "task_started", "task_id": "b2", "tool_use_id": "toolu_2",
                      "description": "Build", "task_type": "local_bash", "is_backgrounded": false])
        XCTAssertTrue(s.sidebarSubagents.isEmpty)
    }

    func testEngineRestartEndsTasksThatNeverReported() {
        let s = session()
        turnStarting("local_bash", in: s)
        feed(s, "m", ["start": "2026-12-15T00:00:00Z"])
        guard case .tool(let t) = s.item("toolu_1")?.kind else { return XCTFail() }
        XCTAssertEqual(t.sub?.status, .stopped)
        XCTAssertTrue(s.sidebarSubagents.isEmpty)
    }
}
