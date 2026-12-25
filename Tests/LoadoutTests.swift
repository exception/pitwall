import SwiftUI
import XCTest
@testable import Pitwall

/// The loadout resolves closest-first (chat, agent, workspace, Settings) and
/// turns into each engine's launch settings.
final class LoadoutTests: XCTestCase {
    private var boardID = ""
    private var session: HarnessSession!

    private let skills = [SkillInfo(name: "animate", description: "", source: "user"),
                          SkillInfo(name: "pr-review", description: "", source: "user"),
                          SkillInfo(name: "spec", description: "", source: "user")]
    private let integrations = [
        IntegrationInfo(name: "sentry", source: "~/.claude.json", spec: ["type": .string("http"), "url": .string("https://mcp.sentry.dev/mcp")]),
        IntegrationInfo(name: "railway", source: "~/.claude.json", spec: ["command": .string("npx"), "args": .array([.string("railway-mcp")])]),
        IntegrationInfo(name: "mine", source: "Codex config", spec: ["command": .string("mine")]),
    ]

    override func setUp() {
        let b = Store.shared.addBoard(name: "Trackside", root: nil, switchTo: false)
        boardID = b.id
        var agent = HarnessAgent(name: "Race Engineer", engine: .claude)
        agent.id = "a-re"
        agent.model = "opus"
        agent.instructions = "Work in small commits."
        agent.loadout = LoadoutFields(skills: ["spec": false], integrations: ["railway": true])
        var record = HarnessSessionRecord(agentID: "a-re")
        record.id = "h-loadout"
        Store.shared.update(b.id) { b in
            var h = HarnessData()
            h.agents = [agent]
            h.sessions = [record]
            h.defaults = LoadoutFields(model: "sonnet", effort: "high", integrations: ["sentry": true, "railway": false])
            b.harness = h
        }
        session = HarnessSession(record: record, boardID: b.id, engine: ClaudeEngine())
        session.outputSink = { _ in }
    }

    /// Codex starts MCP servers with almost no environment: the chat's Pitwall
    /// server must be told its chat, board and this app's socket explicitly.
    func testPitwallServerKnowsItsChatAndApp() {
        let env = session.pitwallIntegration["env"] as? [String: String]
        XCTAssertEqual(env?[PitwallEnv.chatID], "h-loadout")
        XCTAssertEqual(env?[PitwallEnv.boardID], boardID)
        XCTAssertEqual(env?[PitwallEnv.appSocket], PitwallPaths.appSocket.path)
    }

    func testClosestLevelWins() {
        XCTAssertEqual(session.resolved(\.model)?.value, "opus")
        XCTAssertEqual(session.resolved(\.model)?.from, .agent)
        XCTAssertEqual(session.resolved(\.effort)?.from, .workspace)
        session.editLoadout(.session, restart: false) { $0.effort = "low" }
        XCTAssertEqual(session.chosenEffort, "low")
        XCTAssertEqual(session.resolved(\.effort)?.from, .session)
    }

    func testPerNameSettings() {
        // Agent turns railway on over the workspace's off; sentry comes from the workspace.
        XCTAssertTrue(session.integrationOn("railway"))
        XCTAssertEqual(session.resolved(\.integrations, name: "railway")?.from, .agent)
        XCTAssertTrue(session.integrationOn("sentry"))
        XCTAssertFalse(session.integrationOn("mine"), "strict: off unless turned on")
        XCTAssertEqual(session.skillsOff(in: skills), ["spec"])
        session.editLoadout(.session, restart: false) { $0.onlyChosenSkills = true; $0.skills = ["pr-review": true] }
        XCTAssertEqual(session.skillsOff(in: skills), ["animate", "spec"])
    }

    func testInstructionsAddUp() {
        session.editLoadout(.workspace, restart: false) { $0.instructions = "Use the repo's helpers." }
        session.editLoadout(.session, restart: false) { $0.instructions = "Keep output under 80 columns." }
        XCTAssertEqual(session.combinedInstructions,
                       "Use the repo's helpers.\n\nWork in small commits.\n\nKeep output under 80 columns.")
    }

    func testClaudeFlags() throws {
        session.editLoadout(.session, restart: false) { $0.budgetUSD = 5; $0.fallbackModel = "sonnet" }
        let argv = ClaudeEngine.loadoutFlags(session, skills: skills, integrations: integrations)
        let settings = try XCTUnwrap(argv.firstIndex(of: "--settings").map { argv[$0 + 1] })
        let set = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])
        XCTAssertEqual(set["skillOverrides"] as? [String: String], ["spec": "off"])
        XCTAssertTrue(settings.contains(" guard\""), "headless agents are turned away")
        XCTAssertTrue(argv.contains("--strict-mcp-config"))
        let file = try XCTUnwrap(argv.firstIndex(of: "--mcp-config").map { argv[$0 + 1] })
        let servers = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["pitwall", "railway", "sentry"])
        XCTAssertEqual(argv.firstIndex(of: "--max-budget-usd").map { argv[$0 + 1] }, "5.00")
        XCTAssertEqual(argv.firstIndex(of: "--fallback-model").map { argv[$0 + 1] }, "sonnet")
        XCTAssertTrue(argv.contains("--no-chrome"))
    }

    /// claude.ai connectors and Chrome default on; with a connector on, strict mode
    /// (which drops connectors) gives way to denying what's off by name.
    func testConnectorsAndChrome() throws {
        let more = integrations + [
            IntegrationInfo(name: "figma", source: "figma", spec: ["command": .string("figma")], kind: .plugin),
            IntegrationInfo(name: "Claude in Chrome", source: "Claude Code", spec: [:], kind: .chrome, defaultOn: true),
            IntegrationInfo(name: "claude.ai groundcover", source: "claude.ai", spec: [:], kind: .connector, defaultOn: true),
            IntegrationInfo(name: "claude.ai Slack", source: "claude.ai", spec: [:], kind: .connector, defaultOn: true),
        ]
        session.editLoadout(.session, restart: false) { $0.integrations = ["claude.ai Slack": false] }
        let argv = ClaudeEngine.loadoutFlags(session, skills: skills, integrations: more)
        XCTAssertTrue(argv.contains("--chrome"))
        XCTAssertFalse(argv.contains("--strict-mcp-config"))
        let settings = try XCTUnwrap(argv.firstIndex(of: "--settings").map { argv[$0 + 1] })
        let denied = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])?["deniedMcpServers"] as? [[String: String]])
        XCTAssertEqual(Set(denied.compactMap { $0["serverName"] }), ["claude.ai Slack", "plugin:figma:figma"])

        // Every connector off: strict again.
        session.editLoadout(.session, restart: false) { $0.integrations = ["claude.ai Slack": false, "claude.ai groundcover": false, "Claude in Chrome": false] }
        let strict = ClaudeEngine.loadoutFlags(session, skills: skills, integrations: more)
        XCTAssertTrue(strict.contains("--strict-mcp-config"))
        XCTAssertTrue(strict.contains("--no-chrome"))
        // Codex never gets them.
        let c = CodexEngine.threadConfig(session, skills: skills, integrations: more)
        XCTAssertNil((c["mcp_servers"] as? [String: Any])?["claude.ai groundcover"])
    }

    func testCodexThreadConfig() throws {
        let c = CodexEngine.threadConfig(session, skills: skills, integrations: integrations)
        let servers = try XCTUnwrap(c["mcp_servers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["pitwall", "railway", "sentry", "mine"])
        XCTAssertEqual(servers["mine"] as? [String: Bool], ["enabled": false], "the user's own Codex server is turned off")
        XCTAssertEqual((servers["sentry"] as? [String: Any])?["url"] as? String, "https://mcp.sentry.dev/mcp")
        XCTAssertEqual((c["features"] as? [String: Bool])?["apps"], false)
        XCTAssertEqual(((c["skills"] as? [String: Any])?["config"] as? [[String: Any]])?.first?["name"] as? String, "spec")
    }

    func testDelegatedCodexWorktreesDoNotGrantProjectTrust() {
        let cwd = "/repo/.worktrees/pw-audit"
        func config() -> [String: Any] { CodexEngine.threadConfig(session, skills: [], integrations: []) }
        session.updateRecord { $0.cwd = cwd }
        XCTAssertNil(config()["projects"])
        session.updateRecord { $0.delegation = ChatDelegation(parentID: "h-parent", branch: nil) }
        XCTAssertNil(config()["projects"])
        session.updateRecord { $0.delegation = ChatDelegation(parentID: "h-parent", branch: "pw/audit") }
        XCTAssertEqual(config()["projects"] as? [String: [String: String]], [cwd: ["trust_level": "untrusted"]])
        XCTAssertEqual(CodexEngine.policy(nil)["approvalPolicy"] as? String, "untrusted")
        XCTAssertEqual(CodexEngine.policy(nil)["approvalsReviewer"] as? String, "user")
    }

    func testChangesShareOneDivider() {
        session.append(ChatItem(id: "u1", kind: .user("hi")))
        session.editLoadout(.session, restart: true, note: ("mcp-sentry", "sentry off")) { $0.integrations = ["sentry": false] }
        session.editLoadout(.session, restart: true, note: ("skill-spec", "spec on")) { $0.skills = ["spec": true] }
        session.editLoadout(.session, restart: true, note: ("mcp-sentry", "sentry on")) { $0.integrations = ["sentry": true] }
        let dividers = session.items.compactMap { i -> String? in if case .divider(let t) = i.kind { return t }; return nil }
        XCTAssertEqual(dividers, ["spec on · sentry on"])
    }

    func testDelegationUsesOnlyTheCurrentTurnsOwnAnswer() {
        session.append(.init(id: "first", kind: .assistant("Previous answer")))
        session.append(.init(id: "second", kind: .user("New task")))
        session.append(.init(id: "sub", kind: .assistant("Internal result"), parent: "tool"))
        session.append(.init(id: "think", kind: .thinking("Internal reasoning")))
        XCTAssertNil(session.currentAnswer)
        session.append(.init(id: "answer", kind: .assistant("Final result")))
        XCTAssertEqual(session.currentAnswer, "Final result")
    }

    func testTokenCapStopsSending() {
        var sent = 0
        session.outputSink = { _ in sent += 1 }
        session.editLoadout(.session, restart: false) { $0.tokenCap = 1000 }
        session.updateRecord { $0.tokensUsed = 1500 }
        session.send("one more")
        XCTAssertEqual(sent, 0)
        XCTAssertTrue(session.items.contains { if case .notice(let t, _) = $0.kind { return t.contains("token cap") }; return false })
        session.editLoadout(.session, restart: false) { $0.tokenCap = 5000 }
        session.send("now it goes")
        XCTAssertEqual(sent, 1)
    }

    func testCodexServersFromToml() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try """
        model = "gpt-6"
        [mcp_servers.docs]
        command = "npx"
        args = ["-y", "docs-mcp"]
        [mcp_servers.docs.env]
        TOKEN = "x"
        [mcp_servers.remote]
        url = "https://example.com/mcp"
        """.write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        let s = LoadoutCatalog.codexServers(home: home)
        XCTAssertEqual((s["docs"] as? [String: Any])?["args"] as? [String], ["-y", "docs-mcp"])
        XCTAssertEqual(((s["docs"] as? [String: Any])?["env"] as? [String: String])?["TOKEN"], "x")
        XCTAssertEqual((s["remote"] as? [String: Any])?["url"] as? String, "https://example.com/mcp")
    }
}

@MainActor
final class ModelPickerTests: XCTestCase {
    func testModelAndReasoningCanBeChosenBeforeDismissal() throws {
        var model: String?
        var effort: String?
        var closed = false
        let picker = ModelPicker(
            engine: ClaudeEngine(), model: "opus", effort: "high", resolved: nil, busy: false,
            setModel: { model = $0 }, setEffort: { effort = $0 }, close: { closed = true })
        // Exercise the buttons in an offscreen host without system accessibility permissions.
        let host = NSHostingView(rootView: picker.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        func choose(_ prefix: String) throws {
            host.layoutSubtreeIfNeeded()
            let buttons = (host.accessibilityChildren() ?? []) as [AnyObject]
            let button = try XCTUnwrap(buttons.first { $0.accessibilityLabel?()?.hasPrefix(prefix) == true }, prefix)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
        }
        try choose("Sonnet")
        XCTAssertEqual(model, "sonnet")
        XCTAssertFalse(closed)
        try choose("Medium")
        XCTAssertEqual(effort, "medium")
        XCTAssertFalse(closed)
        try choose("Done")
        XCTAssertTrue(closed)
    }
}

final class WallMessageTests: XCTestCase {
    func testParsesAReport() throws {
        let raw = "[Pitwall message from \"Fix login\" (tile t-1a2b3c4d); reply with the pitwall send_message tool] Wall agent \"Fix login\" (tile t-1a2b3c4d) finished its turn. Its work is on branch pw/fix-login-ab12 in /r/wt. Its result:\n\nFixed it."
        let m = try XCTUnwrap(WallMessage(raw))
        XCTAssertEqual(m.from, "Fix login")
        XCTAssertEqual(m.sourceID, "t-1a2b3c4d")
        XCTAssertEqual(m.shown, "Fixed it.\n\nIts work is on branch pw/fix-login-ab12 in /r/wt.")
        XCTAssertFalse(m.failed)
    }

    func testHarnessReportsHaveAChatDestination() throws {
        let message = AgentMessage(from: "h-1a2b3c4d", fromName: "Codex",
                                   text: "Harness agent \"Audit\" (chat h-1a2b3c4d) stopped with an error. Its result:\n\nBuild failed.")
        let report = try XCTUnwrap(WallMessage(CanvasController.format(message)))
        XCTAssertTrue(report.isChat)
        XCTAssertEqual(report.sourceID, "h-1a2b3c4d")
        XCTAssertEqual(report.shown, "Build failed.")
        XCTAssertTrue(report.failed)
    }

    func testPlainMessagesStayPlain() {
        XCTAssertNil(WallMessage("Ask me which colour I prefer"))
        let m = WallMessage("[Pitwall message from \"CI\" (tile t-00000001)] build is green")
        XCTAssertEqual(m?.shown, "build is green")
    }
}

final class AgentTemplateTests: XCTestCase {
    func testParsesASubagentFile() throws {
        let text = "---\nname: code-reviewer\ndescription: Reviews diffs\nmodel: sonnet\ntools: Read, Grep\n---\n\nYou review code.\n"
        let t = try XCTUnwrap(AgentTemplate.parse(text, file: URL(fileURLWithPath: "/x/code-reviewer.md"), source: "user"))
        XCTAssertEqual(t.name, "code-reviewer")
        XCTAssertEqual(t.modelID, "sonnet")
        XCTAssertEqual(t.instructions, "You review code.")
        let inherit = AgentTemplate.parse("---\nname: x\nmodel: inherit\n---\nBody", file: URL(fileURLWithPath: "/x.md"), source: "user")
        XCTAssertNil(inherit?.modelID)
    }
}

final class AwayTests: XCTestCase {
    func testWhatLeavesTheMac() {
        let run = AwayRelay.approvalHead(agent: "Claude", place: "Home · Fix", tool: "Bash", summary: "git push")
        XCTAssertEqual(AwayFormat.plain(run), "🔐 Claude wants to run\nHome · Fix\ngit push")
        XCTAssertEqual(AwayFormat.plain(AwayRelay.approvalHead(agent: "C", place: "P", tool: "mcp__sentry__search_issues", summary: "x")),
                       "🔐 C wants to use sentry › search_issues\nP\nx")
        // Commands are capped; nothing else of the file leaves the Mac.
        XCTAssertLessThan(AwayRelay.approvalHead(agent: "C", place: "P", tool: "Bash", summary: String(repeating: "a", count: 900)).count, 700)
    }

    func testTokensAreOneTimeAndUnguessable() {
        let t = Set((0..<200).map { _ in AwayRelay.newToken() })
        XCTAssertEqual(t.count, 200)
        XCTAssertTrue(t.allSatisfy { $0.count == 12 })
    }
}
