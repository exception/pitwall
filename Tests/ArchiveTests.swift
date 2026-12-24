import XCTest
@testable import Pitwall

/// Archiving is not deleting: an archived chat leaves the lists but keeps
/// everything. Pitwall suggests archiving chats that look finished, and
/// never for one that's busy, starred, or that the user said to keep.
final class ArchiveTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func chat(quiet hours: Double, state: AgentState = .idle, title: String? = "Fix the login test") -> HarnessSessionRecord {
        var r = HarnessSessionRecord(agentID: "a-1")
        r.title = title
        r.engineSessionID = title == nil ? nil : "sess"
        r.state = state
        r.lastActiveAt = now.addingTimeInterval(-hours * 3600)
        return r
    }

    private func hint(_ r: HarnessSessionRecord, _ s: ArchiveHeuristics.Signals = .init()) -> ArchiveHint? {
        ArchiveHeuristics.hint(r, now: now, signals: s)
    }

    // MARK: Model

    func testOldRecordsDecodeAsNotArchived() throws {
        let old = #"{"id":"h-1","agentID":"a-1","createdAt":0,"lastActiveAt":0,"state":"idle"}"#
        let r = try JSONDecoder().decode(HarnessSessionRecord.self, from: Data(old.utf8))
        XCTAssertFalse(r.isArchived)
        XCTAssertNil(r.keepAt)
    }

    func testArchivedRoundTrips() throws {
        var r = chat(quiet: 1)
        r.archivedAt = now
        r.keepAt = now.addingTimeInterval(-60)
        let back = try JSONDecoder().decode(HarnessSessionRecord.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back.archivedAt, now)
        XCTAssertEqual(back.keepAt, r.keepAt)
        XCTAssertTrue(back.isArchived)
    }

    func testActiveAndArchivedLists() {
        var h = HarnessData()
        var a = chat(quiet: 1); a.id = "h-a"
        var b = chat(quiet: 2); b.id = "h-b"; b.archivedAt = now.addingTimeInterval(-10)
        var c = chat(quiet: 3); c.id = "h-c"; c.archivedAt = now
        h.sessions = [a, b, c]
        XCTAssertEqual(h.activeSessions.map(\.id), ["h-a"])
        XCTAssertEqual(h.activeSessions(of: "a-1").map(\.id), ["h-a"])
        XCTAssertEqual(h.archivedSessions.map(\.id), ["h-c", "h-b"], "most recently archived first")
        XCTAssertEqual(h.sessions(of: "a-1").count, 3, "deleting an agent still finds its archived chats")
    }

    // MARK: Heuristics

    func testQuietForDaysLooksFinished() {
        XCTAssertEqual(hint(chat(quiet: 80)), .quiet(days: 3))
        XCTAssertEqual(hint(chat(quiet: 80, state: .done)), .quiet(days: 3))
        XCTAssertNil(hint(chat(quiet: 40)), "a day and a half isn't long enough by itself")
    }

    func testBusyStarredErroredOrArchivedChatsAreNeverSuggested() {
        XCTAssertNil(hint(chat(quiet: 200, state: .working)))
        XCTAssertNil(hint(chat(quiet: 200, state: .waiting)))
        XCTAssertNil(hint(chat(quiet: 200, state: .error)), "an error wants a look, not archiving")
        var fav = chat(quiet: 200); fav.favorite = true
        XCTAssertNil(hint(fav))
        var needs = chat(quiet: 200); needs.needsYou = true
        XCTAssertNil(hint(needs))
        var gone = chat(quiet: 200); gone.archivedAt = now
        XCTAssertNil(hint(gone))
        XCTAssertNil(hint(chat(quiet: 200), .init(busyWork: true)), "wall agents it started are still going")
    }

    func testMergedOrClosedPRSuggestsSoonAfterTheTurn() {
        let merged = ArchiveHeuristics.Signals(pr: .init(ref: "PR #12", state: "MERGED"))
        XCTAssertEqual(hint(chat(quiet: 0.5), merged), .prMerged("PR #12"))
        XCTAssertEqual(hint(chat(quiet: 0.5), .init(pr: .init(ref: "PR #3", state: "CLOSED"))), .prClosed("PR #3"))
        XCTAssertNil(hint(chat(quiet: 0.5), .init(pr: .init(ref: "PR #3", state: "OPEN"))))
        XCTAssertNil(hint(chat(quiet: 0.1), merged), "not right after a turn ends")
    }

    func testGoneFolderMovedToWallAndEmptyChats() {
        XCTAssertEqual(hint(chat(quiet: 0.5), .init(folderMissing: true)), .folderGone)
        var moved = chat(quiet: 2); moved.movedToTile = "t-1"
        XCTAssertEqual(hint(moved), .movedToWall)
        XCTAssertEqual(hint(chat(quiet: 30, title: nil)), .neverStarted)
        XCTAssertNil(hint(chat(quiet: 5, title: nil)))
    }

    func testNotFinishedHoldsUntilTheChatIsUsedAgain() {
        var r = chat(quiet: 200)
        r.keepAt = now.addingTimeInterval(-3600)
        XCTAssertNil(hint(r), "kept after its last activity")
        r.keepAt = r.lastActiveAt.addingTimeInterval(-1)
        XCTAssertEqual(hint(r), .quiet(days: 8), "used again since: suggestions come back")
    }

    func testPRTileStatus() {
        XCTAssertEqual(ArchiveHeuristics.prState(fromTileStatus: "Merged"), "MERGED")
        XCTAssertEqual(ArchiveHeuristics.prState(fromTileStatus: "Closed"), "CLOSED")
        XCTAssertEqual(ArchiveHeuristics.prState(fromTileStatus: "Checks running"), "OPEN")
        XCTAssertNil(ArchiveHeuristics.prState(fromTileStatus: nil))
    }
}
