import XCTest
@testable import Pitwall

final class CompanionTests: XCTestCase {
    /// main → kid → grandkid, and other → cousin.
    private func family() -> HarnessData {
        var h = HarnessData()
        let agent = h.addAgent(engine: .claude)
        for (id, parent) in [("h-main", nil), ("h-kid", "h-main"), ("h-grandkid", "h-kid"), ("h-other", nil), ("h-cousin", "h-other")] as [(String, String?)] {
            var r = HarnessSessionRecord(agentID: agent, cwd: "/tmp")
            r.id = id
            if let parent { r.delegation = ChatDelegation(parentID: parent, branch: nil) }
            h.sessions.append(r)
        }
        return h
    }

    private func place(_ h: HarnessData, _ c: Companion, _ main: String?) -> [String] {
        guard let p = h.placement(of: c, main: main) else { return [] }
        return [p.main] + (p.side.map { [$0.chatID] } ?? [])
    }

    func testOpeningKeepsTheFamilysChatOnTheLeft() {
        let h = family()
        XCTAssertEqual(place(h, .chat("h-kid"), "h-main"), ["h-main", "h-kid"])
        XCTAssertEqual(place(h, .chat("h-grandkid"), "h-main"), ["h-main", "h-grandkid"])
        XCTAssertEqual(place(h, .chat("h-main"), "h-main"), ["h-main"])
        XCTAssertEqual(place(h, .tool(SubagentRef(chat: "h-main", id: "t")), "h-main"), ["h-main", "h-main"])
        XCTAssertEqual(place(h, .tool(SubagentRef(chat: "h-kid", id: "t")), "h-main"), ["h-main", "h-kid"])
    }

    func testOpeningAnotherFamilyShowsItsParent() {
        let h = family()
        XCTAssertEqual(place(h, .chat("h-cousin"), "h-main"), ["h-other", "h-cousin"])
        XCTAssertEqual(place(h, .chat("h-grandkid"), "h-other"), ["h-kid", "h-grandkid"])
        XCTAssertEqual(place(h, .tool(SubagentRef(chat: "h-other", id: "t")), "h-main"), ["h-other", "h-other"])
        XCTAssertEqual(place(h, .chat("h-other"), "h-main"), ["h-other"])
        XCTAssertEqual(place(h, .chat("h-kid"), nil), ["h-main", "h-kid"])
        XCTAssertEqual(place(h, .chat("h-gone"), "h-main"), [])
    }

    func testOrphansAndArchivedChatsOpenAlone() {
        var h = family()
        h.sessions[0].archivedAt = Date()
        XCTAssertEqual(place(h, .chat("h-kid"), "h-other"), ["h-kid"])
        h = family()
        h.sessions[1].archivedAt = Date()
        XCTAssertFalse(h.canPair(.chat("h-kid"), with: "h-main"))
        XCTAssertEqual(place(h, .chat("h-kid"), "h-main"), ["h-kid"])
    }

    func testACycleEnds() {
        var h = family()
        h.sessions[0].delegation = ChatDelegation(parentID: "h-grandkid", branch: nil)
        XCTAssertFalse(h.isBelow("h-kid", "h-other"))
    }

    func testSplitWidths() {
        let r = SplitRule.agent
        XCTAssertEqual(r.trailing(1001, fraction: 0.5), 500)
        XCTAssertEqual(r.trailing(720, fraction: 0.9), 369)
        XCTAssertEqual(r.trailing(1200, fraction: 0.1), 350)
        for w in stride(from: 720.0, through: 2400, by: 37) {
            for f in [0, 0.3, 0.5, 0.8, 1] {
                let right = r.trailing(w, fraction: f)
                XCTAssertGreaterThanOrEqual(right, 350)
                XCTAssertGreaterThanOrEqual(w - 1 - right, 350)
            }
        }
        // What a drag shows is what it saves.
        let f = r.fraction(1400, from: 0.5, delta: -120)
        XCTAssertEqual(r.trailing(1400, fraction: f), r.trailing(1400, fraction: 0.5, delta: -120))
    }

    func testReadingAnchorPutsTheRowBackWhereItWas() throws {
        let rows = ["above": CGRect(x: 0, y: -300, width: 10, height: 250), "cut": CGRect(x: 0, y: -40, width: 10, height: 100),
                    "first": CGRect(x: 0, y: 80, width: 10, height: 120), "next": CGRect(x: 0, y: 220, width: 10, height: 90)]
        let a = try XCTUnwrap(ReadingPlace.anchor(rows, height: 600))
        XCTAssertEqual(a.id, "first")
        XCTAssertEqual(a.point.y * (600 - 120), 80, accuracy: 0.01)
        // One message taller than the window: the same share of the way through it.
        let big = try XCTUnwrap(ReadingPlace.anchor(["big": CGRect(x: 0, y: -700, width: 10, height: 2000)], height: 600))
        XCTAssertEqual(big.point.y, 0.5, accuracy: 0.01)
        XCTAssertNil(ReadingPlace.anchor([:], height: 600))
    }

    func testAStoppedAgentIsNotAFailedOne() throws {
        func card(_ how: String) throws -> WallMessage {
            try XCTUnwrap(WallMessage("[Pitwall message from \"Audit\" (chat h-1a2b3c4d)] Harness agent \"Audit\" (chat h-1a2b3c4d) \(how). It left no final message."))
        }
        let stopped = try card("was stopped before it finished"), failed = try card("stopped with an error")
        XCTAssertTrue(stopped.stopped); XCTAssertFalse(stopped.failed)
        XCTAssertTrue(failed.failed); XCTAssertFalse(failed.stopped)
    }

    /// A row the lazy stack stopped laying out keeps its old frame: the one
    /// measured later in the same spot is the one on screen.
    @MainActor func testARowLeftBehindIsNotTheOneBeingRead() {
        let place = ReadingPlace()
        place.measure("left behind", CGRect(x: 0, y: 14, width: 500, height: 115))
        place.measure("above", CGRect(x: 0, y: -90, width: 500, height: 96))
        place.measure("read", CGRect(x: 0, y: 20, width: 500, height: 140))
        XCTAssertEqual(ReadingPlace.anchor(place.current, height: 600)?.id, "read")
        place.measure("read", nil)
        XCTAssertNil(place.current["read"])
    }
}
