import Foundation

/// What the Mini App sees and does, as plain JSON. Main thread only.
enum MiniAppAPI {
    struct Failure: Error { var message: String }

    private static func ms(_ d: Date) -> Double { (d.timeIntervalSince1970 * 1000).rounded() }

    // MARK: Snapshot

    static func snapshot() -> [String: Any] {
        let store = Store.shared
        var workspaces: [[String: Any]] = [], agents: [[String: Any]] = [], chats: [[String: Any]] = []
        var asks: [[String: Any]] = [], tiles: [[String: Any]] = []
        var engines: [String: Any] = [:]
        for kind in EngineKind.allCases { engines[kind.rawValue] = engineInfo(HarnessSessions.engineCatalog(kind)) }
        ArchiveHints.shared.start()
        let hints = ArchiveHints.shared.hints

        for b in store.boards {
            let folder: String = b.root.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? ""
            let w: [String: Any] = ["id": b.id, "name": b.name, "color": b.colorIndex, "mode": b.currentMode.rawValue, "folder": folder]
            workspaces.append(w)
            let h = b.harness
            for a in h?.agents ?? [] {
                let fallback: String = HarnessSessions.engineCatalog(a.engine).models.first { $0.isDefault }?.id ?? ""
                let o: [String: Any] = ["id": a.id, "ws": b.id, "name": a.name, "engine": a.engine.rawValue, "color": a.colorIndex,
                                        "model": a.model ?? fallback]
                agents.append(o)
            }
            // Open chats, then the most recently archived (the phone folds those away).
            let recent = (h?.activeSessions ?? []).sorted { $0.lastActiveAt > $1.lastActiveAt }.prefix(80)
            for r in Array(recent) + (h?.archivedSessions ?? []).prefix(30) {
                guard let a = h?.agent(r.agentID) else { continue }
                let live = HarnessSessions.shared.existing(r.id)
                let e = live?.engine ?? HarnessSessions.engineCatalog(a.engine)
                let defaultModel: String? = e.models.first { $0.isDefault }?.id
                let model: String? = live?.chosenModel ?? r.model ?? a.model ?? defaultModel
                var c: [String: Any] = ["id": r.id, "ws": b.id, "agent": a.id, "title": r.displayTitle, "state": r.state.rawValue]
                c["at"] = ms(r.lastActiveAt)
                c["preview"] = r.preview ?? ""
                c["fav"] = r.favorite == true
                if let at = r.archivedAt { c["archived"] = ms(at) }
                if let hint = hints[r.id] { c["hint"] = hint.reason; c["hintShort"] = hint.short }
                c["model"] = model ?? ""
                let defaultEffort: String? = e.models.first { $0.id == model }?.defaultEffort
                let effort: String? = live?.chosenEffort ?? r.effort ?? a.effort ?? defaultEffort
                c["effort"] = effort ?? ""
                let perm: String? = live?.chosenPermissionMode ?? h?.permissionMode(of: r.id, options: b.options) ?? e.permissionModes.first?.id
                c["perm"] = perm ?? ""
                let cost: Double = live?.costUSD ?? r.costUSD ?? 0
                c["cost"] = cost
                let cwd: String = r.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? ""
                c["folder"] = cwd.contains("/scratch/") ? "" : cwd
                chats.append(c)
                for q in live?.openAsks ?? [] { asks.append(ask(q, chat: r.id, ws: b.id)) }
            }
            for t in b.tiles where [.terminal, .agent, .logs, .run, .pr, .remote].contains(t.kind) {
                let kind: String = switch t.kind {
                case .agent, .remote: "agent"
                case .pr: "pr"
                case .run: "server"
                default: t.command?.contains("claude") == true || t.command?.contains("codex") == true ? "agent" : "terminal"
                }
                let dir: String? = t.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath }
                let sub: String = t.statusMessage ?? t.task ?? t.branch ?? dir ?? ""
                let o: [String: Any] = ["id": t.id, "ws": b.id, "kind": kind, "title": t.displayName, "state": t.state.rawValue,
                                        "sub": sub, "readable": t.isTerminalBacked && t.sessionID != nil]
                tiles.append(o)
            }
        }
        for p in ApprovalCenter.shared.pending {
            guard let (b, t) = store.findTile(p.tileID) else { continue }
            var o: [String: Any] = ["id": "w:" + p.id, "ws": b.id, "tile": t.id, "who": t.displayName, "kind": "tool"]
            o["tool"] = p.tool
            o["summary"] = p.summary
            o["detail"] = p.detail ?? ""
            o["canAlways"] = p.canAlwaysAllow
            o["at"] = ms(p.createdAt)
            asks.append(o)
        }
        return ["workspaces": workspaces, "agents": agents, "chats": chats, "asks": asks, "tiles": tiles,
                "engines": engines, "current": store.currentBoardID ?? "", "macs": macs(), "aws": aws()]
    }

    /// Connected Macs: this one first, then the others with their workspaces.
    private static func macs() -> [[String: Any]] {
        let m = Mesh.shared
        guard let me = m.me else { return [] }
        let canAdd = !m.isSatellite
        var out: [[String: Any]] = [["id": me.id, "name": me.name, "self": true, "online": true, "hub": !m.isSatellite && !m.satellites.isEmpty, "canAdd": canAdd]]
        for x in m.macs {
            out.append(["id": x.id, "name": x.name, "online": x.online, "hub": x.isHub, "via": x.via ?? "",
                        "spaces": x.spaces.map { ["name": $0.name, "color": $0.color, "agents": $0.agents, "working": $0.working, "needs": $0.needs] }])
        }
        return out
    }

    /// AWS SSO sessions on this Mac, with the sign-in that's open or just ended.
    private static func aws() -> [[String: Any]] {
        let s = AWSSignIn.shared
        return s.targets.map { t in
            var o: [String: Any] = ["name": t.name, "profiles": t.profiles, "status": "idle"]
            if let a = s.attempts[t.name] {
                o["id"] = a.id
                o["status"] = a.status.rawValue
                o["who"] = a.who
                if let c = a.code { o["code"] = c }
                if let u = a.url { o["url"] = u.absoluteString }
                if let p = a.target.portal { o["portal"] = p.absoluteString }
                if let e = a.error { o["error"] = e }
            }
            return o
        }
    }

    private static func engineInfo(_ e: ChatEngine) -> [String: Any] {
        let models = e.models.filter { !$0.isOlder }.map { m -> [String: Any] in
            let efforts: [[String: String]] = e.efforts(for: m.id).map { ["id": $0.id, "label": $0.label] }
            return ["id": m.id, "label": m.label, "default": m.isDefault, "defaultEffort": m.defaultEffort ?? "", "efforts": efforts]
        }
        return ["models": models, "efforts": e.efforts.map { ["id": $0.id, "label": $0.label] },
                "perms": e.permissionModes.map { ["id": $0.id, "label": $0.label, "detail": $0.detail] }]
    }

    private static func ask(_ q: PermissionAsk, chat: String, ws: String) -> [String: Any] {
        var o: [String: Any] = ["id": "c:\(chat):\(q.requestID)", "ws": ws, "chat": chat, "tool": q.tool,
                                "summary": q.summary, "detail": q.detail ?? "", "canAlways": q.canAlways]
        if let qs = q.questions {
            o["kind"] = "question"
            o["questions"] = qs.map { q -> [String: Any] in
                let options: [[String: String]] = q.options.map { ["label": $0.label, "detail": $0.detail] }
                return ["id": q.id, "header": q.header, "text": q.text, "multi": q.multiSelect, "other": q.allowsOther, "options": options]
            }
        } else {
            o["kind"] = "tool"
        }
        return o
    }

    // MARK: A chat

    static func chat(_ id: String) -> [String: Any] {
        guard let c = Store.shared.findChat(id), let s = HarnessSessions.shared.session(id, boardID: c.board.id) else {
            return ["id": id, "gone": true, "items": []]
        }
        var out: [[String: Any]] = []
        for i in s.items where i.parent == nil {
            switch i.kind {
            case .user(let t):
                let (text, paths) = Attachments.split(t)
                let files: [[String: Any]] = paths.map { ["path": $0, "name": AttachmentStrip.displayName($0), "image": Attachments.isImage($0)] }
                out.append(["k": "user", "id": i.id, "text": text, "files": files])
            case .assistant(let t): out.append(["k": "agent", "id": i.id, "text": t])
            case .thinking: continue
            case .tool(let t) where PhoneCard.sendID(t) != nil:
                if let p = PhoneSends.shared.find(PhoneCard.sendID(t)!) { out.append(phone(p, item: i.id)) }
            case .tool(let t):
                var res = ""
                switch t.status {
                case .running: res = "…"
                case .denied: res = "Denied"
                case .failed: res = "Failed"
                case .done:
                    if let d = t.diffs, !d.isEmpty {
                        let add = d.reduce(0) { $0 + $1.added }, del = d.reduce(0) { $0 + $1.removed }
                        res = "+\(add) −\(del)"
                    } else if let r = t.result {
                        res = String(r.split(separator: "\n", omittingEmptySubsequences: true).first ?? "").prefix(60).description
                    }
                }
                out.append(["k": "tool", "id": i.id, "name": t.name, "arg": t.sub?.description ?? t.summary, "res": res, "status": "\(t.status)"])
            case .ask(let a):
                // Answered asks are already told by their tool row and the "Allowed from …" line.
                if a.answer == nil { out.append(["k": "ask", "id": i.id, "ask": "c:\(id):\(a.requestID)"]) }
            case .notice(let t, let err): out.append(["k": "notice", "id": i.id, "text": t, "err": err])
            case .divider(let t): out.append(["k": "divider", "id": i.id, "text": t])
            case .turnEnd(let t):
                out.append(["k": "turn", "id": i.id, "text": ChatItemView.turnLabel(t)])
            }
        }
        // The phone shows this many; the rest of a long chat may not be read yet.
        if out.count < 160, s.loaded { s.loadOlder() }
        let busy = s.state == .working || s.state == .waiting
        var o: [String: Any] = ["id": id, "items": Array(out.suffix(160)), "state": s.state.rawValue, "queued": s.queued]
        if busy, let a = s.activity {
            o["activity"] = [a.verb, a.detail].compactMap { $0 }.joined(separator: " · ")
            // The Mac's activity bar: what it's doing, since when, how much it has written.
            let phase: String = switch a.phase { case .starting: "starting"; case .thinking: "thinking"; case .writing: "writing"; case .tool: "tool"; case .waiting: "waiting" }
            var bar: [String: Any] = ["phase": phase, "verb": a.verb, "detail": a.detail ?? ""]
            if let since = a.since { bar["since"] = ms(since) }
            if s.turnTokens > 0 { bar["tokens"] = ActivityBar.tokens(s.turnTokens) }
            o["bar"] = bar
            if !s.liveText.isEmpty { o["live"] = String(s.liveText.suffix(4000)) }
        }
        return o
    }

    /// A send_to_phone card: the message, and its files by index.
    static func phone(_ p: PhoneSend, item: String? = nil) -> [String: Any] {
        var o: [String: Any] = ["k": "phone", "id": item ?? p.id, "sent": p.id, "text": p.text, "status": p.status.rawValue,
                                "from": p.fromName, "at": ms(p.sentAt),
                                "files": p.files.enumerated().map { ["i": $0.offset, "name": $0.element.name, "kind": $0.element.kind.rawValue, "size": $0.element.size] }]
        if let t = p.title { o["title"] = t }
        if let e = p.error { o["error"] = e }
        return o
    }

    static func peek(_ tileID: String) -> String {
        guard let t = Store.shared.findTile(tileID)?.tile, let sid = t.sessionID, t.isTerminalBacked,
              let text = Sessions.scrollback(sid, bytes: 12000) else { return "(no output)" }
        let lines = Sessions.plain(text).split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(60).joined(separator: "\n")
    }

    // MARK: Actions

    static func act(_ op: String, _ b: [String: Any]) throws -> Any {
        func str(_ k: String) throws -> String {
            guard let v = b[k] as? String, !v.isEmpty else { throw Failure(message: "Missing \(k)") }
            return v
        }
        func live(_ id: String) throws -> HarnessSession {
            guard let c = Store.shared.findChat(id), let s = HarnessSessions.shared.session(id, boardID: c.board.id) else {
                throw Failure(message: "That chat is gone")
            }
            return s
        }
        switch op {
        case "awssignin":
            switch AWSSignIn.shared.start(try str("name"), who: "you, from the Mini App", posts: false) {
            case .failure(let e): throw Failure(message: e.message)
            case .success(let a): return ["id": a.id]
            }
        case "awscancel":
            AWSSignIn.shared.cancel(try str("id"))
            return ["ok": true]
        case "macpair":
            // A pairing QR scanned with Telegram's scanner.
            if let e = Mesh.shared.pair(uri: try str("offer")) { throw Failure(message: e) }
            return ["ok": true]
        case "send":
            let id = try str("chat"), s = try live(id)
            let text = try message(b, chat: id)
            let busy = s.state == .working || s.state == .waiting
            s.send(text, via: "telegram")
            return ["queued": busy]
        case "new":
            let wsID = try str("ws"), agentID = try str("agent")
            guard let board = Store.shared.board(wsID), let agent = board.harness?.agent(agentID) else { throw Failure(message: "No such agent") }
            let r = HarnessSessionRecord(agentID: agent.id, cwd: board.root ?? AppModel.scratchFolder(agent))
            Store.shared.update(wsID) { $0.harness?.sessions.append(r) }
            guard let s = HarnessSessions.shared.session(r.id, boardID: wsID) else { throw Failure(message: "Couldn't open the chat") }
            if let m = b["model"] as? String, !m.isEmpty, m != s.chosenModel { s.setModel(m) }
            if let e = b["effort"] as? String, !e.isEmpty, e != s.chosenEffort { s.setEffort(e) }
            if let p = b["perm"] as? String, !p.isEmpty, p != s.chosenPermissionMode { s.setPermissionMode(p) }
            s.send(try message(b, chat: r.id), via: "telegram")
            return ["id": r.id]
        case "answer":
            return ["ok": try answer(try str("ask"), try str("decision"), b)]
        case "stop":
            try live(try str("chat")).interrupt()
            return ["ok": true]
        case "option":
            let s = try live(try str("chat")), v = try str("value")
            switch try str("key") {
            case "model": s.setModel(v)
            case "effort": s.setEffort(v)
            case "perm": s.setPermissionMode(v)
            default: throw Failure(message: "Unknown option")
            }
            return ["ok": true]
        case "removews":
            let id = try str("ws")
            guard Store.shared.board(id) != nil else { throw Failure(message: "That workspace is gone") }
            guard Store.shared.boards.count > 1 else { throw Failure(message: "Pitwall needs one workspace; this is the last") }
            if let hub = Windows.shared.hub { hub.removeBoard(id) } else { CanvasController.stopEverything(in: id); Store.shared.removeBoard(id) }
            return ["ok": true]
        case "delete":
            let id = try str("chat")
            guard let c = Store.shared.findChat(id) else { throw Failure(message: "That chat is gone") }
            AppModel.deleteChat(id, boardID: c.board.id)
            return ["ok": true]
        case "archive":
            // Working chats only with stop: true (the phone asked first).
            let id = try str("chat")
            guard let c = Store.shared.findChat(id) else { throw Failure(message: "That chat is gone") }
            if c.chat.isArchived { return ["ok": true] }
            guard AppModel.archiveChat(id, boardID: c.board.id, stop: b["stop"] as? Bool == true) else {
                throw Failure(message: "It's still working; archiving stops it")
            }
            return ["ok": true]
        case "unarchive":
            let id = try str("chat")
            guard let c = Store.shared.findChat(id) else { throw Failure(message: "That chat is gone") }
            AppModel.unarchiveChat(id, boardID: c.board.id)
            return ["ok": true]
        case "keep":
            // "Not finished": stop suggesting it.
            let id = try str("chat")
            guard let c = Store.shared.findChat(id) else { throw Failure(message: "That chat is gone") }
            AppModel.keepChat(id, boardID: c.board.id)
            return ["ok": true]
        case "archivefinished":
            let ws = try str("ws")
            guard Store.shared.board(ws) != nil else { throw Failure(message: "That workspace is gone") }
            return ["archived": AppModel.archiveSuggested(boardID: ws)]
        case "favorite":
            let id = try str("chat")
            guard let c = Store.shared.findChat(id) else { throw Failure(message: "That chat is gone") }
            Store.shared.update(c.board.id) { bd in
                guard let i = bd.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
                bd.harness!.sessions[i].favorite = bd.harness!.sessions[i].favorite == true ? nil : true
            }
            return ["ok": true]
        case "mode":
            let ws = try str("ws")
            guard let m = WorkspaceMode(rawValue: try str("mode")) else { throw Failure(message: "Unknown mode") }
            Store.shared.update(ws) { $0.mode = m }
            return ["ok": true]
        default:
            throw Failure(message: "Unknown action")
        }
    }

    /// The text plus the uploaded files, as the Mac's composer writes it ("Attached:" list).
    /// Files uploaded before the chat existed move into its folder.
    private static func message(_ b: [String: Any], chat: String) throws -> String {
        let text = ((b["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var files: [URL] = []
        for p in (b["files"] as? [String]) ?? [] {
            guard var u = Attachments.isOurs(p) else { throw Failure(message: "A file is missing; attach it again") }
            if u.deletingLastPathComponent().lastPathComponent == "phone" {
                let dest = Attachments.folder(chat: chat).appendingPathComponent(u.lastPathComponent)
                if (try? FileManager.default.moveItem(at: u, to: dest)) != nil { u = dest }
            }
            files.append(u)
        }
        guard !text.isEmpty || !files.isEmpty else { throw Failure(message: "Missing text") }
        return Attachments.compose(text, files)
    }

    /// Answers like the Telegram buttons do, and leaves the same note in the chat.
    private static func answer(_ key: String, _ decision: String, _ b: [String: Any]) throws -> Bool {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        if key.hasPrefix("w:") {
            let id = String(key.dropFirst(2))
            guard let p = ApprovalCenter.shared.pending.first(where: { $0.id == id }) else { throw Failure(message: "Already answered") }
            let d: ApprovalCenter.Decision = decision == "always" ? .allowAlways : decision == "allow" ? .allow : .deny
            ApprovalCenter.shared.decide(id, d)
            Timelines.shared.add(p.tileID, .message, (d == .deny ? "Denied" : d == .allowAlways ? "Always allowed" : "Allowed") + " from Telegram")
            return true
        }
        let parts = key.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == "c" else { throw Failure(message: "Bad request") }
        let sid = parts[1], req = parts[2]
        guard let c = Store.shared.findChat(sid), let s = HarnessSessions.shared.session(sid, boardID: c.board.id),
              let q = s.openAsks.first(where: { $0.requestID == req }) else { throw Failure(message: "Already answered") }
        let outcome: String
        if let qs = q.questions {
            // answers: { questionID: [labels] }
            guard let given = b["answers"] as? [String: Any] else { throw Failure(message: "Missing answers") }
            var answers: [String: [String]] = [:]
            for qq in qs {
                if let v = given[qq.id] as? [String] { answers[qq.id] = v } else if let v = given[qq.id] as? String { answers[qq.id] = [v] }
            }
            guard !answers.isEmpty else { throw Failure(message: "Missing answers") }
            s.answerQuestions(req, answers)
            outcome = "Answered"
        } else {
            let a: PermissionAsk.Answer = decision == "always" && q.canAlways ? .allowAlways : decision == "allow" || decision == "always" ? .allow : .deny
            s.answer(req, a)
            outcome = a == .allowAlways ? "Always allowed" : a == .allow ? "Allowed" : "Denied"
        }
        s.append(ChatItem(id: "away-\(req)", kind: .divider("\(outcome) from Telegram at \(time)")))
        return true
    }
}
