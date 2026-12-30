import Foundation
import Combine

/// One entry in a harness chat, whatever engine produced it.
struct ChatItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case user(String)
        case assistant(String)
        case thinking(String)
        case tool(ToolCall)
        case ask(PermissionAsk)
        case notice(String, isError: Bool)
        case turnEnd(TurnSummary)
        /// A quiet line in the chat: a loadout change and when it takes effect.
        case divider(String)
    }
    var id: String
    var kind: Kind
    /// The subagent call this belongs to; nil for the chat's own items.
    var parent: String? = nil
}

/// A subagent a tool call started, and how it's going.
struct Subagent: Equatable {
    enum Status: String, Equatable { case running, completed, failed, stopped }
    /// What sort it is ("general-purpose", "Explore").
    var kind: String
    var description: String
    var status: Status = .running
    /// Its latest step, in a few words ("Running ls").
    var doing: String?
    var tokens: Int?
    var startedAt = Date()
    var endedAt: Date?
    /// The engine's id for it (Claude's stop_task takes it; Codex's path, "/root/name").
    var taskID: String?
    /// A background shell command (Claude's run_in_background Bash), not an
    /// agent: it doesn't keep the chat working after the turn ends.
    var shell = false
    /// Started in the background (run_in_background): it outlives its call
    /// and the turn. A foreground command is just a slow tool call.
    var background = false
    /// Where a background command's output goes, to read it live.
    var outputFile: String?
    /// The Codex thread it runs in.
    var threadID: String?
}

struct ToolCall: Equatable {
    enum Status: Equatable { case running, done, failed, denied }
    var name: String
    /// One line: the command, the file, the query.
    var summary: String
    var detail: String?
    var result: String?
    /// Preserve the original path separately from the short transcript label.
    var readPath: String?
    var namespace: String?
    var status: Status = .running
    var startedAt = Date()
    /// Set when this call started a subagent.
    var sub: Subagent?
    /// What an edit changed, file by file.
    var diffs: [FileDiff]?
    /// The task a subagent was given, in full.
    var prompt: String?

    func imageURL(cwd: String?) -> URL? {
        guard status == .done, name == "Read", let readPath, !readPath.isEmpty,
              Attachments.isImage(readPath) else { return nil }
        let path = (readPath as NSString).expandingTildeInPath
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: false) }
        guard let cwd, cwd.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: cwd, isDirectory: true).appendingPathComponent(path, isDirectory: false).standardizedFileURL
    }
}

/// A tool waiting for the user's yes or no.
struct PermissionAsk: Equatable {
    enum Answer: String, Equatable { case allow, allowAlways, deny, expired }
    var requestID: String
    /// The tool call this asks about, when the engine says.
    var toolUseID: String?
    var tool: String
    var summary: String
    var detail: String?
    /// The engine's request, kept to build the reply.
    var raw: [String: JSONValue]
    var canAlways: Bool
    var answer: Answer?
    /// Set when the agent is asking the user to choose, not for permission.
    var questions: [AskQuestion]?
    /// The user's picks, by question id.
    var answers: [String: [String]]?

    var isQuestion: Bool { questions != nil }
}

/// One question an agent asks, with its choices.
struct AskQuestion: Equatable, Identifiable {
    /// What the answer is keyed by (Claude: the question's text; Codex: its id).
    var id: String
    var header: String
    var text: String
    var options: [EngineOption]
    var multiSelect = false
    var allowsOther = true
}

struct TurnSummary: Equatable {
    var seconds: Double?
    var costUSD: Double?
    var interrupted: Bool
    var outputTokens: Int?
}

/// What the agent is doing right now, in words, for the activity bar.
struct Activity: Equatable {
    enum Phase: Equatable { case starting, thinking, writing, tool, waiting }
    var phase: Phase
    var verb: String
    var detail: String?
    var since: Date?

    /// "Bash" → "Running", "Read" → "Reading", and so on.
    static func verb(forTool name: String) -> String {
        if name.hasPrefix("mcp__") {
            let server = name.split(separator: "__").dropFirst().first.map(String.init) ?? "a tool"
            return "Using " + server.replacingOccurrences(of: "_", with: " ")
        }
        switch name {
        case "Bash", "BashOutput", "Shell", "shell", "commandExecution": return "Running"
        case "Wait": return "Waiting"
        case "Image": return "Making an image"
        case "Read", "NotebookRead": return "Reading"
        case "Edit", "MultiEdit", "NotebookEdit", "fileChange": return "Editing"
        case "Write": return "Writing"
        case "Grep", "Glob", "LS": return "Searching"
        case "WebFetch": return "Fetching"
        case "WebSearch", "webSearch": return "Searching the web"
        case "Task", "Agent": return "Delegating"
        case "TodoWrite": return "Planning"
        case "Skill": return "Loading skill"
        default: return "Using " + name
        }
    }
}

/// What an engine adapter does: build its command line, read its lines into
/// chat items, and turn user actions into lines for it.
protocol ChatEngine: AnyObject {
    var kind: EngineKind { get }
    func launch(_ s: HarnessSession, resume: Bool) -> ChatLink.Start
    /// Lines to send right after this connection started the engine.
    func handshake(_ s: HarnessSession) -> [Data]
    func ingest(tag: Character, json: [String: Any], session s: HarnessSession)
    func message(_ text: String, session s: HarnessSession) -> [Data]
    func interrupt(_ s: HarnessSession) -> [Data]
    /// Whether the engine is in a turn right now (a message sent now waits for it).
    var turnRunning: Bool { get }
    func answer(_ ask: PermissionAsk, _ answer: PermissionAsk.Answer, session s: HarnessSession) -> [Data]
    func setModel(_ model: String, session s: HarnessSession) -> [Data]
    func setEffort(_ effort: String, session s: HarnessSession) -> [Data]
    func setPermissionMode(_ mode: String, session s: HarnessSession) -> [Data]
    /// The mode just set already counts in the running turn.
    var permissionsApplyNow: Bool { get }
    /// Adds to the running turn instead of interrupting it, where the engine can.
    func steer(_ text: String, session s: HarnessSession) -> [Data]?
    /// Answers a question ask: picks by question id.
    func answerQuestions(_ ask: PermissionAsk, _ answers: [String: [String]], session s: HarnessSession) -> [Data]
    /// Stops one subagent or background command, leaving the turn alone.
    func stop(_ sub: Subagent, session s: HarnessSession) -> [Data]
    var models: [ModelOption] { get }
    /// Efforts for models that don't list their own.
    var efforts: [EngineOption] { get }
    var permissionModes: [EngineOption] { get }
    /// Reading the log begins partway; this line from before it still counts.
    func carry(_ json: [String: Any])
    /// Takes over what the engine that read the turns before this one knows.
    func adopt(_ older: ChatEngine)
}

/// A choice in the loadout pickers, with a line saying what it means.
struct EngineOption: Identifiable, Equatable {
    var id: String
    var label: String
    var detail: String = ""
}

struct ModelOption: Identifiable, Equatable {
    var id: String
    var label: String
    var detail: String = ""
    var isDefault = false
    /// Older or legacy models go under "More models".
    var isOlder = false
    /// Relative price, 1–3, where known.
    var price: Int?
    /// nil = the engine's list.
    var efforts: [EngineOption]?
    var defaultEffort: String?
    /// Faster service tiers the model offers (Codex's "Fast"); nil = none.
    var speeds: [EngineOption]?
}

extension ChatEngine {
    func carry(_ json: [String: Any]) {}
    func adopt(_ older: ChatEngine) {}

    func answerQuestions(_ ask: PermissionAsk, _ answers: [String: [String]], session s: HarnessSession) -> [Data] { [] }

    var permissionsApplyNow: Bool { false }

    func efforts(for model: String?) -> [EngineOption] {
        models.first { $0.id == model }?.efforts ?? efforts
    }

    func steer(_ text: String, session s: HarnessSession) -> [Data]? { nil }
}

/// A live harness session in the app: the transcript, its state, and the
/// connection to the engine in the daemon.
final class HarnessSession: ObservableObject, Identifiable {
    static let needsYou = Notification.Name("HarnessSessionNeedsYou")
    /// A turn finished (working or waiting → done).
    static let finished = Notification.Name("HarnessSessionFinished")
    let id: String
    let boardID: String
    /// While the log is being read nothing shows them, so they don't publish.
    private(set) var items: [ChatItem] {
        get { stored }
        _modify {
            publishLiveChange()
            yield &stored
        }
    }
    private var stored: [ChatItem] = []
    /// Only the live reply, scroll follower and activity bar need every batch.
    /// Publishing these on the session also wakes every historical message,
    /// tool and subagent row, even when only the token estimate changed.
    final class LiveOutput: ObservableObject {
        @Published fileprivate(set) var text = ""
        @Published fileprivate(set) var thinking = false
        @Published fileprivate(set) var tokens = 0
    }
    let live = LiveOutput()
    var liveText: String {
        get { live.text }
        set {
            live.text = newValue
            if newValue.isEmpty { pendingText = "" }
        }
    }
    var liveThinking: Bool {
        get { live.thinking }
        set { live.thinking = newValue }
    }
    /// Messages waiting for the turn to end (engines that take one turn at a time).
    @Published var queued: [String] = []
    /// Files picked for the next message, kept while you look at another chat.
    var pendingFiles: [URL] = []
    // Engines need their intermediate state to interpret subsequent events,
    // but views should only see the result of opening a saved conversation.
    private func publishLiveChange() {
        if !replaying && !isHistory { objectWillChange.send() }
    }
    var state: AgentState = .idle { willSet { publishLiveChange() } }
    var running = false { willSet { publishLiveChange() } }
    @Published var costUSD: Double?
    @Published var contextPct: Int?
    var model: String? { willSet { publishLiveChange() } }
    var lastError: String? { willSet { publishLiveChange() } }
    /// When the current turn began, and output tokens so far in it.
    var turnStartedAt: Date? { willSet { publishLiveChange() } }
    private(set) var turnEffort: String?
    var turnTokens: Int {
        get { live.tokens }
        set { live.tokens = newValue; pendingTokens = 0 }
    }
    /// `!` commands run from the composer whose output hasn't gone to the agent yet.
    @Published private(set) var shellRuns: [ShellRun] = []

    let engine: ChatEngine
    private var link: ChatLink?
    /// Log lines read so far, counting any skipped at the start.
    private(set) var lines = 0
    private(set) var pid: Int32 = 0
    private(set) var quotaTime = Date.distantPast
    var quota: [QuotaWindow] = [] { didSet { quotaTime = Date() } }
    private let delegated: Bool
    private var connecting = false
    private var outbox: [Data] = []
    /// The engine should be started once the current connection settles.
    private var wantsStart = false
    private var index: [String: Int] = [:]
    /// Where each subagent's steps sit, and the latest approval for each tool
    /// call. A transcript change can update hundreds of rows at once.
    private var childrenAt: [String: [Int]] = [:]
    private var askAt: [String: Int] = [:]
    /// Where an item sits in the chat.
    func position(of id: String) -> Int? { index[id] }

    init(record: HarnessSessionRecord, boardID: String, engine: ChatEngine) {
        id = record.id
        self.boardID = boardID
        self.engine = engine
        delegated = record.delegation != nil
        costUSD = record.costUSD
        contextPct = record.contextPct
        model = record.model
    }

    var record: HarnessSessionRecord? { Store.shared.board(boardID)?.harness?.session(id) }
    var agent: HarnessAgent? {
        guard let r = record else { return nil }
        return Store.shared.board(boardID)?.harness?.agent(r.agentID)
    }

    /// The chat's model: the closest level's pick (chat, agent, workspace, Settings).
    var chosenModel: String? { resolved(\.model)?.value }
    var chosenEffort: String? { resolved(\.effort)?.value }
    var chosenSpeed: String? { resolved(\.speed)?.value }
    var permissions: HarnessData.Permissions {
        guard let board = Store.shared.board(boardID) else { return .init() }
        return board.harness?.permissions(of: id, options: board.options) ?? .init()
    }
    var chosenPermissionMode: String? { permissions.mode }
    var permissionCeiling: AgentAccess? { permissions.ceiling }
    var access: AgentAccess { AgentAccess(chosenPermissionMode) }
    var sendingReports: Set<String> = []

    /// A loadout change that needs the engine restarted waits for the turn to end.
    private var restartPending = false

    /// Restarts the engine (it resumes the conversation on the next message) so
    /// launch-time settings like skills and integrations take effect.
    func restartAfterTurn() {
        guard running, outputSink == nil else { return }
        if state == .working || state == .waiting { restartPending = true; return }
        restartPending = false
        let id = self.id
        DispatchQueue.global().async { Sessions.kill(id) }
    }

    func updateRecord(_ change: @escaping (inout HarnessSessionRecord) -> Void) {
        Store.shared.update(boardID) { b in
            guard let i = b.harness?.sessions.firstIndex(where: { $0.id == self.id }) else { return }
            change(&b.harness!.sessions[i])
        }
    }

    /// Leave the saved header and sidebar preview in place during replay.
    /// Keep only the last value for each field, even if it matches the saved one.
    private struct Summary {
        var contextPct: Int?
        var costUSD: Double?
        var tokensUsed: Int?
        var preview: String?
    }
    private var pendingSummary = Summary()

    func updateSummary(contextPct: Int? = nil, costUSD: Double? = nil, tokensUsed: Int? = nil, preview: String? = nil) {
        guard !isHistory else { return }
        if let contextPct { pendingSummary.contextPct = contextPct }
        if let costUSD { pendingSummary.costUSD = costUSD }
        if let tokensUsed { pendingSummary.tokensUsed = tokensUsed }
        if let preview { pendingSummary.preview = String(preview.prefix(140)) }
        if !replaying { publishSummary() }
    }

    private func publishSummary() {
        let summary = pendingSummary
        pendingSummary = Summary()
        if let pct = summary.contextPct, pct != contextPct { contextPct = pct }
        if let cost = summary.costUSD, cost != costUSD { costUSD = cost }
        updateRecord { r in
            if let pct = summary.contextPct { r.contextPct = pct }
            if let cost = summary.costUSD { r.costUSD = cost }
            if let tokens = summary.tokensUsed { r.tokensUsed = tokens }
            if let preview = summary.preview { r.preview = preview }
        }
    }

    // MARK: Connection

    /// Reads the transcript, and follows the engine if it's running.
    ///
    /// A long log is read from a few turns before its end. Finding where takes
    /// a pass over the file, off the main thread.
    func connect() {
        guard link == nil, !connecting else { return }
        let url = ChatLog.url(id), r = record
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        // Until the log shows the transferred history went out, all of it counts.
        guard lines == 0, size > ChatLog.smallSize, r?.transfer?.sent != false else { return open(spawn: nil) }
        connecting = true
        generation += 1
        let gen = generation, kind = engine.kind
        let reported = r?.delegation?.reportedThrough
        let reports = r?.pendingReports?.map { "; report " + $0.id } ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let log = ChatLog.scan(url, engine: kind, atLatest: reported, including: reports)
            let from = log?.start() ?? .start
            let usage = from.usage.flatMap { log?.json($0) }
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.connecting = false
                if let log, from != .start { self.begin(log, at: from, usage: usage) }
                self.open(spawn: nil)
            }
        }
    }

    // MARK: Earlier turns

    private var log: ChatLog?
    /// Where the part that has been read begins.
    private var from = ChatLog.Mark.start
    /// What goes before the log's first line (a fork's history), until that line is read.
    private var preamble: [ChatItem] = []
    /// The chat has turns before the ones in `items`.
    @Published private(set) var hasOlder = false
    @Published private(set) var loadingOlder = false
    private var olderGeneration = 0
    private var afterOlder: [() -> Void] = []
    private var wantsAll = false
    /// Only rebuilds past turns for another session to show.
    private(set) var isHistory = false
    /// Tests: whether the open chat follows its latest message.
    var pinned = true

    func begin(_ log: ChatLog, at mark: ChatLog.Mark, usage: [String: Any]?) {
        self.log = log
        from = mark
        lines = mark.line
        preamble = stored
        rebuild([])
        if let usage { engine.carry(usage) }
        hasOlder = true
    }

    /// Reads some of the turns before the ones shown (or all of them).
    func loadOlder(all: Bool = false, then done: (() -> Void)? = nil) {
        guard hasOlder, let log else { done?(); return }
        if let done { afterOlder.append(done) }
        if loadingOlder && !all { return }
        wantsAll = wantsAll || all
        loadingOlder = true
        olderGeneration += 1
        let gen = olderGeneration, end = from, start = all ? .start : log.start(before: end)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let events = log.events(from: start, to: end)
            let usage = start.usage.flatMap(log.json)
            DispatchQueue.main.async {
                guard let self, gen == self.olderGeneration else { return }
                let past = self.past(from: start, usage: usage)
                func slice(_ first: Int) {
                    guard gen == self.olderGeneration else { return }
                    let deadline = DispatchTime.now() + .milliseconds(5)
                    var i = first
                    while i < events.count, i == first || DispatchTime.now() < deadline { past.handle(events[i]); i += 1 }
                    if i < events.count { DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { slice(i) } }
                    else { self.take(past, from: start) }
                }
                slice(0)
            }
        }
    }

    /// The same, before returning: for actions that need the earlier turns
    /// at once. Goes on until `enough`, or the chat's beginning.
    func loadOlderNow(until enough: () -> Bool) {
        while hasOlder, let log, !enough() {
            olderGeneration += 1
            let start = log.start(before: from)
            let past = past(from: start, usage: start.usage.flatMap(log.json))
            log.events(from: start, to: from).forEach(past.handle)
            take(past, from: start)
        }
    }

    /// The items of the chat's first turns, without adding them here.
    func opening() -> [ChatItem] {
        guard hasOlder, let log else { return [] }
        if !preamble.isEmpty { return preamble }
        let end = log.marks.first { $0.line > 0 } ?? from
        let past = past(from: .start, usage: nil)
        log.events(from: .start, to: end).forEach(past.handle)
        return past.items
    }

    /// A session no board knows: it reads the log like any other, and nothing
    /// it concludes (state, cost, reports) is kept.
    private func past(from start: ChatLog.Mark, usage: [String: Any]?) -> HarnessSession {
        let s = HarnessSession(record: HarnessSessionRecord(agentID: ""), boardID: "", engine: HarnessSessions.engine(engine.kind))
        s.isHistory = true
        s.outputSink = { _ in }
        s.lines = start.line
        if let usage { s.engine.carry(usage) }
        return s
    }

    private func take(_ past: HarnessSession, from start: ChatLog.Mark) {
        // Nothing goes on past the end of a stretch.
        past.settle()
        past.endRunningTasks()
        engine.adopt(past.engine)
        from = start
        var older = past.stored
        if start == .start {
            older = preamble + older
            preamble = []
            hasOlder = false
            log = nil
        }
        add(older)
        loadingOlder = false
        // Someone asked for all of it, and got overtaken by a smaller step.
        if wantsAll, hasOlder { return loadOlder(all: true) }
        wantsAll = false
        let done = afterOlder
        afterOlder = []
        done.forEach { $0() }
        // The phone's copy of the chat follows this.
        HarnessSessions.shared.objectWillChange.send()
    }

    /// Items from before everything here.
    func prepend(_ older: [ChatItem]) {
        if hasOlder { preamble = older + preamble } else { add(older) }
    }

    private func add(_ older: [ChatItem]) {
        guard !older.isEmpty else { return }
        // A command can outlast its turn: it belongs where it started, as it ended.
        let ids = Set(older.map(\.id))
        let known = older.map { was -> ChatItem in
            guard let i = index[was.id] else { return was }
            var now = stored[i]
            if case .tool(let a) = was.kind, case .tool(var b) = now.kind { b.startedAt = a.startedAt; now.kind = .tool(b) }
            return now
        }
        let mine = stored.filter { !ids.contains($0.id) }
        arrived.formUnion(ids)
        objectWillChange.send()
        rebuild(known + mine)
        mine.forEach(relay)
        refreshSidebarSubagents()
    }

    /// Replaces the items, and everything that says where they sit.
    private func rebuild(_ all: [ChatItem]) {
        stored = all
        index = [:]; childrenAt = [:]; askAt = [:]
        subagentCalls = []
        lastUserAt = -1
        let was = replaying
        replaying = true
        for (i, item) in all.enumerated() {
            index[item.id] = i
            noteLinks(at: i, was: nil)
            noteSubagents(item, at: i)
        }
        replaying = was
    }

    // MARK: The daemon

    /// The running daemon predates chats (it outlives app updates, keeping terminals alive).
    static var daemonIsOld: Bool {
        if let known = oldDaemon { return known }
        guard let r = try? UnixSocket.roundTrip(PitwallPaths.daemonSocket.path, DaemonRequest(op: .ping), as: DaemonResponse.self, timeout: 2) else {
            return false  // Not running yet: the launcher starts the current one.
        }
        let old = r.text?.contains("chat") != true
        oldDaemon = old
        return old
    }
    static var oldDaemon: Bool?
    static let oldDaemonMessage = "Pitwall's background service is from before this update and can't run chats. Restart it: terminals and agents pick up where they left off."


    var workflow = WorkflowSessionMetrics()
    private var generation = 0

    private func open(spawn: ChatLink.Start?) {
        if Self.daemonIsOld { connectionFailed(Self.oldDaemonMessage); return }
        connecting = true
        workflow.live = false
        generation += 1
        let gen = generation
        // Events from a connection this one replaced are dropped.
        link = ChatLink(id: id, fromLine: lines, spawn: spawn) { [weak self] e in
            guard let self, gen == self.generation else { return }
            self.handle(e)
        }
        if link == nil { connectionFailed("Couldn't reach the session daemon.") }
    }

    private func connectionFailed(_ message: String) {
        pendingSummary = Summary()
        replayChangedState = false
        loaded = true
        finishReplay()
        connecting = false
        link = nil
        lastError = message
        if delegated, record?.state == .working {
            // A failed spawn can be followed by .closed. Don't retry it in a loop.
            wantsStart = false
            outbox.removeAll()
            setState(.error)
            reportDelegatedTurn(message, failed: true)
        }
    }

    func handle(_ e: ChatLink.Event) {
        switch e {
        case .attached(let alive, let created, let pid, _):
            replaying = true
            self.pid = pid
            connecting = false
            running = alive
            if created {
                for l in engine.handshake(self) { link?.send(l) }
            }
            if alive { wantsStart = false; flushOutbox() } else if !outbox.isEmpty || wantsStart { start() }
        case .caughtUp:
            workflow.live = true
            if !loaded && state == .waiting { notifyIfWaiting() }
            publishSummary()
            if replayChangedState {
                replayChangedState = false
                persistState(state, review: false, restoring: true)
            }
            finishReplay()
            loaded = true
            HarnessSessions.shared.objectWillChange.send()
            deliverReports()
        case .line(let tag, let json):
            if tag != "e" { lines += 1 }
            // The history replayed on opening is already there: it doesn't animate in.
            let before = items.count
            defer { if !loaded { for it in items.dropFirst(before) { arrived.insert(it.id) } } }
            guard let obj = json else { return }
            if tag == "m" {
                if obj["start"] != nil { running = true; lastError = nil }
                if let code = obj["exit"] as? Int { engineExited(code: code, stderr: obj["stderr"] as? String) }
                engine.ingest(tag: tag, json: obj, session: self)
                return
            }
            engine.ingest(tag: tag, json: obj, session: self)
        case .failed(let err):
            connectionFailed(err)
        case .closed:
            connecting = false
            link = nil
            running = false
            if !outbox.isEmpty || wantsStart { start() }
        }
    }

    /// The chat is being deleted: stop following it and don't start it again.
    func shutDown() {
        outbox.removeAll()
        queued.removeAll()
        wantsStart = false
        generation += 1
        olderGeneration += 1
        connecting = false
        link?.close()
        link = nil
        running = false
    }

    /// Starts (or resumes) the engine; queued lines go once it's up.
    private func start() {
        guard !connecting else { return }
        generation += 1
        link?.close()
        link = nil
        let resume = record?.engineSessionID != nil
        open(spawn: engine.launch(self, resume: resume))
    }

    private func flushOutbox() {
        guard let link, running else { return }
        outbox.forEach(link.send)
        outbox.removeAll()
    }

    private func engineExited(code: Int, stderr: String?) {
        running = false
        settle()
        liveText = ""
        if state == .working || state == .waiting || (delegated && state == .idle && record?.state == .working) {
            setState(code == 0 ? .idle : .error)
            reportDelegatedTurn("The engine exited before finishing (exit \(code)).", failed: true)
        }
        if code != 0 && code != 143 && code != 137 {
            let tail = stderr?.split(separator: "\n").suffix(3).joined(separator: "\n") ?? ""
            append(ChatItem(id: "exit-\(lines)", kind: .notice("The engine stopped (exit \(code)). " + tail, isError: true)))
        }
    }

    /// Questions the engine asked die with it, and so do its tool calls.
    private func settle() {
        for i in items.indices {
            if case .ask(var a) = items[i].kind, a.answer == nil { a.answer = .expired; items[i].kind = .ask(a) }
            if case .tool(var t) = items[i].kind, t.status == .running { t.status = .failed; items[i].kind = .tool(t) }
        }
    }

    /// Only the top-level answer to this turn. A failed or empty turn must
    /// never report a previous answer, private reasoning or a tool's output.
    var currentAnswer: String? {
        for item in items.reversed() where item.parent == nil {
            switch item.kind {
            case .user: return nil
            case .assistant(let text): return text
            default: continue
            }
        }
        return nil
    }

    /// A replay can include a turn that ended while Pitwall was closed.
    /// Checkpoint by daemon log line so it is delivered only once.
    func reportDelegatedTurn(_ answer: String?, failed: Bool, stopped: Bool = false) {
        TeamRunner.shared.report(self, answer: answer, failed: failed)
        guard delegated, let r = record, let d = r.delegation, lines > d.reportedThrough,
              let parent = Store.shared.board(boardID)?.harness?.session(d.parentID),
              !parent.isArchived else { return }
        let through = lines
        var message = "Harness agent \"\(r.displayTitle)\" (chat \(id)) \(stopped ? "was stopped before it finished" : failed ? "stopped with an error" : "finished its turn")."
        if let branch = d.branch { message += " Its work is on branch \(branch)\(r.cwd.map { " in \($0)" } ?? "")." }
        let text = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        message += text.isEmpty ? " It left no final message." : " Its result:\n\n" + String(text.suffix(4000))
        let report = PendingReport(id: "\(id)-\(through)", child: id, message: message)
        Store.shared.update(boardID) { board in
            board.harness?.stage(report, through: through, parent: parent.id)
        }
        guard Store.shared.checkpoint(boardID) else {
            lastError = "Couldn’t save this report. Check the available disk space."
            return
        }
        HarnessSessions.shared.session(parent.id, boardID: boardID)?.deliverReports()
    }

    // MARK: User actions

    /// Runs a `!` command in the chat's folder; its output goes with the next message.
    func runShell(_ command: String) {
        let cwd = record?.cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        var env = agent?.env ?? [:]
        if let local = agent?.local, engine.kind == .claude { env.merge(Ollama.claudeEnv(local)) { $1 } }
        shellRuns.append(ShellRun(command: command, cwd: cwd, env: env))
    }

    func discardShell(_ id: String) {
        shellRuns.first { $0.id == id }?.stop()
        shellRuns.removeAll { $0.id == id }
    }

    func send(_ text: String, via channel: String? = nil) {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let done = shellRuns.filter { !$0.running }
        guard !typed.isEmpty || !done.isEmpty else { return }
        if let cap = overTokenCap {
            append(ChatItem(id: "cap-\(items.count)", kind: .notice("This chat has used its \(Self.tokens(cap)) token cap, so Pitwall didn't send that. Raise the cap under Limits in the loadout to keep going.", isError: true)))
            return
        }
        if record?.remoteChannel != channel { updateRecord { $0.remoteChannel = channel } }
        // A message to an archived chat (typed, from the phone, an agent's result) brings it back.
        if record?.isArchived == true { updateRecord { $0.archivedAt = nil } }
        // Finished `!` commands go first, as Claude Code sends them; running ones wait.
        shellRuns.removeAll { !$0.running }
        let t = (done.map(\.context) + (typed.isEmpty ? [] : [typed])).joined(separator: "\n\n")
        // Back from the wall: its terminal must stop before the chat resumes.
        if let moved = record?.movedToTile {
            if wallTile != nil { Windows.shared.controller(forTile: moved)?.closeTile(moved) }
            updateRecord { $0.movedToTile = nil }
            append(ChatItem(id: "back-\(moved)", kind: .divider("Picked back up from the wall")))
        }
        let prompt = record?.transfer?.prompt(t) ?? t
        let out = engine.message(prompt, session: self)
        // An engine may hold the message until it's ready; it still has to be running.
        if out.isEmpty { if outputSink == nil && (link == nil || !running) { wantsStart = true; start() } } else { deliver(out) }
        if record?.title == nil {
            if channel == nil, record != nil { recordChatStart() }
            let display = Attachments.presentation(Attachments.split(typed))
            let words = display.text.isEmpty ? display.notes.first?.comments.first?.text ?? "" : display.text
            let title = !words.isEmpty ? ClaudeIntegration.name(fromTask: words) : done.first.map { "! " + $0.command } ?? "Attachment"
            updateRecord { $0.title = title }
        }
    }

    func interruptAndSend(_ text: String) {
        // Only a running turn is interrupted: between turns (a subagent or
        // background command still going) the message just goes.
        if engine.turnRunning, state == .working || state == .waiting {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, let steer = engine.steer(t, session: self) { deliver(steer); return }
            deliver(engine.interrupt(self))
        }
        send(text)
    }

    func interrupt() { deliver(engine.interrupt(self)) }

    /// A queued message, sent into the running turn instead of after it.
    func sendQueuedNow(_ i: Int) {
        guard queued.indices.contains(i) else { return }
        guard state != .waiting || !queued[i].contains("; report ") else { return }
        let text = queued.remove(at: i)
        interruptAndSend(text)
    }

    func dropQueued(_ i: Int) {
        if queued.indices.contains(i) { acknowledgeReports(in: queued.remove(at: i)) }
    }

    func answer(_ requestID: String, _ answer: PermissionAsk.Answer) {
        guard let i = items.firstIndex(where: { if case .ask(let a) = $0.kind { return a.requestID == requestID }; return false }),
              case .ask(let ask) = items[i].kind, ask.answer == nil else { return }
        workflow.answer(requestID, answer)
        deliver(engine.answer(ask, answer, session: self))
    }

    func answerQuestions(_ requestID: String, _ answers: [String: [String]]) {
        guard let i = items.firstIndex(where: { if case .ask(let a) = $0.kind { return a.requestID == requestID }; return false }),
              case .ask(let ask) = items[i].kind, ask.answer == nil else { return }
        deliver(engine.answerQuestions(ask, answers, session: self))
    }

    func setModel(_ m: String) {
        let changed = m != chosenModel
        if changed { WorkflowInsights.shared.record(.modelChanges) }
        updateRecord { $0.model = m }
        model = m
        if running { deliver(engine.setModel(m, session: self)) }
        if changed { noteLoadout("model", "Model set to " + (engine.models.first { $0.id == m }?.label ?? m)) }
    }

    func setEffort(_ e: String) {
        let changed = e != chosenEffort
        if changed { WorkflowInsights.shared.record(.effortChanges) }
        updateRecord { $0.effort = e }
        if running { deliver(engine.setEffort(e, session: self)) }
        if changed { noteLoadout("effort", "Effort set to " + (engine.efforts(for: chosenModel).first { $0.id == e }?.label ?? e).lowercased()) }
    }

    /// Fast or standard, for models that offer a faster tier; applies from the next turn.
    func setSpeed(_ v: String) {
        guard v != chosenSpeed else { return }
        let label = engine.models.first { $0.id == (chosenModel ?? model) }?.speeds?.first { $0.id == v }?.label ?? "Standard"
        editLoadout(.session, restart: false, note: ("speed", "Speed set to " + label.lowercased())) { $0.speed = v }
    }

    func setPermissionMode(_ requested: String) {
        guard let m = AgentAccess.bounded(requested, by: permissionCeiling, for: engine.kind) else { return }
        let changed = m != chosenPermissionMode
        let before = Store.shared.board(boardID)
        updateRecord { $0.permissionMode = m }
        applyPermissionMode(m, note: changed)
        if let before { HarnessSessions.shared.permissionsChanged(from: before, excluding: id) }
    }

    fileprivate func applyPermissionMode(_ m: String, note: Bool) {
        let lines = running ? engine.setPermissionMode(m, session: self) : []
        if note {
            noteLoadout("perms", "Permissions set to " + (engine.permissionModes.first { $0.id == m }?.label ?? m),
                        now: engine.permissionsApplyNow)
        }
        deliver(lines)
    }

    /// The turn was cut short to go on in another one: its end isn't a result.
    func skipDelegatedReport() {
        let through = lines
        updateRecord { r in
            if let d = r.delegation, d.reportedThrough < through { r.delegation?.reportedThrough = through }
        }
    }

    /// Items whose arrival already animated (or that were there when the chat opened).
    var arrived = Set<String>()
    /// The transcript has been read back from the log (the first connection caught up).
    @Published private(set) var loaded = false

    /// A divider saying a loadout change happened and when it applies. A second
    /// change before anything else happens replaces the first.
    func noteLoadout(_ field: String, _ text: String, now: Bool = false) {
        guard !items.isEmpty else { return }
        let busy = state == .working || state == .waiting
        let line = text + (busy && !now ? " (from next turn)" : "")
        if let last = items.last, last.id.hasPrefix("lo-\(field)-") {
            update(last.id) { $0.kind = .divider(line) }
        } else {
            append(ChatItem(id: "lo-\(field)-\(items.count)", kind: .divider(line)))
        }
    }

    /// Changes noted in the trailing loadout divider, by what changed.
    private var loadoutNotes: [(key: String, text: String)] = []

    /// One quiet divider for a run of loadout changes.
    /// A later change to the same thing replaces its note.
    func noteChange(_ key: String, _ text: String, afterTurn: Bool) {
        guard !items.isEmpty else { return }
        let id = items.last?.id ?? ""
        if !id.hasPrefix("lo-set-") { loadoutNotes = [] }
        loadoutNotes.removeAll { $0.key == key }
        loadoutNotes.append((key, text))
        let busy = state == .working || state == .waiting
        let line = loadoutNotes.map(\.text).joined(separator: "  ") + (busy ? (afterTurn ? " (after this turn)" : " (from next turn)") : "")
        if id.hasPrefix("lo-set-") { update(id) { $0.kind = .divider(line) } }
        else { append(ChatItem(id: "lo-set-\(items.count)", kind: .divider(line))) }
    }

    /// Tests: lines the session would send, instead of starting an engine.
    var outputSink: (([Data]) -> Void)?

    func deliver(_ out: [Data]) {
        guard !out.isEmpty else { return }
        if let outputSink { outputSink(out); return }
        if running, let link { out.forEach(link.send); return }
        outbox.append(contentsOf: out)
        if link == nil || !running { start() }
    }

    // MARK: Used by engines

    private var pendingText = ""
    private var pendingTokens = 0
    private var streamedAt = Date.distantPast
    private var streamQueued = false
    static let streamInterval: TimeInterval = 0.1

    /// Batch nearby deltas to limit how often we lay out the in-progress reply.
    /// The text is nil when only the token estimate moved.
    func stream(_ text: String?, tokens: Int) {
        pendingText += text ?? ""
        pendingTokens = max(pendingTokens, tokens)
        guard !streamQueued else { return }
        let wait = Self.streamInterval - Date().timeIntervalSince(streamedAt)
        if wait <= 0 { showStreamed(); return }
        streamQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + min(wait, Self.streamInterval)) { [weak self] in
            self?.streamQueued = false
            self?.showStreamed()
        }
    }

    private func showStreamed() {
        let text = pendingText, tokens = pendingTokens
        pendingText = ""
        streamedAt = Date()
        if !text.isEmpty { live.text += text }
        if tokens > turnTokens { turnTokens = tokens }
    }

    @Published private(set) var connectors: [ConnectorUse] = []
    @Published var revealTool: String?
    /// Choices made on a question that isn't sent yet, by request.
    struct QuestionDraft { var picks: [String: Set<String>], other: [String: String] }
    var questionDrafts: [String: QuestionDraft] = [:]
    private var activeCalls: [String: ConnectorUse] = [:]
    private var recentCalls: [ConnectorUse] = []

    private func track(_ item: ChatItem) {
        guard !isHistory else { return }
        if case .user = item.kind, item.parent == nil, state != .working { clearConnectors() }
        guard case .tool(let tool) = item.kind else { return }
        if tool.status == .running {
            guard let use = ConnectorUse(tool, itemID: item.parent ?? item.id) else { return }
            activeCalls[item.id] = use
            recentCalls.removeAll { $0.id == use.id }
            recentCalls.insert(use, at: 0)
            refreshConnectors()
        } else if let use = activeCalls.removeValue(forKey: item.id) {
            if let other = activeCalls.values.first(where: { $0.id == use.id }) {
                if let index = recentCalls.firstIndex(of: use) { recentCalls[index] = other }
                refreshConnectors()
                return
            }
            if replaying {
                recentCalls.removeAll { $0 == use }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                guard let self, !self.activeCalls.values.contains(where: { $0.id == use.id }) else { return }
                self.recentCalls.removeAll { $0 == use }
                self.refreshConnectors()
            }
        }
    }

    private func refreshConnectors() {
        guard !replaying, connectors != recentCalls else { return }
        connectors = recentCalls
        HarnessSessions.shared.objectWillChange.send()
    }

    private func clearConnectors() {
        activeCalls.removeAll()
        recentCalls.removeAll()
        refreshConnectors()
    }

    private func runningTool(at i: Int) -> Bool {
        if case .tool(let t) = items[i].kind { return t.status == .running }
        return false
    }

    func append(_ item: ChatItem) {
        if case .user(let text) = item.kind, text.hasPrefix(ConversationTransfer.start), record?.transfer?.sent == false {
            updateRecord { $0.transfer?.sent = true }
        }
        if case .user(let text) = item.kind, text.contains("; report ") { acknowledgeReports(in: text) }
        if workflow.live, index[item.id].map(runningTool(at:)) ?? true { workflow.received(item.kind) }
        track(item)
        if let i = index[item.id] {
            let parent = items[i].parent
            items[i] = item
            noteLinks(at: i, was: parent)
            noteSubagents(items[i], at: i)
            return
        }
        index[item.id] = items.count
        items.append(item)
        noteLinks(at: items.count - 1, was: nil)
        noteSubagents(item, at: items.count - 1)
        relay(item)
    }

    /// A message passed on to a subagent shows among its steps too.
    private func relay(_ item: ChatItem) {
        if case .user(let text) = item.kind, item.parent == nil,
           let id = subagentCalls.last(where: { subagent($0).map { text.hasPrefix(Self.relayHeader($0.sub)) } ?? false }),
           let sub = subagent(id)?.sub, index[item.id + "-relay"] == nil {
            append(ChatItem(id: item.id + "-relay", kind: .user(String(text.dropFirst(Self.relayHeader(sub).count))), parent: id))
        }
    }

    func update(_ id: String, _ change: (inout ChatItem) -> Void) {
        guard let i = index[id] else { return }
        let running = workflow.live && runningTool(at: i)
        let parent = items[i].parent
        change(&items[i])
        noteLinks(at: i, was: parent)
        if running { workflow.received(items[i].kind) }
        track(items[i])
        noteSubagents(items[i], at: i)
    }

    /// Keeps `childrenAt` and `askAt` right after the item at `i` is added or changed.
    private func noteLinks(at i: Int, was old: String?) {
        let item = items[i]
        if item.parent != old {
            if let old { childrenAt[old]?.removeAll { $0 == i } }
            if let p = item.parent {
                var at = childrenAt[p] ?? []
                at.insert(i, at: at.lastIndex { $0 < i }.map { $0 + 1 } ?? 0)
                childrenAt[p] = at
            }
        }
        if case .ask(let a) = item.kind, let t = a.toolUseID { askAt[t] = max(askAt[t] ?? i, i) }
    }

    // MARK: Subagents for the sidebar

    /// A subagent as the sidebar lists it, under its chat.
    struct SubagentEntry: Equatable, Identifiable {
        let id: String
        var sub: Subagent
    }
    /// This turn's subagents plus any still running from earlier ones, and
    /// background commands while they run.
    private(set) var sidebarSubagents: [SubagentEntry] = []
    /// Calls that started an agent or a background command, in order.
    private var subagentCalls: [String] = []
    /// Where the latest message from the user sits.
    private var lastUserAt = -1
    /// The log is being replayed: agents that finished long ago would flash by
    /// as running, so the sidebar's list waits for the end of it.
    private var replaying = false

    private func finishReplay() {
        guard replaying else { return }
        replaying = false
        refreshConnectors()
        refreshSidebarSubagents()
    }

    private func noteSubagents(_ item: ChatItem, at i: Int) {
        switch item.kind {
        case .user where item.parent == nil:
            guard i > lastUserAt else { return }
            lastUserAt = i
        case .tool(let t):
            guard let sub = t.sub, !sub.shell || sub.background else { return }
            if !subagentCalls.contains(item.id) { subagentCalls.append(item.id) }
        default:
            return
        }
        if !replaying && !isHistory { refreshSidebarSubagents() }
    }

    private func refreshSidebarSubagents() {
        let now: [SubagentEntry] = subagentCalls.compactMap { id in
            guard let i = index[id], case .tool(let t) = items[i].kind, let sub = t.sub else { return nil }
            let show = sub.shell ? sub.status == .running : i > lastUserAt || sub.status == .running
            return show ? SubagentEntry(id: id, sub: sub) : nil
        }
        guard now != sidebarSubagents else { return }
        sidebarSubagents = now
        HarnessSessions.shared.objectWillChange.send()
    }

    func item(_ id: String) -> ChatItem? { index[id].map { items[$0] } }

    /// A subagent's own steps, in order.
    func children(of id: String) -> [ChatItem] { childrenAt[id]?.map { items[$0] } ?? [] }

    /// Whether one of a subagent's steps is waiting for the user's OK.
    func needsAnswer(under id: String) -> Bool {
        childrenAt[id]?.contains { i in ask(forTool: items[i].id).map { $0.answer == nil } ?? false } ?? false
    }

    /// The engine started or stopped: nothing the old process ran is still
    /// going, and those tasks never report back.
    func endRunningTasks() {
        for id in items.compactMap({ if case .tool(let t) = $0.kind, t.sub?.status == .running { return $0.id }; return nil }) {
            update(id) { i in
                guard case .tool(var t) = i.kind, t.sub?.status == .running else { return }
                t.sub?.status = .stopped
                t.sub?.doing = nil
                t.sub?.endedAt = Date()
                if t.status == .running { t.status = .failed }
                i.kind = .tool(t)
            }
        }
    }

    /// Agents it started that are still going (background shell commands aren't agents).
    var runningSubagents: Bool {
        items.contains { if case .tool(let t) = $0.kind { return t.sub?.status == .running && t.sub?.shell != true }; return false }
    }

    /// Engine task ids of everything it started that's still going.
    var runningTaskIDs: [String] {
        items.compactMap { if case .tool(let t) = $0.kind, t.sub?.status == .running { return t.sub?.taskID }; return nil }
    }

    /// The approval attached to a tool call, if there is one.
    func ask(forTool id: String) -> PermissionAsk? {
        guard let i = askAt[id], case .ask(let a) = items[i].kind, a.toolUseID == id else { return nil }
        return a
    }

    /// Whether an approval shows inside its tool row rather than on its own.
    func isInline(_ a: PermissionAsk) -> Bool {
        guard let t = a.toolUseID, let i = item(t), case .tool = i.kind else { return false }
        return true
    }

    /// Steps and inline approvals already appear in the tool row. Exclude
    /// them before layout so each entry takes exactly one row in the stack.
    var transcriptRows: [ChatItem] {
        items.filter { item in
            guard item.parent == nil else { return false }
            if case .ask(let ask) = item.kind { return !isInline(ask) }
            return true
        }
    }

    /// Called by engines when a user message reaches the engine.
    func beginTurn(effort: String? = nil) {
        guard state != .working && state != .waiting else { return }
        turnEffort = effort ?? chosenEffort ?? engine.models.first { $0.id == (chosenModel ?? model) }?.defaultEffort
        turnStartedAt = Date()
        turnTokens = 0
    }

    var activity: Activity? {
        guard state == .working || state == .waiting else { return nil }
        if state == .waiting {
            let ask = items.reversed().lazy.compactMap { i -> PermissionAsk? in
                if case .ask(let a) = i.kind, a.answer == nil { return a }; return nil
            }.first
            if let ask, ask.isQuestion {
                let n = ask.questions?.count ?? 1
                return Activity(phase: .waiting, verb: n > 1 ? "Waiting for your answers" : "Waiting for your answer",
                                detail: n > 1 ? "\(n) questions" : ask.summary, since: turnStartedAt)
            }
            return Activity(phase: .waiting, verb: "Waiting for you", detail: ask.map { "\($0.tool) · \($0.summary)" }, since: turnStartedAt)
        }
        if !liveText.isEmpty {
            return Activity(phase: liveThinking ? .thinking : .writing, verb: liveThinking ? "Thinking" : "Writing", since: turnStartedAt)
        }
        for i in items.reversed() {
            // A subagent's own steps show through its call ("Delegating · Running ls").
            if i.parent != nil { continue }
            if case .tool(let t) = i.kind, t.status == .running {
                if let sub = t.sub {
                    return Activity(phase: .tool, verb: "Delegating", detail: sub.doing ?? sub.description, since: turnStartedAt)
                }
                return Activity(phase: .tool, verb: Activity.verb(forTool: t.name), detail: t.summary.isEmpty ? nil : t.summary, since: turnStartedAt)
            }
            if case .user = i.kind { break }
        }
        return Activity(phase: running ? .thinking : .starting, verb: running ? "Thinking" : "Waking up", since: turnStartedAt)
    }

    var openAsks: [PermissionAsk] {
        items.compactMap { i -> PermissionAsk? in if case .ask(let a) = i.kind, a.answer == nil { return a }; return nil }
    }

    private var currentTurnEditedFiles: Bool {
        for item in items.reversed() {
            if case .user = item.kind { break }
            if case .tool(let call) = item.kind, call.status == .done, call.diffs?.isEmpty == false { return true }
        }
        return false
    }

    private var replayChangedState = false

    private func notifyIfWaiting() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.state == .waiting else { return }
            NotificationCenter.default.post(name: HarnessSession.needsYou, object: self)
        }
    }

    func setState(_ s: AgentState) {
        guard s != state else { return }
        if workflow.live && s == .error { WorkflowInsights.shared.record(.errors) }
        if s != .working && s != .waiting { workflow.endRequests() }
        if !replaying && !isHistory { HarnessSessions.shared.objectWillChange.send() }
        if !replaying && loaded && s == .done && (state == .working || state == .waiting) {
            NotificationCenter.default.post(name: HarnessSession.finished, object: self)
        }
        if !replaying && loaded && s == .waiting { notifyIfWaiting() }
        state = s
        if s != .working && s != .waiting {
            clearConnectors()
            turnEffort = nil
            turnStartedAt = nil
            if restartPending { restartAfterTurn() }
        }
        // Publishing intermediate states would take finished chats through
        // Working and Needs you for old provider requests as history loads.
        if isHistory { return }
        if replaying {
            replayChangedState = true
            return
        }
        persistState(s, review: workflow.live && s == .done && (delegated || currentTurnEditedFiles))
    }

    private func persistState(_ s: AgentState, review: Bool, restoring: Bool = false) {
        let needs = s == .waiting
        updateRecord { r in
            if restoring && r.state == s && (r.needsYou == true) == needs { return }
            r.state = s
            if s == .waiting || s == .error { r.snoozedUntil = nil }
            if review { r.reviewPending = true }
            r.needsYou = needs
            if !restoring { r.lastActiveAt = Date() }
        }
    }
}

/// Live sessions by id, so every view of one shares its transcript.
/// Publishes when any session's state changes (for the Inbox).
final class HarnessSessions: ObservableObject {
    /// The engine's command. UI tests swap in a fake (PITWALL_CLAUDE_BIN,
    /// PITWALL_CODEX_BIN), but only in an isolated instance (PITWALL_HOME).
    static func binary(_ name: String) -> String {
        let env = ProcessInfo.processInfo.environment
        guard env["PITWALL_HOME"]?.isEmpty == false,
              let fake = env["PITWALL_\(name.uppercased())_BIN"], !fake.isEmpty else { return name }
        return fake
    }

    static let shared = HarnessSessions()
    private var live: [String: HarnessSession] = [:]

    /// A session already open, without opening it.
    func existing(_ id: String) -> HarnessSession? { live[id] }

    /// A parent, agent or workspace edit can affect multiple generations and
    /// providers. Notify running engines without baking inheritance into the child.
    func permissionsChanged(from old: Board, excluding id: String? = nil) {
        guard let previous = old.harness, let current = Store.shared.board(old.id)?.harness else { return }
        for chat in live.values where chat.boardID == old.id && chat.id != id {
            guard previous.session(chat.id) != nil, current.session(chat.id) != nil else { continue }
            let before = previous.permissions(of: chat.id, options: old.options)
            let after = chat.permissions
            let fallback = chat.engine.permissionModes[0].id
            if before.ceiling != after.ceiling || before.mode != after.mode { chat.objectWillChange.send() }
            if (before.mode ?? fallback) != (after.mode ?? fallback) {
                chat.applyPermissionMode(after.mode ?? fallback, note: true)
            }
        }
    }

    /// Follows every chat that may be busy, so its questions reach the Inbox
    /// before the user opens it.
    func connectActive() {
        for b in Store.shared.boards {
            for r in b.harness?.sessions ?? [] where !r.isArchived && (r.state == .working || r.state == .waiting || r.pendingReports?.isEmpty == false) {
                _ = session(r.id, boardID: b.id)
            }
        }
    }

    func session(_ id: String, boardID: String) -> HarnessSession? {
        if let s = live[id] { return s }
        guard let b = Store.shared.board(boardID), let r = b.harness?.session(id), let a = b.harness?.agent(r.agentID) else { return nil }
        let s = HarnessSession(record: r, boardID: boardID, engine: Self.engine(a.engine))
        live[id] = s
        if let f = r.forkedFrom { s.showForkHistory(f) }
        if let t = r.fromTile { s.append(ChatItem(id: "from-tile", kind: .divider("Continued from the terminal “\(t)” · earlier messages are in that conversation"))) }
        s.connect()
        return s
    }

    static func engine(_ kind: EngineKind) -> ChatEngine {
        switch kind {
        case .claude: return ClaudeEngine()
        case .codex: return CodexEngine()
        }
    }

    func forget(_ id: String) { live[id] = nil }

    /// An engine kept only for its lists (models, efforts, permissions).
    private static var catalogs: [EngineKind: ChatEngine] = [:]
    static func engineCatalog(_ kind: EngineKind) -> ChatEngine {
        if let e = catalogs[kind] { return e }
        let e = engine(kind)
        catalogs[kind] = e
        return e
    }
}
