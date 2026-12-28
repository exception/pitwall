import Foundation

/// A chat's log on disk (`chats/<id>.log`, written by the daemon), and the
/// places in it where reading can begin.
///
/// A chat is rebuilt from its log, which grows without end. Opening one only
/// needs its last turns, so this finds the messages that were sent while
/// nothing was going on: no turn, approval or subagent open. What comes after
/// such a mark never refers to what came before, so each stretch between two
/// marks can be read on its own, in any order.
struct ChatLog {
    struct Mark: Equatable {
        /// Lines before it, as the daemon counts them.
        var line: Int
        var offset: Int
        /// The last token count Codex reported before it, to measure its first turn from.
        var usage: Range<Int>?
        static let start = Mark(line: 0, offset: 0, usage: nil)
    }

    let url: URL
    /// In order; the first is the start of the log.
    private(set) var marks = [Mark.start]
    /// How much of it had been written when it was scanned.
    private(set) var lines = 0
    private(set) var size = 0

    static func url(_ id: String) -> URL {
        PitwallPaths.support.appendingPathComponent("chats/\(id).log")
    }

    /// Older daemons acknowledge a connection *before* reading the log and
    /// don't say how much is coming. They write each durable line before
    /// broadcasting it. Take a snapshot after the ack, on the reader thread.
    static func remainingLines(_ url: URL, fromLine: Int) -> Int? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            var at = 0, count = 0
            while at < raw.count, let nl = memchr(base + at, 0x0A, raw.count - at) {
                at = base.distance(to: UnsafeRawPointer(nl)) + 1
                count += 1
            }
            return max(0, count - fromLine)
        }
    }

    /// Smaller logs open quickly enough whole.
    static let smallSize = 512 << 10

    /// Reads through the log (call it off the main thread).
    /// - `atLatest`: reading must begin at or before this line.
    /// - `including`: texts in sent messages that must be read again.
    static func scan(_ url: URL, engine: EngineKind, atLatest: Int? = nil, including needles: [String] = []) -> ChatLog? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        var log = ChatLog(url: url)
        var scanner = Scanner(engine: engine)
        var limit = atLatest ?? .max
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var at = 0, line = 0
            // A last line without its end is still being written.
            while at < raw.count, let nl = memchr(base + at, 0x0A, raw.count - at) {
                let end = base.distance(to: UnsafeRawPointer(nl))
                let bytes = UnsafeRawBufferPointer(rebasing: raw[at..<end])
                if scanner.read(bytes, at: at), line > 0 {
                    log.marks.append(Mark(line: line, offset: at, usage: scanner.usage))
                }
                if let from = scanner.reopened { log.marks.removeAll { $0.line > 0 && $0.offset > from } }
                if bytes.first == UInt8(ascii: "i"), needles.contains(where: { bytes.has($0) }) { limit = min(limit, line) }
                at = end + 1
                line += 1
            }
            log.lines = line
            log.size = at
        }
        if limit < .max { log.marks.removeAll { $0.line > max(0, limit) } }
        return log
    }

    /// Where to begin reading for a few turns' worth of chat before `end` (nil: the log's end).
    func start(before end: Mark? = nil) -> Mark {
        let end = end ?? Mark(line: .max, offset: size, usage: nil)
        for (n, m) in marks.filter({ $0.line < end.line }).reversed().enumerated() {
            let turns = n + 1
            let long = end.offset - m.offset >= 2 << 20 || min(end.line, lines) - m.line >= 1500
            if turns >= 8 || (turns >= 3 && long) { return m }
        }
        return .start
    }

    /// The lines of a stretch, decoded as the daemon would send them.
    func events(from: Mark, to: Mark) -> [ChatLink.Event] {
        read(from.offset..<to.offset).split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().map(ChatLink.event)
    }

    func json(_ range: Range<Int>) -> [String: Any]? {
        guard case .line(_, let o) = ChatLink.event(read(range)) else { return nil }
        return o
    }

    private func read(_ range: Range<Int>) -> Data {
        guard !range.isEmpty, let h = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(range.lowerBound))
        return (try? h.read(upToCount: range.count)) ?? Data()
    }
}

/// Follows what's open in a log, line by line. It goes by how a line begins and
/// decodes only the few that matter: decoding everything is most of what makes
/// opening a long chat slow.
private struct Scanner {
    let engine: EngineKind
    private var turn = false
    /// Codex: threads with a turn running.
    private var turns: Set<String> = []
    private var tasks: Set<String> = []
    private var asks: Set<String> = []
    /// Codex subagents, by thread: where each was started.
    private var children: [String: Int] = [:]
    private(set) var usage: Range<Int>?
    /// The last line was about a subagent started here: nothing after this is a place to begin.
    private(set) var reopened: Int?

    init(engine: EngineKind) { self.engine = engine }

    private var idle: Bool { !turn && turns.isEmpty && tasks.isEmpty && asks.isEmpty }

    /// Whether this line is a message sent with nothing open.
    mutating func read(_ l: UnsafeRawBufferPointer, at offset: Int) -> Bool {
        reopened = nil
        guard l.count > 2, l[1] == 0x09 else { return false }
        let body = UnsafeRawBufferPointer(rebasing: l[2...])
        switch l[0] {
        case UInt8(ascii: "m"):
            // A process started or stopped: nothing runs on in it.
            turn = false
            turns = []; tasks = []; asks = []
            return false
        case UInt8(ascii: "i"):
            guard let o = body.json else { return false }
            return engine == .claude ? sentClaude(o) : sentCodex(o)
        case UInt8(ascii: "o"):
            if engine == .claude { claude(body) } else { codex(body, at: offset) }
            return false
        default:
            return false
        }
    }

    // MARK: Claude

    private mutating func sentClaude(_ o: [String: Any]) -> Bool {
        switch o["type"] as? String {
        case "user":
            defer { turn = true }
            return idle
        case "control_response":
            if let id = (o["response"] as? [String: Any])?["request_id"] as? String { asks.remove(id) }
        default: break
        }
        return false
    }

    private static let quietSystem = ["thinking_tokens", "task_progress", "status", "init", "permission_check_status",
                                      "background_tasks_changed", "hook_started", "hook_response"]
        .map { "{\"type\":\"system\",\"subtype\":\"\($0)\"" }

    private mutating func claude(_ l: UnsafeRawBufferPointer) {
        if l.starts("{\"type\":\"user\"") || l.starts("{\"type\":\"tool_progress\"") { return }
        // Only tells something when it begins a turn of Claude's own accord.
        if turn, l.starts("{\"type\":\"assistant\"") { return }
        if l.starts("{\"type\":\"system\""), Self.quietSystem.contains(where: { l.starts($0) }) { return }
        guard let o = l.json else { return }
        switch o["type"] as? String {
        case "assistant":
            if (o["parent_tool_use_id"] as? String ?? "").isEmpty { turn = true }
        case "result": turn = false
        case "control_request":
            if let id = o["request_id"] as? String, (o["request"] as? [String: Any])?["subtype"] as? String == "can_use_tool" { asks.insert(id) }
        case "system":
            let task = o["task_id"] as? String ?? ""
            switch o["subtype"] as? String {
            case "task_started": tasks.insert(task)
            case "task_updated", "task_notification":
                let status = (o["patch"] as? [String: Any] ?? o)["status"] as? String
                guard let status, ["completed", "failed", "error", "killed", "stopped", "cancelled"].contains(status) else { return }
                tasks.remove(task)
                // Its report wakes the agent for another turn.
                if o["subtype"] as? String == "task_notification", !["killed", "stopped", "cancelled"].contains(status) { turn = true }
            default: break
            }
        default: break
        }
    }

    // MARK: Codex

    private mutating func sentCodex(_ o: [String: Any]) -> Bool {
        if o["method"] as? String == "turn/start" { return idle }
        if o["method"] == nil, let id = o["id"] { asks.remove(CodexEngine.key(id)) }
        return false
    }

    private static let quietMethods = ["hook/", "item/autoApprovalReview/", "guardianWarning", "mcpServer/startupStatus/",
                                       "account/", "skills/", "warning", "thread/status/", "thread/readState/"]
        .map { "{\"method\":\"\($0)" }

    private mutating func codex(_ l: UnsafeRawBufferPointer, at offset: Int) {
        if Self.quietMethods.contains(where: { l.starts($0) }) { return }
        if l.starts("{\"method\":\"item/started\"") || l.starts("{\"method\":\"item/completed\"") {
            // Another thread's steps, or a step that starts one.
            guard !children.isEmpty || l.has("\"subAgentActivity\"") || l.has("\"collabAgentToolCall\"") else { return }
        }
        guard let o = l.json else { return }
        guard let method = o["method"] as? String else { return }
        let p = o["params"] as? [String: Any] ?? [:]
        if let id = o["id"] { asks.insert(CodexEngine.key(id)) }
        let thread = p["threadId"] as? String ?? ""
        if let born = children[thread] { reopened = born }
        switch method {
        case "turn/started": turns.insert(thread)
        case "turn/completed": turns.remove(thread)
        case "serverRequest/resolved": if let id = p["requestId"] { asks.remove(CodexEngine.key(id)) }
        case "thread/tokenUsage/updated": if children[thread] == nil { usage = offset..<(offset + 2 + l.count) }
        case "item/started", "item/completed":
            let item = p["item"] as? [String: Any] ?? [:]
            var others = item["receiverThreadIds"] as? [String] ?? []
            if let t = item["agentThreadId"] as? String { others.append(t) }
            for t in others where t != thread {
                if let born = children[t] { reopened = min(reopened ?? born, born) } else { children[t] = offset }
            }
        default: break
        }
    }
}

private extension UnsafeRawBufferPointer {
    func starts(_ s: String) -> Bool {
        var s = s
        return s.withUTF8 { p in p.count <= count && memcmp(p.baseAddress!, baseAddress!, p.count) == 0 }
    }

    func has(_ s: String) -> Bool {
        var s = s
        return s.withUTF8 { p in memmem(baseAddress!, count, p.baseAddress!, p.count) != nil }
    }

    var json: [String: Any]? {
        guard let baseAddress else { return nil }
        let d = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress), count: count, deallocator: .none)
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }
}
