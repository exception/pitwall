import XCTest
@testable import Pitwall

@MainActor
final class WorkspaceReleaseTests: XCTestCase {
    func testOldWorkspaceInheritsAndOverrideIsLocal() throws {
        let raw = try Wire.encoder.encode(Board(name: "Old"))
        let old = try Wire.decoder.decode(Board.self, from: raw)
        XCTAssertNil(old.workspace)
        var copy = old
        copy.workspace = WorkspaceOptions(provider: .codex, claude: LoadoutFields(model: "sonnet"), codeWorktree: false)
        let new = try Wire.decoder.decode(Board.self, from: Wire.encoder.encode(copy))
        XCTAssertEqual(new.options.provider, .codex)
        XCTAssertEqual(new.options.codeWorktree, false)
        XCTAssertEqual(new.options.loadout(.claude, common: .init(instructions: "Check")).instructions, "Check")
        XCTAssertEqual(new.options.loadout(.claude, common: nil).model, "sonnet")
        XCTAssertNil(new.options.loadout(.codex, common: nil).model)
        XCTAssertNil(old.options.loadout(.claude, common: nil).model)
    }

    func testWorkspaceDefaultsFollowTheBoardAndStayProviderSpecific() throws {
        let store = Store.shared
        let one = store.addBoard(name: "Workspace one", root: "/tmp", switchTo: false)
        let two = store.addBoard(name: "Workspace two", root: "/tmp", switchTo: false)
        store.update(one.id) { board in
            board.workspace = WorkspaceOptions(provider: .codex,
                                               claude: LoadoutFields(model: "sonnet", permissionMode: "plan"),
                                               codex: LoadoutFields(model: "gpt-custom", effort: "high", permissionMode: "read-only"),
                                               codeWorktree: true, prefix: "dev/", test: "printf ok")
        }
        store.update(two.id) { $0.workspace = WorkspaceOptions(provider: .claude, codeWorktree: false) }
        let model = AppModel()
        model.boardID = one.id
        XCTAssertEqual(model.dispatchAgent, .codex)
        XCTAssertTrue(model.dispatchWorktree)
        let id = try XCTUnwrap(model.newChat())
        let r = try XCTUnwrap(model.harness.session(id))
        XCTAssertEqual(model.harness.agent(r.agentID)?.engine, .codex)
        let s = HarnessSession(record: r, boardID: one.id, engine: CodexEngine())
        XCTAssertEqual(s.chosenModel, "gpt-custom")
        XCTAssertEqual(s.chosenEffort, "high")
        XCTAssertEqual(s.chosenPermissionMode, "read-only")
        s.updateRecord { $0.model = "override" }
        XCTAssertEqual(s.chosenModel, "override")
        model.boardID = two.id
        XCTAssertEqual(model.dispatchAgent, .claude)
        XCTAssertFalse(model.dispatchWorktree)
        XCTAssertNil(model.board.options.test)
        XCTAssertEqual(s.record?.cwd, "/tmp")
        XCTAssertEqual(s.chosenModel, "override")
        XCTAssertTrue(store.checkpoint(one.id))
        let data = try Data(contentsOf: PitwallPaths.boardsDir.appendingPathComponent(one.id + ".json"))
        let saved = try Wire.decoder.decode(Board.self, from: data)
        XCTAssertEqual(saved.options.test, "printf ok")
        XCTAssertEqual(saved.harness?.session(id)?.model, "override")
    }

    func testReviewGroupingRequiresAnEditOrDelegation() {
        var h = HarnessData()
        let id = h.addAgent(engine: .claude)
        let chat = HarnessSessionRecord(agentID: id)
        h.sessions.append(chat)
        let b = Store.shared.addBoard(name: "Triage", root: nil, switchTo: false)
        Store.shared.update(b.id) { $0.harness = h }
        let s = HarnessSession(record: chat, boardID: b.id, engine: ClaudeEngine())
        s.workflow.live = true
        s.setState(.working)
        s.append(.init(id: "a", kind: .assistant("Hello")))
        s.setState(.done)
        XCTAssertNil(s.record?.reviewPending)
        s.setState(.working)
        var call = ToolCall(name: "Edit", summary: "Change", result: "OK", status: .done)
        call.diffs = [.whole(path: "Hello", "Hello", kind: .add)]
        s.append(.init(id: "b", kind: .tool(call)))
        s.setState(.done)
        XCTAssertEqual(s.record?.reviewPending, true)
    }

    func testBranchRefInput() {
        for good in ["HEAD", "release/0.3.0", "origin/main", "dev/erik-1"] { XCTAssertTrue(WorkspaceOptions.validRef(good)) }
        for bad in ["-d", ".secret", "--orphan", "a..b", "x//f", "v.lock", "a b", "main\n", "x:1"] { XCTAssertFalse(WorkspaceOptions.validRef(bad), bad) }
    }

    func testCrossProviderPermissions() {
        XCTAssertEqual(AgentAccess.bounded("auto", by: AgentAccess("read-only"), for: .claude), "plan")
        XCTAssertEqual(AgentAccess.bounded(nil, by: AgentAccess("plan"), for: .codex), "read-only")
        XCTAssertEqual(AgentAccess.bounded("auto_review", by: .ask, for: .codex), "untrusted")
        XCTAssertEqual(AgentAccess.bounded("on-request", by: .edits, for: .codex), "untrusted")
        XCTAssertEqual(AgentAccess.bounded("plan", by: .automatic, for: .claude), "plan")
        XCTAssertEqual(AgentAccess.bounded("acceptEdits", by: .edits, for: .claude), "acceptEdits")
        XCTAssertNil(AgentAccess.bounded(nil, by: nil, for: .codex))
    }

    func testDelegationFollowsLiveParentAndProviderDefaultsThroughRestart() throws {
        let store = Store.shared
        let b = store.addBoard(name: "Delegation", root: nil, switchTo: false)
        var h = HarnessData()
        let claude = h.addAgent(engine: .claude)
        h.sessions = [HarnessSessionRecord(id: "parent", agentID: claude)]
        h.defaults = LoadoutFields(permissionMode: "plan")
        let kid = try XCTUnwrap(h.delegate(from: "parent", engine: .codex, task: "Review", cwd: "/tmp",
                                           branch: nil, model: nil, effort: nil, ceiling: .ask))
        let grand = try XCTUnwrap(h.delegate(from: kid, engine: .claude, task: "Test", cwd: "/tmp",
                                             branch: nil, model: nil, effort: nil))
        let review = try XCTUnwrap(h.delegate(from: "parent", engine: .codex, task: "Opinion", cwd: "/tmp",
                                              branch: nil, model: nil, effort: nil, ceiling: .read))
        let options = WorkspaceOptions(claude: LoadoutFields(permissionMode: "default"),
                                       codex: LoadoutFields(permissionMode: "auto_review"))
        store.update(b.id) { $0.workspace = options; $0.harness = h }
        let parent = HarnessSession(record: h.sessions[0], boardID: b.id, engine: ClaudeEngine())
        let child = HarnessSession(record: try XCTUnwrap(h.session(kid)), boardID: b.id, engine: CodexEngine())
        let nested = HarnessSession(record: try XCTUnwrap(h.session(grand)), boardID: b.id, engine: ClaudeEngine())
        let fixed = HarnessSession(record: try XCTUnwrap(h.session(review)), boardID: b.id, engine: CodexEngine())
        XCTAssertEqual(child.chosenPermissionMode, "untrusted")
        XCTAssertEqual(nested.chosenPermissionMode, "default")
        store.update(b.id) { $0.workspace?.claude?.permissionMode = "auto" }
        XCTAssertEqual(child.permissionCeiling, .automatic)
        XCTAssertEqual(child.chosenPermissionMode, "auto_review")
        XCTAssertEqual(nested.chosenPermissionMode, "auto")
        XCTAssertEqual(fixed.chosenPermissionMode, "read-only")
        let board = try XCTUnwrap(store.board(b.id))
        let restored = try Wire.decoder.decode(Board.self, from: Wire.encoder.encode(board))
        XCTAssertEqual(restored.harness?.permissionMode(of: kid, options: restored.options), "auto_review")
        XCTAssertEqual(restored.harness?.permissionMode(of: grand, options: restored.options), "auto")
        parent.setPermissionMode("plan")
        XCTAssertEqual(child.chosenPermissionMode, "read-only")
        XCTAssertEqual(nested.chosenPermissionMode, "plan")
        parent.setPermissionMode("auto")
        XCTAssertEqual(child.chosenPermissionMode, "auto_review")
        parent.setPermissionMode("default")
        XCTAssertEqual(child.chosenPermissionMode, "untrusted")
        parent.setPermissionMode("auto")
        child.setPermissionMode("read-only")
        parent.setPermissionMode("default")
        parent.setPermissionMode("auto")
        XCTAssertEqual(child.chosenPermissionMode, "read-only")
        XCTAssertEqual(nested.chosenPermissionMode, "plan")
        XCTAssertEqual(fixed.chosenPermissionMode, "read-only")
    }

    func testCodexAutoDefaultMapsToClaudeAndKeepsSameProviderVariant() throws {
        var h = HarnessData()
        let codex = h.addAgent(engine: .codex)
        h.sessions = [HarnessSessionRecord(id: "source", agentID: codex)]
        let options = WorkspaceOptions(claude: LoadoutFields(permissionMode: "default"),
                                       codex: LoadoutFields(permissionMode: "on-request"))
        let cross = try XCTUnwrap(h.delegate(from: "source", engine: .claude, task: "Review", cwd: "/tmp",
                                             branch: nil, model: nil, effort: nil))
        let same = try XCTUnwrap(h.delegate(from: "source", engine: .codex, task: "Test", cwd: "/tmp",
                                            branch: nil, model: nil, effort: nil))
        XCTAssertEqual(h.permissionMode(of: cross, options: options), "auto")
        XCTAssertEqual(h.permissionMode(of: same, options: options), "on-request")
        h.sessions[0].delegation = ChatDelegation(parentID: cross, branch: nil)
        XCTAssertEqual(h.permissionMode(of: cross, options: options), "plan")
        h.sessions.removeFirst()
        XCTAssertEqual(h.permissionMode(of: same, options: options), "untrusted")
    }

    func testAtomicReportReplayAndAcknowledgement() throws {
        var h = HarnessData()
        let agent = h.addAgent(engine: .claude)
        let parent = HarnessSessionRecord(agentID: agent)
        h.sessions.append(parent)
        let child = try XCTUnwrap(h.delegate(from: parent.id, engine: .codex, task: "Write", cwd: "/tmp", branch: nil, model: nil, effort: nil, ceiling: .read))
        let report = PendingReport(id: "\(child)-15", child: child, message: "Done")
        h.stage(report, through: 15, parent: parent.id)
        h = try Wire.decoder.decode(HarnessData.self, from: Wire.encoder.encode(h))
        h.stage(report, through: 15, parent: parent.id)
        XCTAssertEqual(h.session(parent.id)?.pendingReports, [report])
        XCTAssertEqual(h.session(child)?.permissionCeiling, .read)
        XCTAssertEqual(h.session(child)?.delegation?.reportedThrough, 15)
        let text = CanvasController.format(AgentMessage(from: child, fromName: "Codex", text: report.message), reportID: report.id)
        XCTAssertEqual(WallMessage(text)?.text, "Done")
        XCTAssertTrue(report.included(in: "Queued\n\n" + text))
        XCTAssertFalse(report.included(in: "Done"))
        let b = Store.shared.addBoard(name: "Delivery", root: nil, switchTo: false)
        Store.shared.update(b.id) { $0.harness = h }
        let s = HarnessSession(record: parent, boardID: b.id, engine: ClaudeEngine())
        s.append(.init(id: "in", kind: .user(text)))
        XCTAssertNil(s.record?.pendingReports)
    }

    func testChildTraversalAndSnooze() throws {
        var h = HarnessData()
        let a = h.addAgent(engine: .claude)
        let p = HarnessSessionRecord(agentID: a)
        h.sessions.append(p)
        let child = try XCTUnwrap(h.delegate(from: p.id, engine: .codex, task: "A", cwd: "/tmp", branch: nil, model: nil, effort: nil))
        let grandchild = try XCTUnwrap(h.delegate(from: child, engine: .claude, task: "B", cwd: "/tmp", branch: nil, model: nil, effort: nil))
        XCTAssertEqual(h.descendants(p.id).map(\.id), [child, grandchild])
        h.sessions[1].snoozedUntil = .distantFuture
        XCTAssertTrue(h.sessions[1].isSnoozed)
        XCTAssertNil(h.sidebarChildren[p.id])
        h.sessions[1].state = .error
        XCTAssertFalse(h.sessions[1].isSnoozed)
        h.sessions[1].state = .waiting
        XCTAssertFalse(h.sessions[1].isSnoozed)
        h.sessions[1].state = .done
        h.sessions[1].snoozedUntil = .distantPast
        h.sessions[1].reviewPending = true
        let groups = ChatSection.groups(h.sessions, excluding: [grandchild], smart: true)
        XCTAssertEqual(groups.map(\.id), ["review"])
        XCTAssertEqual(groups.first?.chats.map(\.id), [child])
    }

    func testTransferExcludesReasoningAndPreservesFollowup() {
        let messages: [ChatItem] = [
            .init(id: "1", kind: .user("Original\n\nAttached:\n- /private/path.png")),
            .init(id: "2", kind: .thinking("private")),
            .init(id: "3", kind: .assistant("private"), parent: "child"),
            .init(id: "4", kind: .tool(ToolCall(name: "Read", summary: "private", result: "private", status: .done))),
            .init(id: "5", kind: .assistant(String(repeating: "Z", count: 400))),
            .init(id: "6", kind: .user("Continue"))
        ]
        let history = ConversationTransfer.history(messages, limit: 128)
        XCTAssertLessThanOrEqual(history.count, 128)
        XCTAssertTrue(history.contains("Original"))
        XCTAssertTrue(history.contains("Continue"))
        XCTAssertFalse(history.contains("private"))
        var transfer = ConversationTransfer(source: "a", title: "Project", context: history)
        let prompt = String(repeating: "next ", count: 500)
        XCTAssertEqual(ConversationTransfer.visiblePrompt(transfer.prompt(prompt)), prompt)
        XCTAssertEqual(PromptHistory.entries([.init(id: "linked", kind: .user(transfer.prompt("Next")))]), ["Next"])
        transfer.sent = true
        XCTAssertEqual(transfer.prompt(prompt), prompt)
    }

    func testMentions() {
        XCTAssertEqual(ComposerMentions.destination("@codex Review branch")?.1, "Review branch")
        XCTAssertEqual(ComposerMentions.destination("@Claude Test")?.0, .claude)
        XCTAssertNil(ComposerMentions.destination("send to @codex"))
        XCTAssertEqual(MentionPicker.query("see @file")?.text, "file")
        XCTAssertNil(MentionPicker.query("!cat @file"))
        XCTAssertNil(MentionPicker.query("me@example.com"))
    }

    func testWorkflowsBranchJoinPauseAndReplay() throws {
        let template = TeamWorkflow.template(test: "true")
        XCTAssertNil(template.problem)
        let s = template.steps
        var run = TeamRun(workflow: template, cwd: "/tmp", task: "Build")
        XCTAssertEqual(run.next(s[0]), .running)
        XCTAssertNil(run.next(s[1]))
        run.results[s[0].id] = .init(status: .succeeded, output: "Plan details")
        XCTAssertTrue(run.prompt(for: s[1]).contains("Plan details"))
        run.results[s[1].id] = .init(status: .succeeded)
        XCTAssertEqual(run.next(s[2]), .running)
        XCTAssertEqual(run.next(s[3]), .running)
        run.results[s[2].id] = .init(status: .succeeded)
        XCTAssertNil(run.next(s[4]))
        run.results[s[3].id] = .init(status: .failed)
        run = try Wire.decoder.decode(TeamRun.self, from: Wire.encoder.encode(run))
        XCTAssertNil(run.next(s[3]))
        XCTAssertEqual(run.next(s[4]), .skipped)
        var onFailure = s[4]
        onFailure.condition = .failure
        XCTAssertEqual(run.next(onFailure), .approval)
        run.paused = true
        XCTAssertNil(run.next(onFailure))
        run.paused = false
        run.results[s[3].id] = .init(status: .succeeded)
        XCTAssertEqual(run.next(s[4]), .approval)
        run.results[s[4].id] = .init(status: .approval)
        XCTAssertTrue(run.needsUser)
        XCTAssertFalse(run.finished)
    }

    func testGraphEditingAndCycles() {
        var graph = TeamWorkflow.template(test: "true")
        let first = graph.steps.first!.id, last = graph.steps.last!.id
        graph.connect(last, first)
        XCTAssertNotNil(graph.problem)
        graph.connect(last, first)
        XCTAssertNil(graph.problem)
        graph.remove(first)
        XCTAssertNil(graph.problem)
        XCTAssertTrue(graph.steps.first!.inputs.isEmpty)
        XCTAssertNil(TeamWorkflow.template(test: nil).problem)
        XCTAssertEqual(TeamWorkflow.template(test: nil).steps[3].prompt, "git diff --check")
        graph.steps[0].prompt = ""
        XCTAssertNotNil(graph.problem)
        XCTAssertEqual(HarnessSlash.action("/workflow Build", engine: ClaudeEngine(), model: nil), .workflow("build"))
    }

    func testCommandsAndHumanGate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = Store.shared.addBoard(name: "Gate", root: dir.path, switchTo: false)
        let before = TeamStep(kind: .shell, title: "Before", prompt: "printf hello", position: .zero)
        let gate = TeamStep(kind: .gate, title: "Approve", prompt: "Continue?", position: .zero, inputs: [before.id])
        let after = TeamStep(kind: .shell, title: "After", prompt: "printf ok >> passed", position: .zero, inputs: [gate.id])
        let runner = TeamRunner()
        runner.run(.init(steps: [before, gate, after]), task: "Test", on: board)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            runner.tick()
            if Store.shared.board(board.id)?.teamRun?.needsUser == true { break }
        }
        XCTAssertEqual(Store.shared.board(board.id)?.teamRun?.results[gate.id]?.status, .approval)
        let url = dir.appendingPathComponent("passed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        runner.change(board.id) { $0.results[gate.id] = .init(status: .succeeded) }
        for _ in 0..<100 {
            runner.tick()
            if Store.shared.board(board.id)?.teamRun?.finished == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        runner.tick()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "ok")
    }

    func testGitReviewIncludesFilesWithoutStagingThem() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNotNil(Git.run(["init", "-q", "-b", "main"], in: dir.path))
        let file = dir.appendingPathComponent("File one.swift")
        try "let a = 0\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNotNil(Git.run(["add", "--", "File one.swift"], in: dir.path))
        XCTAssertNotNil(Git.run(["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-qm", "Start"], in: dir.path))
        try "let a = 1\n".write(to: file, atomically: true, encoding: .utf8)
        try "let b = 2\n".write(to: dir.appendingPathComponent("Two.swift"), atomically: true, encoding: .utf8)
        let docs = ReviewDocument.load(dir.path, scope: .checkout, base: nil)
        XCTAssertEqual(docs.files.map(\.path), ["File one.swift", "Two.swift"])
        XCTAssertEqual(docs.files.map(\.added), [1,1])
        XCTAssertEqual(Git.run(["diff", "--cached"], in: dir.path), "")
    }

    func testBranchReviewAfterPushingWorktreeToMain() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ dir: String, _ args: String...) throws {
            let identity = ["-c", "user.name=Test", "-c", "user.email=test@example.org"]
            _ = try XCTUnwrap(Git.run(identity + args, in: dir), args.joined(separator: " "))
        }
        func commit(_ dir: String, _ path: String) throws {
            try "new file\n".write(toFile: dir + "/" + path, atomically: true, encoding: .utf8)
            try git(dir, "add", "--", path)
            try git(dir, "commit", "-qm", "Add " + path)
        }

        try git(repo.path, "init", "-q", "-b", "main")
        try commit(repo.path, "initial")
        let path = try Git.addWorktree(repo: repo.path, name: "pw/chat-review").get()
        func review() -> ReviewDocument { ReviewDocument.load(path, scope: .branch, base: nil) }
        XCTAssertTrue(review().files.isEmpty, "A new worktree must not inherit the last commit on main")

        try commit(repo.path, "unrelated")
        try git(repo.path, "update-ref", "refs/remotes/origin/main", "HEAD")
        try git(path, "merge", "--ff-only", "origin/main")
        XCTAssertTrue(review().files.isEmpty, "A fast-forward isn't a worktree edit")
        try commit(path, "first")
        try commit(path, "second")
        let before = review()
        XCTAssertEqual(before.recoveredCommits, 0)
        XCTAssertEqual(before.files.map(\.path), ["first", "second"])

        // Pushing HEAD:main also advances the local remote-tracking ref.
        try git(path, "update-ref", "refs/remotes/origin/main", "HEAD")
        let pushed = review()
        XCTAssertEqual(pushed.recoveredCommits, 2)
        XCTAssertEqual(pushed.files, before.files)
        XCTAssertTrue(ReviewDocument.load(path, scope: .checkout, base: nil).files.isEmpty)
        XCTAssertTrue(ReviewDocument.load(repo.path, scope: .branch, base: nil).files.isEmpty)

        try "more\n".write(toFile: path + "/pending", atomically: true, encoding: .utf8)
        XCTAssertEqual(review().files.map(\.path), ["first", "pending", "second"])
        XCTAssertEqual(ReviewDocument.load(path, scope: .checkout, base: nil).files.map(\.path), ["pending"])
        XCTAssertEqual(Git.run(["diff", "--cached"], in: path), "")
    }

    func testRestorePausesWithoutRerunningShell() throws {
        let graph = TeamWorkflow.template(test: "printf hello")
        let command = graph.steps[3], agent = graph.steps[2]
        var run = TeamRun(workflow: graph, cwd: "/tmp", task: "Check")
        run.results[command.id] = .init(status: .running)
        run.results[agent.id] = .init(status: .running, chatID: "h-1234")
        run = try Wire.decoder.decode(TeamRun.self, from: Wire.encoder.encode(run))
        run.pauseForRestart()
        XCTAssertTrue(run.paused)
        XCTAssertTrue(run.needsUser)
        XCTAssertEqual(run.results[agent.id]?.status, .running)
        XCTAssertEqual(run.results[command.id]?.status, .uncertain)
        run.paused = false
        XCTAssertNil(run.next(command))
        XCTAssertNil(run.next(graph.steps[4]))
        XCTAssertFalse(Store.shared.checkpoint("missing-board"))
    }

    func testReviewLineCoordinatesAndSignPrefixes() {
        let file = FileDiff.unified(path: "file", ["@@ -12,3 +21,3 @@", " let a = 2", "---a", "+++b", " end", "@@ -88 +99 @@", "-a", "+b"])
        let rows = ReviewLine.rows(file)
        XCTAssertEqual(rows.map(\.number), [nil, 21, 13, 22, 23, nil, 88, 99])
        XCTAssertEqual(rows[2].value.text, "--a")
        XCTAssertEqual(rows[3].value.text, "++b")
        XCTAssertEqual(String(rows[1].source.characters), "let a = 2")
        XCTAssertGreaterThan(rows[1].source.runs.count, 1)
    }

    func testReviewStageAndMergeSafeguards() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.path
        let identity = ["-c", "user.name=Test", "-c", "user.email=test@example.org"]
        XCTAssertNotNil(Git.run(["init", "-q", "-b", "main"], in: root))
        XCTAssertNotNil(Git.run(identity + ["commit", "--allow-empty", "-qm", "Base"], in: root))
        let path = try Git.addWorktree(repo: root, name: "custom/chat-abcdef12-1234", base: "main").get()
        let name = "It’s a [file] 'one'.swift"
        try "let a = 1\n".write(toFile: path + "/" + name, atomically: true, encoding: .utf8)
        let review = ReviewDocument.load(path, scope: .branch, base: "main")
        XCTAssertNil(review.stage("other"))
        func run(_ command: String?) async throws -> Int32? {
            let job = ShellRun(command: try XCTUnwrap(command), cwd: path)
            for _ in 0..<150 where job.running { try await Task.sleep(for: .milliseconds(40)) }
            return job.exitCode
        }
        let stage = try await run(review.stage(name))
        XCTAssertEqual(stage, 0)
        XCTAssertNotNil(Git.run(identity + ["commit", "-qm", "Add file"], in: path))
        let stale = try await run(review.merge(into: root))
        XCTAssertNotEqual(stale, 0)
        let fresh = ReviewDocument.load(path, scope: .branch, base: "main")
        let other = dir.appendingPathComponent("keep")
        try "local".write(to: other, atomically: true, encoding: .utf8)
        let dirty = try await run(fresh.merge(into: root))
        XCTAssertNotEqual(dirty, 0)
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "local")
        try FileManager.default.removeItem(at: other)
        let merged = try await run(fresh.merge(into: root))
        XCTAssertEqual(merged, 0)
        XCTAssertEqual(Git.run(["rev-parse", "HEAD"], in: path), Git.run(["rev-parse", "HEAD"], in: root))
        let afterMerge = ReviewDocument.load(path, scope: .branch, base: "main")
        XCTAssertEqual(afterMerge.recoveredCommits, 1)
        XCTAssertEqual(afterMerge.files, fresh.files)
    }

    func testQuotaWindows() {
        let codex = QuotaWindow.parse(["primary": ["usedPercent": 80, "resetsAt": 123, "windowDurationMins": 300]])
        XCTAssertEqual(codex.first?.id, "5h")
        XCTAssertEqual(codex.first?.usage, 80)
        XCTAssertEqual(codex.first?.reset, Date(timeIntervalSince1970: 123))
        let claude = QuotaWindow.parse(["rateLimitType": "week", "utilization": 0.45], claude: true)
        XCTAssertEqual(claude.first?.usage, 45)
        XCTAssertTrue(QuotaWindow.parse([:]).isEmpty)
    }
}
