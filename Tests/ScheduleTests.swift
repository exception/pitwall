import XCTest
@testable import Pitwall

final class ScheduleTests: XCTestCase {
    private let tz = TimeZone(identifier: "America/Argentina/Buenos_Aires")!
    private func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.timeZone = tz
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    func testWeekdaysAtNine() throws {
        let c = try XCTUnwrap(Cron("0 9 * * 1-5"))
        // Friday 2026-12-11 10:00 → Monday 09:00.
        XCTAssertEqual(c.next(after: date("2026-12-11 10:00"), in: tz), date("2026-12-14 09:00"))
        XCTAssertEqual(c.next(after: date("2026-12-14 08:59"), in: tz), date("2026-12-14 09:00"))
        XCTAssertEqual(c.words, "Every weekday at 9:00")
    }

    func testStepsListsAndWords() throws {
        XCTAssertEqual(Cron("*/15 * * * *")?.next(after: date("2026-12-11 10:07"), in: tz), date("2026-12-11 10:15"))
        XCTAssertEqual(Cron("30 */4 * * *")?.next(after: date("2026-12-11 10:07"), in: tz), date("2026-12-11 12:30"))
        XCTAssertEqual(Cron("0 18 * * 0,6")?.words, "Weekends at 18:00")
        XCTAssertEqual(Cron("0 9 * * 7")?.words, "Every Sunday at 9:00")
        XCTAssertEqual(Cron("*/15 * * * *")?.words, "Every 15 minutes")
        XCTAssertNil(Cron("61 * * * *"))
        XCTAssertNil(Cron("0 9 * *"))
        // Day of month OR weekday when both are set.
        XCTAssertEqual(Cron("0 9 1 * 1")?.next(after: date("2026-12-02 00:00"), in: tz), date("2026-12-07 09:00"))
    }

    func testCatchUpRunsOnceNeverStacks() {
        var s = Schedule(boardID: "b", agentID: "a", prompt: "p", cron: "0 * * * *")
        s.timeZone = tz.identifier
        s.lastOccurrence = date("2026-12-11 06:00")
        // Asleep 06:00 → 09:30: only 09:00 is due, and it's recent: run it once.
        let d = s.due(now: date("2026-12-11 09:30"))
        XCTAssertEqual(d?.occurrence, date("2026-12-11 09:00"))
        XCTAssertEqual(d?.run, true)
        // Beyond the catch-up window: missed, not run.
        s.catchUpMinutes = 10
        XCTAssertEqual(s.due(now: date("2026-12-11 09:30"))?.run, false)
        // Nothing new since the last handled occurrence.
        s.lastOccurrence = date("2026-12-11 09:00")
        XCTAssertNil(s.due(now: date("2026-12-11 09:30")))
        s.enabled = false
        XCTAssertNil(s.due(now: date("2026-12-12 09:30")))
    }
}
