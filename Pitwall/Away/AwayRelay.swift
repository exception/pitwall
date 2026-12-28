import AppKit
import IOKit.pwr_mgt

/// Sends approvals and questions to the user's phone while they're away, and
/// applies the answers. Outbound connections only (Telegram long-poll, Slack
/// Socket Mode). Only the paired owner can answer; every request carries a
/// one-time token that expires after 30 minutes; "Always allow" stays on the Mac.
final class AwayRelay: ObservableObject {
    static let shared = AwayRelay()

    @Published private(set) var config = ChannelsConfig.load()
    /// Screen locked, idle, or Away turned on by hand.
    @Published private(set) var away = false
    @Published private(set) var reason = ""
    /// Waiting for "/start <code>" (Telegram) or "pair <code>" (Slack).
    @Published var pairing: (channel: String, code: String)?
    /// Agents are working, so the Mac is kept from idle-sleeping.
    @Published private(set) var keepingAwake = false
    /// Last outcome per channel, for Settings ("Sent a test message").
    @Published var lastNote: [String: String] = [:]

    lazy var telegram = TelegramChannel { [weak self] in self?.config.telegram ?? .init() }
    lazy var slack = SlackChannel { [weak self] in self?.config.slack ?? .init() }
    var allChannels: [AwayChannel] { [telegram, slack] }
    var readyChannels: [AwayChannel] { allChannels.filter(\.isReady) }

    static let expiry: TimeInterval = 30 * 60

    private enum Target {
        case chat(board: String, session: String, request: String, questions: [AskQuestion]?)
        case wall(pending: String, tile: String)
    }

    private struct Sent {
        var key: String
        var token: String
        var target: Target
        var headline: String
        var refs: [MessageRef] = []
        var sentAt = Date()
        var resolvedHere = false
    }

    @Published private(set) var forwarded: [String: [String]] = [:]
    private var sent: [String: Sent] = [:] {
        didSet {
            var channels: [String: Set<String>] = [:]
            for message in sent.values where !message.resolvedHere {
                guard case .chat(_, let id, _, _) = message.target, !message.refs.isEmpty else { continue }
                channels[id, default: []].formUnion(message.refs.map(\.channel))
            }
            let next = channels.mapValues { $0.sorted() }
            if next != forwarded { forwarded = next }
        }
    }

    func takeBack(_ id: String) {
        guard let chat = Store.shared.findChat(id) else { return }
        Store.shared.update(chat.board.id) { board in
            guard let index = board.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
            board.harness?.sessions[index].remoteChannel = nil
        }
    }

    /// Messages about a chat (cards, notices, approvals): a reply to one goes to that chat.
    var chatRefs: [MessageRef: String] = [:]
    private var tokens: [String: String] = [:]
    private var firstSeen: [String: Date] = [:]
    private var lastStates: [String: AgentState] = [:]
    private var timer: Timer?
    private var locked = false
    private var sleepAssertion: IOPMAssertionID = 0
    private var statusItem: NSStatusItem?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        // Chats announce finishing: an open chat goes done → idle too fast for a poll.
        NotificationCenter.default.addObserver(forName: HarnessSession.finished, object: nil, queue: .main) { [weak self] n in
            guard let self, let s = n.object as? HarnessSession else { return }
            self.computeAway()
            guard self.away, Prefs.shared.awayDoneNotices, Store.shared.findChat(s.id) != nil else { return }
            self.sendChatNotice(s.id)
        }
        for c in allChannels {
            c.onEvent = { [weak self, weak c] e in
                guard let self, let c else { return }
                self.handle(e, from: c)
            }
            c.start()
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.locked = true; self?.tick() }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.locked = false; self?.tick() }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func update(_ change: (inout ChannelsConfig) -> Void) {
        change(&config)
        config.save()
        DispatchQueue.main.async { MiniApp.shared.sync() }
    }

    /// A channel's token changed: reconnect it.
    func restart(_ c: AwayChannel) {
        c.stop()
        c.start()
    }

    // MARK: Away

    private var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func computeAway() {
        let p = Prefs.shared
        let (a, r): (Bool, String)
        if p.awayManual { (a, r) = (true, "Away is on") }
        else if locked { (a, r) = (true, "Screen locked") }
        else if idleSeconds >= p.awayIdleMinutes * 60 { (a, r) = (true, "No input for \(Int(p.awayIdleMinutes)) min") }
        else { (a, r) = (false, "") }
        if a != away { away = a }
        if r != reason { reason = r }
    }

    // MARK: Tick

    func tick() {
        computeAway()
        updateKeepAwake()
        updateStatusItem()
        let open = openRequests()
        let now = Date()
        for (key, _) in open where firstSeen[key] == nil { firstSeen[key] = now }
        // Answered on the Mac (or gone): say so on the phone.
        for (key, s) in sent where open[key] == nil {
            if !s.resolvedHere { for r in s.refs { channel(r.channel)?.edit(r, text: s.headline + "\n\n" + AwayFormat.italic("Answered on the Mac.")) } }
            sent[key] = nil
            tokens[s.token] = nil
        }
        firstSeen = firstSeen.filter { open[$0.key] != nil }
        guard !readyChannels.isEmpty else { lastStates = currentStates(); return }
        let waitLimit = Prefs.shared.awayUnansweredMinutes * 60
        // A send that reached no phone (offline, bot not started yet) is tried again each minute.
        for (key, s) in sent where s.refs.isEmpty && now.timeIntervalSince(s.sentAt) > 60 {
            sent[key] = nil
            tokens[s.token] = nil
        }
        for (key, req) in open where sent[key] == nil {
            guard req.relay else { continue }
            let age = now.timeIntervalSince(firstSeen[key] ?? now)
            guard away || age >= waitLimit else { continue }
            post(key: key, req)
        }
        doneNotices()
    }

    private struct Request {
        var target: Target
        var text: String
        var headline: String
        var buttons: [[ChannelButton]]
        var relay: Bool
    }

    private func openRequests() -> [String: Request] {
        var out: [String: Request] = [:]
        let store = Store.shared
        for b in store.boards {
            for r in b.harness?.sessions ?? [] {
                guard let live = HarnessSessions.shared.existing(r.id) else { continue }
                let agent = b.harness?.agent(r.agentID)?.name ?? "Agent"
                let relay = live.resolved(\.awayRelay)?.value ?? true
                for a in live.openAsks {
                    let key = "c:\(r.id):\(a.requestID)"
                    let place = AwayFormat.literal("\(b.name) · \(r.displayTitle)")
                    if let qs = a.questions {
                        let head = "❓ " + AwayFormat.bold("\(agent) asks") + "\n" + place
                        var text = head + "\n\n"
                        var buttons: [[ChannelButton]] = []
                        if qs.count == 1, let q = qs.first {
                            text += AwayFormat.literal(q.text)
                            if q.allowsOther { text += "\n\n" + AwayFormat.italic("Tap a choice, or reply to this message to answer in your own words.") }
                            buttons = q.options.enumerated().map { [ChannelButton(label: $0.element.label, data: "T:o\($0.offset)")] }
                        } else {
                            text += qs.map { "• " + AwayFormat.literal($0.text) }.joined(separator: "\n")
                                + "\n\n" + AwayFormat.italic("Several questions: answer them on the Mac.")
                        }
                        out[key] = Request(target: .chat(board: b.id, session: r.id, request: a.requestID, questions: qs),
                                           text: text, headline: head, buttons: buttons, relay: relay)
                    } else {
                        let head = Self.approvalHead(agent: agent, place: place, tool: a.tool, summary: a.summary)
                        out[key] = Request(target: .chat(board: b.id, session: r.id, request: a.requestID, questions: nil),
                                           text: head, headline: head,
                                           buttons: Self.approvalButtons(always: a.canAlways, chat: r.id),
                                           relay: relay)
                    }
                }
            }
        }
        for p in ApprovalCenter.shared.pending {
            guard let (b, t) = store.findTile(p.tileID) else { continue }
            let head = Self.approvalHead(agent: t.displayName, place: AwayFormat.literal("\(b.name) · on the wall"), tool: p.tool, summary: p.summary)
            out["w:" + p.id] = Request(target: .wall(pending: p.id, tile: p.tileID),
                                       text: head, headline: head,
                                       buttons: Self.approvalButtons(always: p.canAlwaysAllow, chat: nil),
                                       relay: b.harness?.defaults?.awayRelay ?? true)
        }
        return out
    }

    /// An approval: who wants to do what, and where. Commands verbatim, files
    /// by path. File contents, diffs and env values never leave the Mac.
    static func approvalHead(agent: String, place: String, tool: String, summary: String) -> String {
        let s = String(summary.prefix(600))
        let (verb, body): (String, String) = switch tool {
        case "Bash", "commandExecution", "Shell", "shell": ("wants to run", AwayFormat.code(s))
        case "Write": ("wants to create a file", AwayFormat.code(s))
        case "Edit", "MultiEdit", "fileChange", "NotebookEdit": ("wants to edit", AwayFormat.code(s))
        case "WebFetch": ("wants to fetch", AwayFormat.code(s))
        default:
            tool.hasPrefix("mcp__")
                ? ("wants to use " + tool.split(separator: "__").dropFirst().joined(separator: " › "), s.isEmpty ? "" : AwayFormat.code(s))
                : ("wants to use " + tool, s.isEmpty ? "" : AwayFormat.code(s))
        }
        return "🔐 " + AwayFormat.bold("\(agent) \(verb)") + "\n" + place + (body.isEmpty ? "" : "\n" + body)
    }

    static func approvalButtons(always: Bool, chat: String?) -> [[ChannelButton]] {
        var top = [ChannelButton(label: "Allow once", data: "T:a")]
        if always { top.append(ChannelButton(label: "Always allow", data: "T:A")) }
        var rows = [top, [ChannelButton(label: "Deny", data: "T:d")]]
        if let chat { rows[1].append(ChannelButton(label: "⚙︎ Chat", data: "c|\(chat)|card")) }
        return rows
    }

    private func post(key: String, _ req: Request) {
        var token = ""
        repeat { token = Self.newToken() } while tokens[token] != nil
        var s = Sent(key: key, token: token, target: req.target, headline: req.headline)
        sent[key] = s
        tokens[token] = key
        let buttons = req.buttons.map { row in row.map { ChannelButton(label: $0.label, data: $0.data.replacingOccurrences(of: "T:", with: token + ":")) } }
        for c in readyChannels {
            c.send(req.text, buttons: buttons) { [weak self] ref in
                guard let self, let ref, self.sent[key] != nil else { return }
                self.sent[key]?.refs.append(ref)
                if case .chat(_, let session, _, _) = req.target { self.chatRefs[ref] = session }
            }
        }
        s.refs = []
    }

    static func newToken() -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<12).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    private func channel(_ id: String) -> AwayChannel? { allChannels.first { $0.id == id } }

    private func owner(of c: AwayChannel) -> String? {
        c.id == "telegram" ? config.telegram.ownerID : config.slack.ownerID
    }

    // MARK: Answers

    private func handle(_ e: ChannelEvent, from c: AwayChannel) {
        switch e {
        case .text(let text, let sender, let chat):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let p = pairing, p.channel == c.id, t.lowercased().hasSuffix(p.code), t.lowercased().hasPrefix(c.id == "telegram" ? "/start" : "pair") {
                pair(c, sender: sender, chat: chat)
                return
            }
            guard sender == owner(of: c) else { return }
            switch t.lowercased().split(separator: "@").first.map(String.init) ?? "" {
            case "status", "/status": c.send(statusText(), buttons: []) { _ in }
            case "chats", "/chats": sendChatList(via: c)
            case "aws", "/aws": AWSSignIn.shared.sendList(via: c)
            case "help", "/help", "/start":
                c.send(AwayFormat.bold("Pitwall") + "\n/chats: your chats, to change model, effort or permissions, or stop one\n/status: what's working and what's waiting\n/aws: sign your Mac in to AWS\n\n"
                       + AwayFormat.italic("Reply to any message about a chat to send it a message."), buttons: []) { _ in }
            default: break
            }
        case .button(let data, let sender, let ref, let ackID):
            guard sender == owner(of: c) else { if let ackID { c.acknowledge(ackID, text: "Only the paired account can answer.") }; return }
            if data.hasPrefix("c|") {
                chatControl(data, ref: ref, via: c, ackID: ackID)
                return
            }
            if data.hasPrefix("s|") {
                AWSSignIn.shared.pressed(data, via: c, ackID: ackID)
                return
            }
            let parts = data.split(separator: ":").map(String.init)
            guard parts.count == 2, let key = tokens[parts[0]], let s = sent[key] else {
                if let ackID { c.acknowledge(ackID, text: "Already answered.") }
                c.edit(ref, text: AwayFormat.italic("This request is no longer open."))
                return
            }
            if Date().timeIntervalSince(s.sentAt) > Self.expiry {
                if let ackID { c.acknowledge(ackID, text: "Expired") }
                for r in s.refs { channel(r.channel)?.edit(r, text: s.headline + "\n\n" + AwayFormat.italic("Expired: answer it on the Mac.")) }
                sent[key]?.resolvedHere = true
                return
            }
            if let ackID { c.acknowledge(ackID, text: nil) }
            apply(key, s, action: parts[1], text: nil, via: c)
        case .reply(let text, let sender, let to):
            guard sender == owner(of: c) else { return }
            if let (key, s) = sent.first(where: { $0.value.refs.contains(to) }), Date().timeIntervalSince(s.sentAt) <= Self.expiry,
               case .chat(_, _, _, let qs?) = s.target, qs.count == 1 {
                apply(key, s, action: "text", text: text, via: c)
            } else if let sid = chatRefs[to] {
                sendToChat(sid, text, via: c)
            } else {
                c.send(AwayFormat.italic("Replies go to a chat: reply to a message about one, or use /chats."), buttons: []) { _ in }
            }
        }
    }

    private func apply(_ key: String, _ s: Sent, action: String, text: String?, via c: AwayChannel) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        var outcome = ""
        switch s.target {
        case .chat(let board, let session, let request, let questions):
            guard let live = HarnessSessions.shared.session(session, boardID: board) else { return }
            if let q = questions?.first {
                let answer: String
                if action == "text", let text { answer = text }
                else if action.hasPrefix("o"), let i = Int(action.dropFirst()), q.options.indices.contains(i) { answer = q.options[i].label }
                else { return }
                live.answerQuestions(request, [q.id: [answer]])
                outcome = "Answered “\(answer)”"
            } else {
                let answer: PermissionAsk.Answer = action == "A" ? .allowAlways : action == "a" ? .allow : .deny
                live.answer(request, answer)
                outcome = answer == .allowAlways ? "Always allowed" : answer == .allow ? "Allowed" : "Denied"
            }
            live.append(ChatItem(id: "away-\(request)", kind: .divider("\(outcome) from \(c.title) at \(time)")))
        case .wall(let pending, let tile):
            let d: ApprovalCenter.Decision = action == "A" ? .allowAlways : action == "a" ? .allow : .deny
            ApprovalCenter.shared.decide(pending, d)
            outcome = d == .allowAlways ? "Always allowed" : d == .allow ? "Allowed" : "Denied"
            Timelines.shared.add(tile, .message, "\(outcome) from \(c.title)")
        }
        sent[key]?.resolvedHere = true
        for r in s.refs { channel(r.channel)?.edit(r, text: s.headline + "\n\n" + AwayFormat.bold("✓ \(outcome)") + " · \(time)") }
    }

    // MARK: Done notices and status

    private func currentStates() -> [String: AgentState] {
        var out: [String: AgentState] = [:]
        for b in Store.shared.boards {
            for r in b.harness?.sessions ?? [] { out["c:" + r.id] = r.state }
            for t in b.tiles where t.kind == .agent { out["t:" + t.id] = t.state }
        }
        return out
    }

    private func doneNotices() {
        let now = currentStates()
        defer { lastStates = now }
        guard away, Prefs.shared.awayDoneNotices, !lastStates.isEmpty else { return }
        for (key, s) in now where key.hasPrefix("t:") && s == .done && (lastStates[key] == .working || lastStates[key] == .waiting) {
            var text = ""
            if let (b, t) = Store.shared.findTile(String(key.dropFirst(2))) {
                text = "✓ " + AwayFormat.bold("\(t.displayName) finished") + "\n" + AwayFormat.literal("\(b.name) · on the wall")
                if let m = t.statusMessage, !m.isEmpty { text += "\n\n" + AwayFormat.literal(String(m.prefix(600))) }
            }
            guard !text.isEmpty else { continue }
            for c in readyChannels { c.send(text, buttons: []) { _ in } }
        }
    }

    func statusText() -> String {
        var working: [String] = [], waiting: [String] = []
        for b in Store.shared.boards {
            for r in b.harness?.sessions ?? [] {
                let name = "\(b.harness?.agent(r.agentID)?.name ?? "Agent") · \(r.displayTitle)"
                if r.state == .working { working.append(name) } else if r.state == .waiting { waiting.append(name) }
            }
            for t in b.tiles where t.kind == .agent {
                let name = "\(t.displayName) · \(b.name) (wall)"
                if t.state == .working { working.append(name) } else if t.state == .waiting { waiting.append(name) }
            }
        }
        if working.isEmpty && waiting.isEmpty { return AwayFormat.italic("Nothing is working or waiting.") }
        var out = ""
        if !waiting.isEmpty { out += AwayFormat.bold("Waiting on you") + "\n" + waiting.map { "• " + AwayFormat.literal($0) }.joined(separator: "\n") }
        if !working.isEmpty { out += (out.isEmpty ? "" : "\n\n") + AwayFormat.bold("Working") + "\n" + working.map { "• " + AwayFormat.literal($0) }.joined(separator: "\n") }
        return out
    }

    // MARK: Pairing

    func startPairing(_ c: AwayChannel) {
        pairing = (c.id, String(format: "%04d", Int.random(in: 0...9999)))
    }

    private func pair(_ c: AwayChannel, sender: String, chat: String) {
        update { cfg in
            if c.id == "telegram" { cfg.telegram.ownerID = sender; cfg.telegram.chatID = chat }
            else { cfg.slack.ownerID = sender; cfg.slack.channelID = chat }
        }
        pairing = nil
        lastNote[c.id] = "Paired"
        c.send("✓ " + AwayFormat.bold("Pitwall is paired") + "\nApprovals and questions come here while you're away.\n\n/chats: change a chat's model, effort or permissions\n/status: what's working and waiting\n"
               + AwayFormat.italic("Reply to a message about a chat to send it a message."), buttons: []) { _ in }
    }

    func unpair(_ c: AwayChannel) {
        for board in Store.shared.boards {
            for chat in board.harness?.sessions ?? [] where chat.remoteChannel == c.id { takeBack(chat.id) }
        }
        update { cfg in
            if c.id == "telegram" { cfg.telegram = .init() } else { cfg.slack = .init() }
        }
    }

    // MARK: Keep awake, menu bar

    private func updateKeepAwake() {
        let working = Store.shared.boards.contains { b in
            (b.harness?.sessions.contains { $0.state == .working } ?? false) || b.tiles.contains { $0.kind == .agent && $0.state == .working }
        }
        guard working != keepingAwake else { return }
        keepingAwake = working
        if working {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Pitwall agents are working" as CFString, &sleepAssertion)
        } else if sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    private var statusSignature = ""

    /// Shown only while something is going on: Away, or keeping the Mac awake.
    private func updateStatusItem() {
        let show = away || keepingAwake
        let sig = "\(show)\(away)\(reason)\(keepingAwake)\(Prefs.shared.awayManual)"
        guard sig != statusSignature else { return }
        statusSignature = sig
        if !show { if let s = statusItem { NSStatusBar.system.removeStatusItem(s); statusItem = nil }; return }
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        }
        let symbol = away ? "antenna.radiowaves.left.and.right" : "cup.and.saucer"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: away ? "Pitwall: away" : "Pitwall: keeping the Mac awake")
        let menu = NSMenu()
        let head = NSMenuItem(title: away ? "Away · \(reason)" : "Here", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        if keepingAwake {
            let k = NSMenuItem(title: "Keeping the Mac awake while agents work", action: nil, keyEquivalent: "")
            k.isEnabled = false
            menu.addItem(k)
        }
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: Prefs.shared.awayManual ? "Turn Away off" : "Turn Away on", action: #selector(toggleAway), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        statusItem?.menu = menu
    }

    @objc func toggleAway() {
        Prefs.shared.awayManual.toggle()
        tick()
    }
}
