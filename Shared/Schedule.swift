import Foundation

/// A five-field cron expression (minute hour day-of-month month day-of-week),
/// with `*`, lists, ranges and steps. Day-of-week 0 and 7 are Sunday. When both
/// day fields are restricted, either matching is enough (as in cron).
struct Cron: Equatable {
    let expression: String
    private let minutes, hours, days, months, weekdays: Set<Int>
    private let dayRestricted, weekdayRestricted: Bool

    init?(_ expr: String) {
        let f = expr.split(whereSeparator: \.isWhitespace).map(String.init)
        guard f.count == 5,
              let mi = Self.field(f[0], 0, 59), let h = Self.field(f[1], 0, 23), let d = Self.field(f[2], 1, 31),
              let mo = Self.field(f[3], 1, 12), var w = Self.field(f[4], 0, 7) else { return nil }
        if w.contains(7) { w.remove(7); w.insert(0) }
        expression = f.joined(separator: " ")
        minutes = mi; hours = h; days = d; months = mo; weekdays = w
        dayRestricted = f[2] != "*"
        weekdayRestricted = f[4] != "*"
    }

    private static func field(_ s: String, _ lo: Int, _ hi: Int) -> Set<Int>? {
        var out = Set<Int>()
        for part in s.split(separator: ",") {
            let stepParts = part.split(separator: "/", maxSplits: 1)
            let step = stepParts.count == 2 ? Int(stepParts[1]) : 1
            guard let step, step > 0 else { return nil }
            var a = lo, b = hi
            let range = stepParts[0]
            if range != "*" {
                let ends = range.split(separator: "-", maxSplits: 1)
                guard let x = Int(ends[0]) else { return nil }
                a = x
                b = ends.count == 2 ? (Int(ends[1]) ?? -1) : (stepParts.count == 2 ? hi : x)
            }
            guard a >= lo, b <= hi, a <= b else { return nil }
            out.formUnion(stride(from: a, through: b, by: step))
        }
        return out.isEmpty ? nil : out
    }

    func matches(_ c: DateComponents) -> Bool {
        guard let m = c.minute, let h = c.hour, let d = c.day, let mo = c.month, let wd = c.weekday else { return false }
        guard minutes.contains(m), hours.contains(h), months.contains(mo) else { return false }
        let dayOK = days.contains(d), wdOK = weekdays.contains(wd - 1)
        if dayRestricted && weekdayRestricted { return dayOK || wdOK }
        return dayOK && wdOK
    }

    private func dayMatches(_ c: DateComponents) -> Bool {
        guard let mo = c.month, let d = c.day, let wd = c.weekday, months.contains(mo) else { return false }
        let a = days.contains(d), b = weekdays.contains(wd - 1)
        return dayRestricted && weekdayRestricted ? (a || b) : (a && b)
    }

    /// The first matching minute strictly after `date`.
    func next(after date: Date, in tz: TimeZone) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let start = Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60 + 60)
        var day = cal.startOfDay(for: start)
        let hs = hours.sorted(), ms = minutes.sorted()
        // Up to ~4 years ahead (Feb 29 only cron).
        for _ in 0..<1500 {
            if dayMatches(cal.dateComponents([.month, .day, .weekday], from: day)) {
                for h in hs {
                    for m in ms {
                        guard let d = cal.date(bySettingHour: h, minute: m, second: 0, of: day) else { continue }
                        if d >= start { return d }
                    }
                }
            }
            guard let n = cal.date(byAdding: .day, value: 1, to: day) else { return nil }
            day = n
        }
        return nil
    }

    /// The latest matching minute in (from, to], if any.
    func last(after from: Date, upTo to: Date, in tz: TimeZone) -> Date? {
        // Look back a week first: every common schedule has an occurrence in it.
        let recent = max(from, to.addingTimeInterval(-8 * 86400))
        var found: Date?
        var t = recent
        while let n = next(after: t, in: tz), n <= to { found = n; t = n }
        if found == nil, recent > from, let n = next(after: from, in: tz), n <= to {
            t = n; found = n
            while let n2 = next(after: t, in: tz), n2 <= to { found = n2; t = n2 }
        }
        return found
    }

    /// Plain words for the common shapes; the expression otherwise.
    var words: String {
        let f = expression.split(separator: " ").map(String.init)
        guard f.count == 5 else { return expression }
        let (mi, h, dom, mon, dow) = (f[0], f[1], f[2], f[3], f[4])
        func time() -> String? {
            guard let hh = Int(h), let mm = Int(mi) else { return nil }
            return String(format: "%d:%02d", hh, mm)
        }
        if dom == "*" && mon == "*" {
            if let t = time() {
                switch dow {
                case "*": return "Every day at \(t)"
                case "1-5": return "Every weekday at \(t)"
                case "0,6", "6,0": return "Weekends at \(t)"
                default:
                    if let d = Int(dow), (0...7).contains(d) { return "Every \(Self.dayNames[d % 7]) at \(t)" }
                }
            }
            if dow == "*" && h == "*", let m = Int(mi) { return m == 0 ? "Every hour" : "Every hour at :\(String(format: "%02d", m))" }
            if dow == "*" && h == "*" && mi.hasPrefix("*/"), let n = Int(mi.dropFirst(2)) { return "Every \(n) minutes" }
            if dow == "*" && h.hasPrefix("*/") && Int(mi) != nil, let n = Int(h.dropFirst(2)) { return "Every \(n) hours" }
        }
        return "Cron: " + expression
    }

    static let dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
}

/// A harness agent's schedule: a prompt sent on a cron, either into one chat
/// (keeps its context) or into a fresh chat of the agent each time.
struct Schedule: Codable, Identifiable, Equatable {
    enum Target: String, Codable { case session, fresh }
    struct Run: Codable, Equatable {
        enum Outcome: String, Codable { case running, ran, failed, missed, skipped }
        var at: Date
        var outcome: Outcome
        var sessionID: String?
        var note: String?
    }

    var id: String = "s-" + UUID().uuidString.prefix(8).lowercased()
    var boardID: String
    var agentID: String
    /// For `.session`: the chat that gets the prompt.
    var sessionID: String?
    var target: Target = .fresh
    var prompt: String
    var cron: String
    var timeZone: String = TimeZone.current.identifier
    /// A run missed while the Mac slept (or Pitwall was closed) still happens
    /// on wake if it's this recent; otherwise it's noted as missed.
    var catchUpMinutes: Int = 120
    var enabled = true
    /// Fresh runs: start in a new git worktree of the folder.
    var worktree: Bool?
    /// Fresh runs: when finished, send the result to this agent's latest chat.
    var reportTo: String?
    var createdAt = Date()
    /// The occurrence last handled (ran, missed or skipped): never handled twice.
    var lastOccurrence: Date?
    var runs: [Run] = []

    var tz: TimeZone { TimeZone(identifier: timeZone) ?? .current }
    var parsed: Cron? { Cron(cron) }

    func nextRuns(_ n: Int, after: Date = Date()) -> [Date] {
        guard let c = parsed else { return [] }
        var out: [Date] = []
        var t = after
        while out.count < n, let d = c.next(after: t, in: tz) { out.append(d); t = d }
        return out
    }

    mutating func record(_ r: Run) {
        runs.append(r)
        if runs.count > 50 { runs.removeFirst(runs.count - 50) }
    }

    /// What to do now: the latest occurrence since the last one handled, and
    /// whether it's recent enough to run. Older ones are folded in (never stacked).
    func due(now: Date) -> (occurrence: Date, run: Bool)? {
        guard enabled, let c = parsed else { return nil }
        let since = lastOccurrence ?? createdAt
        guard let occ = c.last(after: since, upTo: now, in: tz) else { return nil }
        return (occ, now.timeIntervalSince(occ) <= Double(catchUpMinutes * 60) + 59)
    }
}

/// `harness/schedules.json`: read by the app (which runs them) and the daemon
/// (which opens the app when one is due and it isn't running).
enum ScheduleFile {
    static var url: URL { PitwallPaths.support.appendingPathComponent("harness/schedules.json") }

    static func load() -> [Schedule] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Schedule].self, from: d)) ?? []
    }

    static func save(_ s: [Schedule]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? enc.encode(s) { try? d.write(to: url, options: .atomic) }
    }
}
