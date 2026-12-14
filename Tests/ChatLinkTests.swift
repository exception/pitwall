import XCTest
@testable import Pitwall

/// Harness chats on one workspace couldn't see or message each other: a chat's
/// list_links showed only tiles it started and send_message refused every other
/// chat. Chats the user links can now talk both ways; nothing else opened up.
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

    func testUnlinkedChatsCantMessageEachOther() {
        let b = boards(linked: false)
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-b", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-b", to: "h-a", boards: b))
        XCTAssertEqual(b[0].harness?.linkedChats(of: "h-a").count, 0)
    }

    func testLinkedChatsMessageBothWays() {
        let b = boards(linked: true)
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-b", boards: b))
        XCTAssertNil(CanvasController.chatMessageRefusal(from: "h-b", to: "h-a", boards: b))
        XCTAssertEqual(b[0].harness?.linkedChats(of: "h-a").map(\.id), ["h-b"])
        XCTAssertEqual(b[0].harness?.linkedChats(of: "h-b").map(\.id), ["h-a"])
    }

    func testExistingPermissionsStay() {
        let b = boards(linked: true)
        // A third chat on the workspace, a chat elsewhere, and itself: still refused.
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-c", to: "h-a", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-a", to: "h-c", boards: b))
        XCTAssertNotNil(CanvasController.chatMessageRefusal(from: "h-d", to: "h-a", boards: b))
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
