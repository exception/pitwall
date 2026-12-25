import XCTest
@testable import Pitwall

/// Harness chats on one workspace couldn't see or message each other: a chat's
/// list_links showed only tiles it started and send_message refused every other
/// chat. Chats of one workspace now talk both ways; pairing just marks the ones
/// working together. Other workspaces and tiles keep their rules.
final class ChatLinkTests: XCTestCase {
    private func chat(_ id: String, agent: String = "a-1") -> HarnessSessionRecord {
        var r = HarnessSessionRecord(agentID: agent)
        r.id = id
        return r
    }

    /// A workspace with chats A, B, C, a wall agent A started, and an unrelated
    /// agent; a second workspace with chat D.
    private func boards(linked: Bool) -> [Board] {
        var one = Board(name: "racing-sim", root: nil)
        var h = HarnessData()
        h.agents = [HarnessAgent(name: "Claude", engine: .claude)]
        h.sessions = [chat("h-a"), chat("h-b"), chat("h-c")]
        if linked { XCTAssertNil(h.setChatLink("h-a", "h-b", on: true)) }
        one.harness = h
        var started = Tile(kind: .agent, frame: .zero)
        started.id = "t-started"
        started.delegatedBy = "h-a"
        var other = Tile(kind: .agent, frame: .zero)
        other.id = "t-other"
        one.tiles = [started, other]
        var two = Board(name: "pitwall", root: nil)
        var h2 = HarnessData()
        h2.sessions = [chat("h-d")]
        two.harness = h2
        return [one, two]
    }

    func testChatsOfAWorkspaceMessageWithoutPairing() {
        let b = boards(linked: false)
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-b", boards: b))
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "h-c", to: "h-a", boards: b))
        XCTAssertEqual(b[0].harness?.linkedChats(of: "h-a").count, 0)
    }

    func testLinkedChatsMessageBothWays() {
        let b = boards(linked: true)
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-b", boards: b))
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "h-b", to: "h-a", boards: b))
        XCTAssertEqual(b[0].harness?.linkedChats(of: "h-a").map(\.id), ["h-b"])
        XCTAssertEqual(b[0].harness?.linkedChats(of: "h-b").map(\.id), ["h-a"])
    }

    func testDelegationKeepsSelectionAndProviderAcrossRestart() throws {
        var h = try XCTUnwrap(boards(linked: false)[0].harness)
        h.selectedSessionID = "h-b"
        h.agents.append(HarnessAgent(name: "Local", engine: .codex, local: LocalModel(model: "local")))
        let id = try XCTUnwrap(h.delegate(from: "h-a", engine: .codex, task: "Audit the build",
                                          cwd: "/repo/.worktrees/audit", branch: "pw/audit", model: "gpt-6-luna", effort: "high"))
        let restored = try JSONDecoder().decode(HarnessData.self, from: JSONEncoder().encode(h))
        let child = try XCTUnwrap(restored.session(id))
        let agent = try XCTUnwrap(restored.agent(child.agentID))
        XCTAssertEqual(restored.selectedSessionID, "h-b")
        XCTAssertEqual(agent.engine, .codex)
        XCTAssertNil(agent.local)
        XCTAssertNil(agent.model)
        XCTAssertEqual(child.model, "gpt-6-luna")
        XCTAssertEqual(child.effort, "high")
        XCTAssertEqual(child.cwd, "/repo/.worktrees/audit")
        XCTAssertEqual(child.delegation?.branch, "pw/audit")
        XCTAssertEqual(restored.relation(from: "h-a", to: child), "started")
        XCTAssertEqual(restored.relation(from: id, to: try XCTUnwrap(restored.session("h-a"))), "started you")
        XCTAssertEqual(restored.relation(from: "h-b", to: child), "workspace")
        XCTAssertFalse(restored.chatsLinked("h-a", id))
    }

    func testDelegationSidebarAndParentRemoval() throws {
        var h = try XCTUnwrap(boards(linked: false)[0].harness)
        let id = try XCTUnwrap(h.delegate(from: "h-a", engine: .claude, task: "Check logs",
                                          cwd: "/repo", branch: nil, model: nil, effort: nil))
        XCTAssertEqual(h.agents.count, 1)
        let i = try XCTUnwrap(h.sessions.firstIndex { $0.id == id })
        XCTAssertEqual(h.sidebarChildren["h-a"]?.map(\.id), [id])
        h.sessions[i].state = .waiting
        XCTAssertNil(h.sidebarChildren["h-a"], "Shown in Needs you")
        XCTAssertEqual(h.children(of: "h-a").map(\.id), [id])
        h.sessions[i].state = .done
        h.sessions[i].favorite = true
        XCTAssertNil(h.sidebarChildren["h-a"], "Shown in Favorites")
        h.sessions[i].favorite = nil
        h.sessions[0].archivedAt = Date()
        XCTAssertNil(h.sidebarChildren["h-a"], "A hidden parent must not hide its children")
        h.sessions.removeFirst()
        h.dropChatLinks("h-a")
        XCTAssertNotNil(h.session(id))
        XCTAssertNil(h.session(id)?.delegation)
        XCTAssertNil(h.delegate(from: "h-a", engine: .codex, task: "no parent",
                                cwd: "/repo", branch: nil, model: nil, effort: nil))
    }

    func testExistingPermissionsStay() {
        let b = boards(linked: true)
        // A chat of another workspace, and itself: refused.
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-d", to: "h-a", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-d", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-a", boards: b))
        // Tiles: the one a chat started can report to it; others can't.
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "t-started", to: "h-a", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "t-started", to: "h-b", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "t-other", to: "h-a", boards: b))
    }

    func testLinkRulesAndCleanup() {
        var h = boards(linked: true)[0].harness!
        XCTAssertNotNil(h.setChatLink("h-a", "h-a", on: true))
        XCTAssertNotNil(h.setChatLink("h-a", "h-d", on: true), "a chat of another workspace")
        XCTAssertNil(h.setChatLink("h-b", "h-a", on: true))
        XCTAssertEqual(h.chatLinks?.count, 1, "linking again (either order) doesn't duplicate")
        h.dropChatLinks("h-b")
        XCTAssertNil(h.chatLinks)
        XCTAssertNil(h.setChatLink("h-a", "h-c", on: true))
        XCTAssertNil(h.setChatLink("h-c", "h-a", on: false))
        XCTAssertFalse(h.chatsLinked("h-a", "h-c"))
    }

    func testOldBoardFilesStillDecode() throws {
        let json = #"{"agents":[],"sessions":[]}"#.data(using: .utf8)!
        let h = try JSONDecoder().decode(HarnessData.self, from: json)
        XCTAssertNil(h.chatLinks)
    }
}
