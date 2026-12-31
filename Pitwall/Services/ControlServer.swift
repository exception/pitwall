import SwiftUI
import AppKit
import QuartzCore

/// Listens on the app socket for `pitwall` CLI, hook and MCP requests.
final class ControlServer {
    /// Where requests act when they don't name a board: the frontmost window.
    var controller: CanvasController? { Windows.shared.active?.controller }
    private var source: DispatchSourceRead?
    private var fd: Int32 = -1
    private var socketInode: ino_t = 0

    /// True if a live Pitwall answers on the app socket.
    static func anotherInstanceIsRunning() -> Bool {
        let path = PitwallPaths.appSocket.path
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let res = try? UnixSocket.roundTrip(path, ControlRequest(cmd: "app.ping", tileID: nil, boardID: nil, args: nil),
                                            as: ControlResponse.self, timeout: 1.5)
        return res?.ok == true
    }

    private var watchdog: Timer?
    private static var awake: NSObjectProtocol?
    private static var awakeUntil = Date.distantPast

    /// Keeps timers precise for a while even when Pitwall isn't frontmost
    /// (App Nap otherwise coalesces them, making scripted typing and camera
    /// moves stutter in recordings).
    static func stayResponsive(for seconds: TimeInterval) {
        awakeUntil = max(awakeUntil, Date().addingTimeInterval(seconds))
        if awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Scripted UI")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.1) {
            guard Date() >= awakeUntil, let a = awake else { return }
            ProcessInfo.processInfo.endActivity(a)
            awake = nil
        }
    }

    func start() {
        listen()
        // If the socket file disappears or goes dead (e.g. removed by another
        // process), take it back so hooks keep reaching this app.
        watchdog = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self else { return }
            var st = stat()
            let path = PitwallPaths.appSocket.path
            let ours = stat(path, &st) == 0 && st.st_ino == self.socketInode
            if ours { return }
            DispatchQueue.global().async {
                if Self.anotherInstanceIsRunning() { return }
                DispatchQueue.main.async { NSLog("pitwall: control socket lost; re-listening"); self.relisten() }
            }
        }
    }

    private func relisten() {
        source?.cancel()
        source = nil
        if fd >= 0 { close(fd); fd = -1 }
        listen()
    }

    private func listen() {
        PitwallPaths.ensure()
        do { fd = try UnixSocket.listen(PitwallPaths.appSocket.path) } catch {
            NSLog("pitwall: control socket failed: \(error)")
            return
        }
        var st = stat()
        if stat(PitwallPaths.appSocket.path, &st) == 0 { socketInode = st.st_ino }
        let fd = self.fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        src.setEventHandler { [weak self] in
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { self?.serve(c) }
        }
        src.resume()
        source = src
    }

    func stop() {
        watchdog?.invalidate()
        source?.cancel()
        if fd >= 0 { close(fd) }
        // Only remove the socket if it's still ours (a newer instance may
        // already have replaced it).
        var st = stat()
        if stat(PitwallPaths.appSocket.path, &st) == 0, st.st_ino == socketInode {
            unlink(PitwallPaths.appSocket.path)
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        guard let (line, _) = UnixSocket.readLine(c),
              let req = try? Wire.decoder.decode(ControlRequest.self, from: line) else { return }
        var res = ControlResponse(ok: false, error: "app not ready")
        if req.cmd == "app.ping" {
            res = ok(.string(String(getpid())))
        } else if req.cmd == "agent.permission" {
            res = handlePermission(req)
        } else if req.cmd == "search" {
            var tiles: [(Board, Tile)] = []
            DispatchQueue.main.sync { tiles = Store.shared.boards.flatMap { b in b.tiles.filter(\.isTerminalBacked).map { (b, $0) } } }
            let hits = CanvasController.searchTerminals(req.args?["query"] ?? "", tiles: tiles, limit: Int(req.args?["limit"] ?? "") ?? 50)
            res = ok(.array(hits.map { h in .object(["board": .string(h.boardName), "tile_id": .string(h.tileID), "tile": .string(h.tileName),
                                                     "line": .string(String(h.line + 1)), "text": .string(h.text)]) }))
        } else {
            DispatchQueue.main.sync { res = self.handle(req) }
        }
        UnixSocket.writeAll(c, Wire.line(res))
    }

    /// A Claude Code permission request: register it on the main thread, then
    /// wait here (off-main) until the user decides in Pitwall.
    private func handlePermission(_ req: ControlRequest) -> ControlResponse {
        guard let raw = req.tileID else { return ok() }
        let args = req.args ?? [:]
        var pending: ApprovalCenter.Pending?
        var tile = raw
        DispatchQueue.main.sync {
            guard let c0 = self.controller, let id = c0.resolveHookTile(raw, args: args), c0.store.findTile(id) != nil,
                  let ctl = Windows.shared.controller(forTile: id) else { return }
            tile = id
            pending = ApprovalCenter.shared.register(tileID: tile, args: args)
            ctl.permissionRequested(tile, pending!)
        }
        guard let p = pending else { return ok() }
        let decision = ApprovalCenter.shared.wait(p.id, timeout: 580)
        DispatchQueue.main.async { Windows.shared.controller(forTile: tile)?.permissionResolved(tile, p, decision) }
        guard let d = decision else { return ok() } // fall through to Claude's own prompt
        return ok(.object(["hookOutput": .string(ApprovalCenter.hookOutput(d, suggestions: p.suggestions))]))
    }

    private func ok(_ r: JSONValue? = nil) -> ControlResponse { ControlResponse(ok: true, error: nil, result: r) }
    private func fail(_ e: String) -> ControlResponse { ControlResponse(ok: false, error: e, result: nil) }

    private func describe(_ t: Tile) -> JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(t.id), "kind": .string(t.kind.rawValue), "name": .string(t.displayName),
            "state": .string(t.state.rawValue),
        ]
        if let v = t.cwd { o["cwd"] = .string(v) }
        if let v = t.branch { o["branch"] = .string(v) }
        if let v = t.statusMessage { o["message"] = .string(v) }
        if let v = t.target { o["target"] = .string(v) }
        if let v = t.task { o["task"] = .string(String(v.prefix(300))) }
        if let v = t.watchCommand { o["command"] = .string(v) }
        if let v = t.prRef { o["pr"] = .string(v) }
        if t.keepAlive == true { o["server"] = .bool(true) }
        if let v = t.background, !v.isEmpty { o["background"] = .string(v.joined(separator: ",")) }
        if let f = t.frameGroupID { o["frame_id"] = .string(f) }
        o["frame"] = .string([t.frame.minX, t.frame.minY, t.frame.width, t.frame.height].map { String(Int($0)) }.joined(separator: ","))
        return .object(o)
    }

    private func handle(_ req: ControlRequest) -> ControlResponse {
        guard let active = controller else { return fail("app not ready") }
        let args = req.args ?? [:]
        let from = args["from"]
        // Act in the window showing the tile (or the caller's board) when
        // there is one: only it has that tile's terminal on screen.
        let ctl: CanvasController = {
            let st = Store.shared
            if let t = req.tileID, let c = Windows.shared.showing(st.findTile(t)?.board.id)?.controller { return c }
            if let f = from, let c = Windows.shared.showing(st.findTile(f)?.board.id ?? st.findChat(f)?.board.id)?.controller { return c }
            return active
        }()
        let store = ctl.store
        // Place new tiles next to the tile that asked, on its board.
        func near(_ id: String?) -> CGPoint? {
            guard let id, let (b, t) = store.findTile(id) else { return nil }
            return CanvasController.freeSpot(in: b, size: CanvasController.defaultSize(.terminal), near: CGPoint(x: t.frame.maxX + 44, y: t.frame.minY))
        }
        /// The asking tile's (or harness chat's) board (nil for the plain CLI: the current board).
        func callerBoard(_ id: String?) -> String? { id.flatMap { store.findTile($0)?.board.id ?? store.findChat($0)?.board.id } }
        /// A harness chat asking through its Pitwall MCP server.
        let chat = from.flatMap { store.findChat($0) }
        /// Tiles a chat makes report back to it.
        func adopt(_ id: String?) {
            guard let chat, let id, !id.isEmpty else { return }
            store.updateTile(id) { $0.delegatedBy = chat.chat.id }
            ctl.model?.objectWillChange.send()
        }
        /// Agents never move the user's view: their tiles land on their own
        /// board, without flying the camera or taking focus.
        func onCallerBoard<T>(_ body: () -> T) -> T { ctl.creating(on: callerBoard(from), quiet: from != nil, body) }
        /// The board a request acts on: the caller's, else the current one.
        var actBoard: Board { callerBoard(from).flatMap { store.board($0) } ?? ctl.board }
        func isAgentCaller(_ id: String?) -> Bool {
            guard let id, let t = store.findTile(id)?.tile else { return false }
            return Portals.isAgent(t, hooked: ctl.hookedTiles)
        }

        // A remote agent (through /mcp): only what its level allows, checked here too.
        let remote = args["remote"].flatMap { RemoteMCP.shared.client($0) }
        if args["remote"] != nil {
            guard let remote else { return fail("That remote agent was removed in Pitwall.") }
            let see: Set<String> = ["tile.list", "board.list", "tile.read", "search"]
            let talk = see.union(["link.send", "link.inbox"])
            let full = talk.union(["agent.new", "tile.new", "tile.watch", "tile.close"])
            let allowed = remote.level == .full ? full : remote.level == .talk ? talk : see
            guard allowed.contains(req.cmd) else { return fail("\(remote.name) isn't allowed to do that. The user can change it in Pitwall → Settings → Macs.") }
        }

        switch req.cmd {
        case "tile.list":
            let b: Board
            if let q = args["board"], !q.isEmpty {
                switch Portals.board(q, in: store.boards) {
                case .success(let x): b = x
                case .failure(let e): return fail(e.message)
                }
            } else {
                b = req.boardID.flatMap { store.board($0) } ?? ctl.board
            }
            return ok(.array(b.tiles.map(describe)))

        case "board.list":
            let mine = callerBoard(from)
            return ok(.array(store.boards.map { b in
                var o: [String: JSONValue] = [
                    "id": .string(b.id), "name": .string(b.name),
                    "current": .bool(b.id == ctl.board.id), "yours": .bool(b.id == mine),
                    "agents": .number(Double(b.tiles.filter { Portals.isAgent($0, hooked: ctl.hookedTiles) }.count)),
                    "portals": .number(Double(store.portals.filter { $0.a.boardID == b.id || $0.b.boardID == b.id }.count)),
                ]
                if let r = b.root { o["root"] = .string(r) }
                let shower = Windows.shared.showing(b.id)?.controller
                let v = shower?.canvas.viewport ?? b.viewport
                o["viewport"] = .string("\(Int(v.origin.x)),\(Int(v.origin.y)),\(String(format: "%.3f", v.zoom))")
                if let f = shower?.focusedTileID { o["focused"] = .string(f) }
                return .object(o)
            }))

        case "tile.new":
            let cmd = args["command"]
            var at = near(from)
            if let fid = args["frame"] {
                let b = actBoard
                if b.id == ctl.board.id && from == nil { ctl.pendingPlacement = (nil, fid, Date().addingTimeInterval(5)); at = nil }
                else if b.frames.contains(where: { $0.id == fid }) { at = ctl.creating(on: b.id, quiet: true) { ctl.spot(in: fid, size: CanvasController.defaultSize(.terminal)) } }
            }
            let id = onCallerBoard { ctl.newTerminal(cwd: args["cwd"], command: cmd, at: at, name: args["title"]) }
            if let from { ctl.addLink(from: from, to: id, kind: .spawned) }
            adopt(id)
            return ok(.string(id))

        case "agent.new":
            var args = args
            var agent = AgentKind(rawValue: args["agent"] ?? "claude") ?? .claude
            // "Astra", as the user mentioned it: the name says which provider and model.
            if agent != .shell, let name = args["model"], let m = ModelMention.resolve(name) {
                agent = m.engine == .claude ? .claude : .codex
                args["model"] = m.model
            }
            if from?.hasPrefix("h-") == true, chat == nil { return fail("The calling chat no longer exists.") }
            if let n = Int(args["count"] ?? ""), n > 1 {
                let ids = onCallerBoard { ctl.fanOut(task: args["task"] ?? "", repo: args["cwd"], agent: agent, count: min(n, 5)) }
                guard !ids.isEmpty else { return fail("Could not create isolated worktrees.") }
                return ok(.string(ids.joined(separator: ",")))
            }
            if let remote {
                // Started by a remote agent: on the board it names, in that board's folder.
                guard !(args["task"] ?? "").isEmpty else { return fail("task required") }
                var b = ctl.board
                if let q = args["board"], !q.isEmpty {
                    switch Portals.board(q, in: store.boards) {
                    case .success(let x): b = x
                    case .failure(let e): return fail(e.message)
                    }
                }
                let cwd = args["cwd"].flatMap { $0.isEmpty ? nil : $0 } ?? b.root ?? NSHomeDirectory()
                let prompt = (args["task"] ?? "") + "\n\n(Started through Pitwall by the remote agent \"\(remote.name)\". To report back or ask it something, use the pitwall send_message tool with tile_id \(remote.id).)"
                let id = ctl.creating(on: b.id, quiet: true) {
                    ctl.newAgent(task: args["task"] ?? "", repo: cwd, worktree: args["worktree"] == "1",
                                 agent: agent, at: nil, parent: nil, prompt: agent == .shell ? nil : prompt,
                                 model: args["model"], effort: args["effort"])
                }
                guard let id else { return fail("Could not create an isolated worktree.") }
                RemoteMCP.shared.noteTalked(client: remote.id, tile: id)
                return ok(.string(id))
            }
            if let chat {
                guard let task = args["task"], !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fail("task required") }
                let cwd = args["cwd"].flatMap { $0.isEmpty ? nil : $0 } ?? chat.chat.cwd ?? chat.board.root ?? NSHomeDirectory()
                // Follow the caller, even if the user has switched tabs or modes
                // since sending the request. A shell command still needs a terminal.
                if let engine = EngineKind(rawValue: agent.rawValue) {
                    var worktree: (path: String, branch: String)?
                    if args["worktree"] == "1", Git.toplevel(cwd) != nil {
                        guard let wt = ctl.makeWorktree(task: task, in: cwd, options: chat.board.options) else { return fail("Could not create an isolated worktree.") }
                        worktree = wt
                    }
                    var childID: String?
                    store.update(chat.board.id) {
                        childID = $0.harness?.delegate(from: chat.chat.id, engine: engine, task: task,
                                                       cwd: worktree?.path ?? cwd, branch: worktree?.branch,
                                                       model: args["model"], effort: args["effort"])
                    }
                    guard let id = childID, let child = HarnessSessions.shared.session(id, boardID: chat.board.id) else {
                        return fail("Could not start the child chat.")
                    }
                    if let error = child.lastError { return fail(error) }
                    WorkflowInsights.shared.record(.agents)
                    if worktree != nil { WorkflowInsights.shared.record(.worktrees) }
                    child.recordChatStart()
                    child.send(task)
                    return ok(.string(id))
                }
                let id = onCallerBoard {
                    ctl.newAgent(task: task, repo: cwd, worktree: args["worktree"] == "1", agent: agent)
                }
                guard let id else { return fail("Could not create an isolated worktree.") }
                adopt(id)
                return ok(.string(id))
            }
            let id = onCallerBoard {
                ctl.newAgent(task: args["task"] ?? "", repo: args["cwd"], worktree: args["worktree"] == "1",
                             agent: agent, at: near(from), parent: from, model: args["model"], effort: args["effort"])
            }
            guard let id else { return fail("Could not create an isolated worktree.") }
            return ok(.string(id))

        case "tile.diff":
            let id: String?
            if let from { id = onCallerBoard { ctl.newDiff(for: from) } } else {
                guard let dir = args["cwd"], Git.toplevel(dir) != nil else { return fail("not a git repository") }
                id = ctl.newDiff(at: nil, repo: dir)
            }
            return ok(.string(id ?? ""))

        case "link.add", "link.remove":
            // Two harness chats of one workspace: their agents can then see and message each other.
            if let a = req.tileID, let b = args["to"], store.findChat(a) != nil || store.findChat(b) != nil {
                guard let ca = store.findChat(a), let cb = store.findChat(b) else {
                    return fail("a chat links only to another chat; wall agents it started are already connected to it")
                }
                guard ca.board.id == cb.board.id else { return fail("those chats are in different workspaces") }
                var err: String?
                store.update(ca.board.id) { bd in err = bd.harness?.setChatLink(a, b, on: req.cmd == "link.add") }
                return err.map(fail) ?? ok()
            }
            if req.cmd == "link.remove" {
                guard let a = req.tileID, let b = args["to"],
                      let l = store.findTile(a)?.board.links.first(where: { Set([$0.from, $0.to]) == Set([a, b]) }) else { return fail("no link between those tiles") }
                ctl.removeLink(l.id)
                return ok()
            }
            guard let a = req.tileID, let b = args["to"], let ta = store.findTile(a), let tb = store.findTile(b) else {
                return fail("both tiles must exist")
            }
            guard ta.board.id == tb.board.id else {
                return fail("those tiles are on different boards; connect them with a portal: pitwall portal \(tb.board.name) --to \(b) (agents: open_portal)")
            }
            ctl.addLink(from: a, to: b)
            if args["handoff"] == "1", let l = store.findTile(a)?.board.links.first(where: { $0.from == a && $0.to == b }) {
                ctl.toggleHandoff(l.id)
            }
            return ok()

        case "tile.watch":
            guard let cmd = args["command"], !cmd.isEmpty else { return fail("command required") }
            let id = onCallerBoard { ctl.newWatch(command: cmd, cwd: args["cwd"], at: near(from), from: from, autoSend: args["autosend"] == "1") }
            adopt(id)
            return ok(.string(id))

        case "tile.wait":
            let cwd = args["cwd"] ?? from.flatMap { store.findTile($0)?.tile.cwd }
            let repo = (args["pr"]?.isEmpty == false) ? cwd.flatMap(Git.githubRepo) : nil
            guard let spec = CanvasController.waitSpec(run: args["run"], pr: args["pr"], command: args["command"], repo: repo) else {
                return fail("give one of: run (a GitHub Actions run id or URL), pr (number or URL), or command")
            }
            let id = onCallerBoard {
                spec.runID.map { ctl.newRunWait(runID: $0, repo: spec.runRepo, note: args["then"], cwd: cwd, from: from) }
                    ?? ctl.newWait(spec, note: args["then"], cwd: cwd, from: from)
            }
            adopt(id)
            let wake = from == nil ? "" : " When it finishes (success or failure) Pitwall will send you the result as a new message."
            let how = spec.runID == nil ? " (`\(spec.command)`)" : " (a live Run tile)"
            return ok(.string("Waiting on \(spec.label) in tile \(id)\(how).\(wake) End your turn now instead of polling; don't run gh run watch, sleep or polling loops yourself."))

        case "watch.exit":
            guard let id = req.tileID ?? from, store.findTile(id) != nil else { return ok() }
            ctl.watchExited(id, code: Int(args["code"] ?? "") ?? 1)
            return ok()

        case "rc.start":
            return ok(.string(onCallerBoard { ctl.startRemoteControl(cwd: args["cwd"], worktree: args["worktree"] == "1", at: near(from)) }))

        case "tile.server":
            guard let cmd = args["command"], !cmd.isEmpty else { return fail("command required") }
            return ok(.string(onCallerBoard { ctl.newServer(command: cmd, cwd: args["cwd"], at: near(from), from: from) }))

        case "view":
            Self.stayResponsive(for: (Double(args["duration"] ?? "") ?? 0.32) + 2)
            guard let x = Double(args["x"] ?? ""), let y = Double(args["y"] ?? ""), let z = Double(args["zoom"] ?? "") else { return fail("view <x> <y> <zoom>") }
            ctl.canvas.animate(to: Viewport(origin: CGPoint(x: x, y: y), zoom: CGFloat(z)), duration: Double(args["duration"] ?? "") ?? 0.32)
            return ok()

        case "ui":
            // Drives the interface the way a person would (demos, video, tests).
            guard let model = ctl.model else { return fail("no window") }
            let text = args["text"] ?? ""
            Self.stayResponsive(for: Double(text.count) * 0.045 + 3)
            func type(_ set: @escaping (String) -> Void, then: (() -> Void)? = nil) {
                // One steady timer with no tolerance. (Scheduling every key up
                // front with asyncAfter drifts: GCD's leeway grows with the delay.)
                let chars = Array(text)
                var i = 0
                let timer = Timer(timeInterval: 0.045, repeats: true) { t in
                    i += 1
                    set(String(chars[0..<min(i, chars.count)]))
                    if i >= chars.count {
                        t.invalidate()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { then?() }
                    }
                }
                timer.tolerance = 0
                set("")
                if chars.isEmpty { then?(); return }
                RunLoop.main.add(timer, forMode: .common)
            }
            switch args["action"] ?? "" {
            case "dispatch":
                model.focusDispatch()
                type({ model.dispatchText = $0 }, then: { model.dispatch() })
            case "type":   // dispatch-bar typing without submitting (perf checks)
                model.focusDispatch()
                type({ model.dispatchText = $0 })
            case "search":
                model.searchOpen = true
                model.search.query = ""
                type({ model.search.query = $0 })
            case "inbox": model.inboxOpen = true
            case "approve":
                guard let p = ApprovalCenter.shared.pending.first else { return fail("nothing to approve") }
                ApprovalCenter.shared.decide(p.id, .allow)
            case "close":
                model.inboxOpen = false
                model.searchOpen = false
                model.pickerPoint = nil
            case "inspect":
                guard ProcessInfo.processInfo.environment["PITWALL_HOME"]?.isEmpty == false else { return fail("isolated instances only") }
                if text == "close" { model.inspection = nil }
                else { model.inspect(text.isEmpty ? model.harness.selectedSessionID ?? "" : text) }
            case "settings":
                guard ProcessInfo.processInfo.environment["PITWALL_HOME"]?.isEmpty == false else { return fail("isolated instances only") }
                if text == "close" { model.panel = nil }
                else if text == "workspace-agents" || text == "workspace-git" {
                    model.showSettings(.workspace, tab: text == "workspace-agents" ? 1 : 2)
                }
                else if let tab = InsightsPanel.Tab(rawValue: text.capitalized) {
                    model.insightsTab = tab
                    model.showInsights()
                }
                else if let section = SettingsView.Section(rawValue: text) { model.showSettings(section) }
                else { return fail("unknown settings section") }
            case "appearance": Prefs.shared.appearance = text
            case "devmode": Prefs.shared.devMode = text != "off"
            case "fullscreen": ctl.toggleFullScreen(text.isEmpty ? nil : text)
            case "mode":
                model.setMode(text == "code" ? .code : .harness)
            case "chat":
                // Tests: new harness chat (or the open one with "--same") and a message.
                var msg = text
                if msg.hasPrefix("--steer ") {
                    // ⌘⏎ in the open chat: steer (Codex) or interrupt and send (Claude).
                    guard let s = model.selectedSession else { return fail("no harness session") }
                    s.interruptAndSend(String(msg.dropFirst(8)))
                    return ok(.string(s.id))
                }
                if msg.hasPrefix("--open ") {
                    // "--open <session id> [text]": select that chat, then send.
                    let parts = msg.dropFirst(7).split(separator: " ", maxSplits: 1).map(String.init)
                    guard let id = parts.first, model.harness.session(id) != nil else { return fail("no such chat") }
                    model.selectSession(id)
                    msg = parts.count > 1 ? parts[1] : ""
                } else if msg.hasPrefix("--same ") {
                    msg.removeFirst(7)
                } else if msg.hasPrefix("--agent ") {
                    // "--agent codex|claude": that engine's first agent, made if needed.
                    let parts = msg.dropFirst(8).split(separator: " ", maxSplits: 1).map(String.init)
                    guard let e = EngineKind(rawValue: parts.first ?? "") else { return fail("--agent claude|codex") }
                    model.ensureHarness()
                    let id = model.harness.agents.first { $0.engine == e }?.id ?? model.addAgent(engine: e)
                    model.newChat(agentID: id)
                    msg = parts.count > 1 ? parts[1] : ""
                } else { model.newChat() }
                guard let s = model.selectedSession else { return fail("no harness session") }
                if msg.hasPrefix("--model ") {
                    let parts = msg.dropFirst(8).split(separator: " ", maxSplits: 1).map(String.init)
                    if let m = parts.first { s.setModel(m) }
                    msg = parts.count > 1 ? parts[1] : ""
                }
                if !msg.isEmpty { s.send(msg) }
                return ok(.string(s.id))
            case "perm":
                // Tests: the open chat's permission mode, as its picker sets it.
                guard let s = model.selectedSession else { return fail("no harness session") }
                if !text.isEmpty { s.setPermissionMode(text) }
                return ok(.string(s.chosenPermissionMode ?? ""))
            case "subagent":
                // Tests: "open" the open chat's latest subagent or background command,
                // "attach <file>" to its box, "say <text>" to it, "stop" it, or "close" its pane.
                guard let s = model.selectedSession,
                      let id = s.items.last(where: { i in s.subagent(i.id).map { !$0.sub.shell || $0.sub.background } ?? false })?.id
                else { return fail("no subagent") }
                if text.hasPrefix("attach ") {
                    guard let f = Attachments.importFile(URL(fileURLWithPath: String(text.dropFirst(7))), chat: s.id) else { return fail("no such file") }
                    model.toolDraft(SubagentRef(chat: s.id, id: id)).files.append(f)
                } else if text.hasPrefix("say ") { s.messageSubagent(id, String(text.dropFirst(4))) }
                else if text == "stop" { s.stopSubagent(id) }
                else if text == "close" { model.closeSide() }
                else { model.showSubagent(id, in: s.id) }
                return ok(.string(id))
            case "pane":
                // Tests: the split. "open <chat>", "close", "full", "split", "other" (F6), "esc",
                // "draft <text>" types into the box with the cursor; always prints the layout.
                let p = text.split(separator: " ", maxSplits: 1).map(String.init)
                switch p.first ?? "" {
                case "open": model.revealChat(p.count > 1 ? p[1] : "")
                case "close": model.closeSide()
                case "full": model.setSideFull(true)
                case "split": model.setSideFull(false)
                case "other": _ = model.focusOtherPane()
                case "esc": _ = model.escapeSide()
                case "key":
                    // The real path: the window's shortcuts, then the menus, then the box with the cursor.
                    let keys: [String: (String, UInt16, NSEvent.ModifierFlags)] = [
                        "f6": ("\u{F709}", 97, .function), "shift-f6": ("\u{F709}", 97, [.function, .shift]), "esc": ("\u{1B}", 53, []),
                        "enter": ("\r", 36, []), "allow": ("\r", 36, [.command, .shift]), "stop": (".", 47, .command)]
                    guard p.count > 1, let k = keys[p[1]], let w = ctl.canvas.window,
                          let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: k.2, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: w.windowNumber, context: nil, characters: k.0, charactersIgnoringModifiers: k.0,
                                                   isARepeat: false, keyCode: k.1) else { return fail("ui pane key f6|shift-f6|esc|allow|stop") }
                    if !w.performKeyEquivalent(with: e), NSApp.mainMenu?.performKeyEquivalent(with: e) != true { w.sendEvent(e) }
                case "key?": return ok(.string(ctl.canvas.window?.isKeyWindow == true ? "yes" : "no"))
                case "where":
                    // How far a row of the chat is from the top, or "gone".
                    return ok(.string(model.readers[.main]?.rows[p.count > 1 ? p[1] : ""].map { "\(Int($0.minY.rounded()))" } ?? "gone"))
                case "draft":
                    guard let tv = ctl.canvas.window?.firstResponder as? NSTextView, tv.isEditable else { return fail("no box has the cursor") }
                    tv.insertText(p.count > 1 ? p[1] : "", replacementRange: tv.selectedRange())
                default: break
                }
                let root = ctl.canvas.window?.contentView
                func sensors(_ v: NSView) -> [PaneSensor.Sensor] { (v as? PaneSensor.Sensor).map { [$0] } ?? v.subviews.flatMap(sensors) }
                let shown = root.map(sensors)?.filter { $0.visibleRect.width > 1 }.map { $0.convert($0.visibleRect, to: nil) }
                    .sorted { $0.minX < $1.minX } ?? []
                let cursor = (ctl.canvas.window?.firstResponder as? NSTextView).flatMap { tv -> Int? in
                    guard tv.isEditable else { return nil }
                    let at = tv.convert(tv.bounds, to: nil)
                    return shown.firstIndex { $0.contains(CGPoint(x: at.midX, y: at.midY)) }
                }
                let target = switch model.sidePane?.target {
                case .chat(let id)?: id
                case .tool(let ref)?: ref.chat + "/" + ref.id
                case nil: "none"
                }
                return ok(.string("main=\(model.harness.selectedSessionID ?? "none") side=\(target) active=\(model.activeSide) "
                    + "covered=\(model.coveredSide.map { "\($0)" } ?? "none") widths=\(shown.map { "\(Int($0.width.rounded()))" }.joined(separator: ",")) "
                    + "cursor=\(cursor.map(String.init) ?? "none") keys=\(model.takesAnswerKeys(ChatPlace(side: .main, paired: model.sidePane != nil)) ? "main" : "")"
                    + "\(model.sidePane != nil && model.takesAnswerKeys(ChatPlace(side: .side, paired: true)) ? "side" : "") "
                    + "at=\(model.readers[.main].flatMap { ReadingPlace.anchor($0.current, height: $0.height).map { "\($0.id)" } } ?? "none") "
                    + "draft=\((ctl.canvas.window?.firstResponder as? NSTextView)?.string ?? "")"))
            case "answer":
                // Tests: answer the open chat's first pending approval: allow|always|deny.
                guard let s = model.selectedSession,
                      let ask = s.items.lazy.compactMap({ i -> PermissionAsk? in if case .ask(let a) = i.kind, a.answer == nil { return a }; return nil }).first
                else { return fail("nothing to answer") }
                s.answer(ask.requestID, text == "deny" ? .deny : text == "always" ? .allowAlways : .allow)
            case "pick":
                // Tests: answer the open chat's question: "label|label" per question, ";" between questions.
                guard let s = model.selectedSession, let ask = s.openAsks.first(where: \.isQuestion), let qs = ask.questions
                else { return fail("no open question") }
                let parts = text.components(separatedBy: ";")
                var out: [String: [String]] = [:]
                for (i, q) in qs.enumerated() where i < parts.count { out[q.id] = parts[i].components(separatedBy: "|") }
                s.answerQuestions(ask.requestID, out)
            case "keys":
                // Tests: key events into whatever has focus in this window (the composer, say).
                guard let w = ctl.canvas.window else { return fail("no window") }
                for ch in text {
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: w.windowNumber, context: nil, characters: String(ch),
                                                    charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0) { w.sendEvent(e) }
                    }
                }
            case "drag":
                // Tests: a mouse drag in the window, points from its top-left: x1 y1 x2 y2.
                let p = text.split(separator: " ").compactMap { Double($0) }
                guard p.count == 4, let w = ctl.canvas.window, let h = w.contentView?.bounds.height else { return fail("ui drag x1 y1 x2 y2") }
                func send(_ type: NSEvent.EventType, _ x: Double, _ y: Double) {
                    guard let e = NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: h - y), modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
                    w.sendEvent(e)
                }
                send(.leftMouseDown, p[0], p[1])
                let steps = 24
                var i = 1
                let timer = Timer(timeInterval: 0.016, repeats: true) { t in
                    let f = Double(i) / Double(steps)
                    if i <= steps { send(.leftMouseDragged, p[0] + (p[2] - p[0]) * f, p[1] + (p[3] - p[1]) * f) }
                    else { send(.leftMouseUp, p[2], p[3]); t.invalidate() }
                    i += 1
                }
                RunLoop.main.add(timer, forMode: .common)
                return ok()
            case "windows":
                // Tests: every window/tab, its workspace and mode.
                let ws = Windows.shared
                return ok(.array(ws.all.map { w in
                    let win = w.window
                    return .object([
                        "board": .string(w.controller.board.name), "board_id": .string(w.controller.board.id),
                        "mode": .string(w.controller.board.currentMode == .harness ? "harness" : "code"),
                        "key": .bool(win?.isKeyWindow == true), "visible": .bool(win?.isVisible == true),
                        "active": .bool(ws.active === w), "hub": .bool(ws.hub === w.controller),
                        "tabs": .number(Double(win?.tabbedWindows?.count ?? 1)),
                        "tab_bar": .bool(win?.tabGroup?.isTabBarVisible == true),
                        "tab_inset": .number(Double(w.model.tabInset)),
                        "tiles_on_screen": .number(Double(w.controller.tileViews.count)),
                        "toasts": .array(w.model.toasts.map { .string($0.title) }),
                        "tab_dot": .bool(win?.tab.accessoryView != nil), "on_screen": .bool(w.isOnScreen),
                    ])
                }))
            case "opentab":
                // Tests: "Open in New Pitwall Tab" on a workspace (name or id).
                guard let b = store.boards.first(where: { $0.id == text || $0.name.caseInsensitiveCompare(text) == .orderedSame }),
                      let w = Windows.shared.openTab(b.id) else { return fail("no such board") }
                return ok(.string(w.controller.board.id))
            case "closetab":
                // Tests: closes the frontmost tab (the last window hides instead).
                guard let w = Windows.shared.active?.window else { return fail("no window") }
                w.performClose(nil)
                return ok(.number(Double(Windows.shared.all.count)))
            case "detachtab":
                // Tests: "Move Tab to New Window" on the frontmost tab.
                guard let w = Windows.shared.active?.window else { return fail("no window") }
                w.moveTabToNewWindow(nil)
                return ok()
            case "removeboard":
                // Tests: "Remove workspace" from the sidebar, without the prompt.
                guard let b = store.boards.first(where: { $0.id == text || $0.name.caseInsensitiveCompare(text) == .orderedSame })
                else { return fail("no such board") }
                ctl.removeBoard(b.id)
                return ok(.number(Double(Windows.shared.all.count)))
            case "selecttab":
                // Tests: brings a tab forward by its workspace.
                guard let w = store.boards.first(where: { $0.id == text || $0.name.caseInsensitiveCompare(text) == .orderedSame })
                        .flatMap({ Windows.shared.showing($0.id) }) else { return fail("not open") }
                w.bringForward()
                return ok()
            case "deletechat":
                // Tests: what "Delete Chat…" does once confirmed (the open chat, or an id).
                guard let id = text.isEmpty ? model.harness.selectedSessionID : text, model.harness.session(id) != nil
                else { return fail("no such chat") }
                model.deleteChat(id)
                return ok(.string(model.harness.selectedSessionID ?? ""))
            case "chatlink":
                // Tests: "<chat> <chat>" toggles their link, like the sidebar's Link to Chat; prints whether linked.
                let p = text.split(separator: " ").map(String.init)
                guard p.count == 2, model.harness.session(p[0]) != nil, model.harness.session(p[1]) != nil, p[0] != p[1]
                else { return fail("ui chatlink <chat> <chat> (two chats of the open workspace)") }
                model.toggleChatLink(p[0], p[1])
                return ok(.bool(model.harness.chatsLinked(p[0], p[1])))
            case "favorite":
                // Tests: star or unstar a chat (the open one, or an id), like its sidebar star.
                guard let id = text.isEmpty ? model.harness.selectedSessionID : text, model.harness.session(id) != nil
                else { return fail("no such chat") }
                model.toggleFavorite(id)
                return ok(.bool(model.harness.session(id)?.favorite == true))
            case "archive", "archivestop":
                // Tests: the sidebar's Archive (the open chat, or an id); "archivestop" is
                // Archive and Stop for a working chat. Prints the chat open afterwards, or fails if it's busy.
                guard let id = text.isEmpty ? model.harness.selectedSessionID : text, model.harness.session(id) != nil
                else { return fail("no such chat") }
                guard model.archiveChat(id, stop: args["action"] == "archivestop") else { return fail("busy") }
                return ok(.string(model.harness.selectedSessionID ?? ""))
            case "unarchive":
                guard model.harness.session(text) != nil else { return fail("no such chat") }
                model.unarchiveChat(text)
                return ok()
            case "keepchat":
                guard model.harness.session(text) != nil else { return fail("no such chat") }
                model.keepChat(text)
                return ok()
            case "chatage":
                // Tests: "<chat> <hours>" makes a chat look that long quiet.
                let p = text.split(separator: " ").map(String.init)
                guard p.count == 2, let hrs = Double(p[1]), model.harness.session(p[0]) != nil else { return fail("ui chatage <chat> <hours>") }
                model.store.update(model.boardID) { b in
                    if let i = b.harness?.sessions.firstIndex(where: { $0.id == p[0] }) {
                        b.harness!.sessions[i].lastActiveAt = Date().addingTimeInterval(-hrs * 3600)
                    }
                }
                return ok()
            case "archivehints":
                // Tests: refreshes the "looks finished" suggestions; prints "<chat> <reason>" for this workspace.
                ArchiveHints.shared.refresh()
                let h = ArchiveHints.shared.hints
                return ok(.array(model.harness.sessions.compactMap { r in h[r.id].map { .string("\(r.id) \($0.reason)") } }))
            case "archived":
                // Tests: this workspace's archived chats; "open" unfolds the sidebar's Archived section.
                if text == "open" && !(model.harness.collapsed ?? []).contains("archived.open") { model.toggleCollapsed("archived.open") }
                return ok(.array(model.harness.archivedSessions.map { .string($0.id) }))
            case "swipe":
                // Tests: "<chat> <dx>" slides a sidebar row as two fingers on the trackpad would (negative is left).
                let p = text.split(separator: " ").map(String.init)
                guard p.count == 2, let dx = Double(p[1]) else { return fail("ui swipe <chat> <dx>") }
                NotificationCenter.default.post(name: .pitwallTestSwipe, object: p[0], userInfo: ["dx": CGFloat(dx)])
                return ok()
            case "shell":
                // Tests: what "!<command>" + ⏎ in the open chat's composer does; "state"
                // lists the commands not sent yet, "send" is Send now.
                guard let s = model.selectedSession else { return fail("no harness session") }
                if text == "state" {
                    return ok(.array(s.shellRuns.map { .string("\($0.running ? "running" : "exit=\($0.exitCode ?? -1)") \($0.command) | \(ShellBlock.clean($0.stdout))") }))
                }
                if text == "send" { s.send(""); return ok() }
                s.runShell(text)
                return ok()
            case "arrow":
                // Tests: "up" / "down" pressed in the focused view (the composer), as a real key event.
                guard let w = ctl.canvas.window, text == "up" || text == "down" else { return fail("ui arrow up|down") }
                let up = text == "up"
                let ch = String(UnicodeScalar(UInt16(up ? NSUpArrowFunctionKey : NSDownArrowFunctionKey))!)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch,
                                                isARepeat: false, keyCode: up ? 126 : 125) { w.sendEvent(e) }
                }
                return ok()
            case "setdraft":
                // Tests: "<chat id> <text>" puts text in that (closed) chat's composer;
                // the view picks it up when the chat opens.
                let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
                guard let id = parts.first, model.harness.session(id) != nil else { return fail("ui setdraft <chat id> <text>") }
                model.store.update(model.boardID) { b in
                    if let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) { b.harness!.sessions[i].draft = parts.count > 1 ? parts[1] : "" }
                }
                return ok()
            case "chatdraft":
                guard let r = model.selectedSession?.record else { return fail("no harness session") }
                return ok(.string(r.draft ?? ""))
            case "chatstate":
                guard let s = model.selectedSession else { return fail("no harness session") }
                return ok(.string("\(s.state.rawValue) running=\(s.running) items=\(s.items.count) older=\(s.hasOlder) pinned=\(s.pinned)"))
            case "awscard":
                // Tests: presses the sign-in card under the open chat's last reply; prints what it offers.
                guard let s = model.selectedSession else { return fail("no harness session") }
                let offered = s.items.flatMap { AWSCard.suggested($0, in: s) }
                guard let t = offered.first else { return fail("no sign-in card") }
                if let e = AWSSignIn.shared.signInHere(t.name, chat: s.id) { return fail(e) }
                return ok(.string(offered.map(\.name).joined(separator: ",")))
            case "chatscroll":
                // Tests: scrolls the open chat to a point from its top (or "end"); prints where it is.
                func scrolls(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrolls) }
                guard let root = NSApp.windows.first(where: \.isVisible)?.contentView,
                      let sv = scrolls(root).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                      let doc = sv.documentView else { return fail("no chat to scroll") }
                let end = doc.frame.height - sv.contentView.bounds.height
                if let y = text == "end" ? end : Double(text).map({ CGFloat($0) }) {
                    sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                    sv.reflectScrolledClipView(sv.contentView)
                }
                return ok(.string("\(Int(sv.contentView.bounds.minY)) of \(Int(end))"))
            case "chatstop":
                // Tests: the composer's Stop button in the open chat.
                guard let s = model.selectedSession else { return fail("no harness session") }
                s.interrupt()
            case "sendnow":
                // Tests: a queued message's Send now (the first, or index N); prints what's still queued.
                guard let s = model.selectedSession else { return fail("no harness session") }
                if text != "list" { s.sendQueuedNow(Int(text) ?? 0) }
                return ok(.array(s.queued.map { .string($0) }))
            case "burst":
                // Tests: "<dir> <count> <ms> [x y w h]" renders frames in-process on a timer
                // (rect in window points, from the top left), for GIFs of animations.
                let parts = text.split(separator: " ").map(String.init)
                guard parts.count == 3 || parts.count == 7, let n = Int(parts[1]), let ms = Int(parts[2]),
                      let v = ctl.canvas.window?.contentView
                else { return fail("ui burst <dir> <count> <ms> [x y w h]") }
                // "present:<dir>" draws the layer tree as it is mid-animation (Core
                // Animation moves); views drawn by AppKit come out as they are.
                let probe = parts[0].hasPrefix("probe:")
                let present = probe || parts[0].hasPrefix("present:")
                let dir = probe ? String(parts[0].dropFirst(6)) : present ? String(parts[0].dropFirst(8)) : parts[0]
                var rect = v.bounds
                if parts.count == 7 {
                    let f = parts[3...].compactMap { Double($0) }
                    rect = NSRect(x: f[0], y: v.isFlipped ? f[1] : v.bounds.height - f[1] - f[3], width: f[2], height: f[3])
                }
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                var reps: [NSBitmapImageRep] = []
                var states: [String] = []
                var ticks = 0
                let timer = Timer(timeInterval: Double(ms) / 1000, repeats: true) { t in
                    ticks += 1
                    // The window's content view can change mid-burst (mode switches): use the current one.
                    if reps.count + states.count * (probe ? 1 : 0) < n, ticks < n * 4 {
                        let cv = v.window?.contentView ?? v
                        if probe {
                            // Layer state only, no drawing: cheap enough to sample every frame.
                            states.append(String(format: "t=%.3f ", CACurrentMediaTime()) + cv.subviews.map { sv -> String in
                                let p = sv.layer?.presentation()
                                return String(format: "%@ o=%.2f s=%.3f%@", (sv.className.components(separatedBy: "Pitwall").last ?? "").trimmingCharacters(in: .decimalDigits),
                                              p?.opacity ?? -1, p?.transform.m11 ?? -1, sv.isHidden ? " hidden" : "")
                            }.joined(separator: " | "))
                            return
                        }
                        if present, let layer = cv.layer, let rep = NSBitmapImageRep(
                            bitmapDataPlanes: nil, pixelsWide: Int(rect.width * 2), pixelsHigh: Int(rect.height * 2),
                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                           let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext {
                            ctx.scaleBy(x: 2, y: 2)
                            ctx.translateBy(x: -rect.minX, y: -rect.minY)
                            if cv.isFlipped == false && !layer.isGeometryFlipped {
                                // Layers draw with a bottom-left origin here; nothing to do.
                            }
                            (layer.presentation() ?? layer).render(in: ctx)
                            reps.append(rep)
                            // What each top-level view's layer is doing in this frame.
                            let line = cv.subviews.map { sv -> String in
                                let p = sv.layer?.presentation()
                                return String(format: "%@ o=%.2f s=%.3f%@", sv.className.components(separatedBy: ".").last ?? "",
                                              p?.opacity ?? -1, p?.transform.m11 ?? -1, sv.isHidden ? " hidden" : "")
                            }.joined(separator: " | ")
                            states.append(String(format: "t=%.3f ", CACurrentMediaTime()) + line)
                        } else if let rep = cv.bitmapImageRepForCachingDisplay(in: rect) {
                            cv.cacheDisplay(in: rect, to: rep)
                            reps.append(rep)
                        }
                        return
                    }
                    t.invalidate()
                    let done = reps
                    if present { try? states.joined(separator: "\n").write(toFile: dir + "/layers.txt", atomically: true, encoding: .utf8) }
                    DispatchQueue.global().async {
                        for (k, r) in done.enumerated() {
                            try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(format: "%@/%03d.png", dir, k)))
                        }
                    }
                }
                // .common: keeps firing while an animation or tracking loop runs.
                RunLoop.main.add(timer, forMode: .common)
                return ok(.string(dir))
            case "chaterror":
                // Tests: show the old-daemon error in the open chat.
                model.selectedSession?.lastError = HarnessSession.oldDaemonMessage
                return ok()
            case "newchat":
                // Tests: allocate a session immediately for fixtures that need a chat ID.
                return ok(.string(model.newChat() ?? ""))
            case "window":
                // Tests: "window 1000x600" resizes the main window; prints its size.
                guard let w = NSApp.windows.first(where: { $0.windowController is MainWindowController }) else { return fail("no window") }
                let p = text.split(separator: "x").compactMap { Double($0) }
                if p.count == 2 { w.setContentSize(NSSize(width: p[0], height: p[1])) }
                return ok(.string("\(Int(w.frame.width))x\(Int(w.frame.height))"))
            case "restartdaemon":
                // Tests: what the "Restart background service" button does.
                DispatchQueue.main.async { AppModel.restartDaemonAndRelaunch() }
                return ok(.string("restarting"))
            case "fork", "retry":
                // Tests: "fork" forks the open chat through its last turn; "retry <model>"
                // runs its last turn again with that model. Prints the new chat's id.
                guard let s = model.selectedSession, let last = s.items.last(where: {
                    if case .assistant = $0.kind { return true } else { return false } }) else { return fail("no reply to fork") }
                let nid = args["action"] == "fork" ? s.fork(at: last.id) : s.retry(at: last.id, model: text.isEmpty ? nil : text)
                guard let nid else { return fail("can't \(args["action"] ?? "") here") }
                return ok(.string(nid))
            case "schedule":
                // Tests: "<cron> | <prompt>" schedules the open chat's agent into this
                // chat and runs it now; "list" prints the schedules as JSON lines.
                if text == "list" {
                    return ok(.string(Scheduler.shared.schedules.map { s in
                        "\(s.id) \(s.cron) runs=\(s.runs.map(\.outcome.rawValue).joined(separator: ","))" }.joined(separator: "\n")))
                }
                let parts = text.components(separatedBy: " | ")
                guard parts.count == 2, Cron(parts[0]) != nil, let s = model.selectedSession, let a = s.agent else { return fail("ui schedule <cron> | <prompt>") }
                var sc = Schedule(boardID: s.boardID, agentID: a.id, prompt: parts[1], cron: parts[0])
                sc.target = .session
                sc.sessionID = s.id
                sc.lastOccurrence = Date()
                Scheduler.shared.add(sc)
                Scheduler.shared.runNow(sc.id)
                return ok(.string(sc.id))
            case "tunnelrestart":
                // Tests: what saving Settings → Macs → Address does (name, then host).
                MiniApp.shared.restartTunnel(); MiniApp.shared.restartTunnel()
                return ok()
            case "offscreen":
                // Tests: "away|schedule <path.png>" draws a view in an offscreen window,
                // so AppKit controls render for real and nothing appears on screen.
                let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return fail("ui offscreen away|macs|sidebar|schedule <path>") }
                let content: AnyView
                let size: NSSize
                switch parts[0] {
                case "macs":
                    content = AnyView(ScrollView { MacsSettings().padding(24) })
                    size = NSSize(width: 560, height: 640)
                case "sidebar":
                    content = AnyView(OtherMacsSection().frame(width: 244).padding(10))
                    size = NSSize(width: 264, height: 300)
                case "schedule":
                    guard let s = model.selectedSession else { return fail("no chat") }
                    content = AnyView(ScheduleEditor(session: s) {})
                    size = NSSize(width: 380, height: 520)
                default:
                    content = AnyView(ScrollView { AwaySettings(prefs: .shared).padding(24) })
                    size = NSSize(width: 600, height: 860)
                }
                let host = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)))
                host.frame = NSRect(origin: .zero, size: size)
                let w = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
                w.appearance = NSApp.effectiveAppearance
                w.contentView = host
                w.orderFrontRegardless()
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return fail("no bitmap") }
                host.cacheDisplay(in: host.bounds, to: rep)
                w.orderOut(nil)
                guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: URL(fileURLWithPath: parts[1]))) != nil else { return fail("couldn't write") }
                return ok(.string(parts[1]))
            case "sheet":
                // Tests: the sheet over the window. "click <x> <y>" (from its top-left),
                // "type <text>", "enter", "snapshot <path>"; prints its size, or "none".
                guard let w = ctl.canvas.window?.attachedSheet, let v = w.contentView else { return ok(.string("none")) }
                let p = text.split(separator: " ", maxSplits: 1).map(String.init), rest = p.count > 1 ? p[1] : ""
                switch p.first ?? "" {
                case "click":
                    let at = rest.split(separator: " ").compactMap { Double($0) }
                    guard at.count == 2 else { return fail("ui sheet click <x> <y>") }
                    // An app that isn't active spends a click on becoming so, and tests never
                    // take the focus: the sheet says it's key while it gets this one.
                    let real: AnyClass = object_getClass(w)!, name = "PitwallTestKey_\(NSStringFromClass(real))"
                    var keyed: AnyClass? = NSClassFromString(name)
                    if keyed == nil, let made = objc_allocateClassPair(real, name, 0) {
                        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
                        class_addMethod(made, #selector(getter: NSWindow.isKeyWindow), imp_implementationWithBlock(yes), "B@:")
                        objc_registerClassPair(made)
                        keyed = made
                    }
                    if let keyed { object_setClass(w, keyed) }
                    defer { object_setClass(w, real) }
                    // The release waits in the queue: a view that tracks the press looks for it there.
                    for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
                        guard let e = NSEvent.mouseEvent(with: type, location: CGPoint(x: at[0], y: v.bounds.height - at[1]), modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                         context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { continue }
                        if type == .leftMouseUp { NSApp.postEvent(e, atStart: false) } else { w.sendEvent(e) }
                    }
                case "type":
                    guard let tv = w.firstResponder as? NSTextView else { return fail("no box has the cursor") }
                    tv.insertText(rest, replacementRange: tv.selectedRange())
                case "enter":
                    if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                isARepeat: false, keyCode: 36), !w.performKeyEquivalent(with: e) { w.sendEvent(e) }
                case "snapshot":
                    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return fail("ui sheet snapshot <path>") }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: rest))
                default: break
                }
                return ok(.string("\(Int(v.bounds.width))x\(Int(v.bounds.height)) key=\(w.isKeyWindow) cursor=\(w.firstResponder is NSTextView)"))
            case "snapshot":
                // Renders the window in-process (no screen-recording permission
                // needed). Metal-backed terminals may come out blank.
                guard !text.isEmpty, let win = ctl.canvas.window, let v = win.contentView,
                      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return fail("ui snapshot <path.png>") }
                v.cacheDisplay(in: v.bounds, to: rep)
                // Open popovers are windows of their own: draw them on top where they sit.
                let popovers = NSApp.windows.filter { $0 !== win && $0.isVisible && $0.className.contains("Popover") }
                if !popovers.isEmpty, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    for p in popovers {
                        // The blur behind a popover caches as white; draw its SwiftUI
                        // content over a solid fill instead.
                        guard let root = p.contentView else { continue }
                        func hosting(_ v: NSView) -> NSView? {
                            if v.className.contains("HostingView") { return v }
                            for sub in v.subviews { if let h = hosting(sub) { return h } }
                            return nil
                        }
                        let pv = hosting(root) ?? root
                        guard let prep = pv.bitmapImageRepForCachingDisplay(in: pv.bounds) else { continue }
                        pv.cacheDisplay(in: pv.bounds, to: prep)
                        let screen = p.convertToScreen(pv.convert(pv.bounds, to: nil))
                        let rect = NSRect(origin: win.convertPoint(fromScreen: screen.origin), size: screen.size)
                        NSColor(white: 0.16, alpha: 1).setFill()
                        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
                        NSColor(white: 1, alpha: 0.12).setStroke()
                        NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10).stroke()
                        prep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    }
                    NSGraphicsContext.restoreGraphicsState()
                }
                guard let png = rep.representation(using: .png, properties: [:]),
                      (try? png.write(to: URL(fileURLWithPath: text))) != nil else { return fail("couldn't write \(text)") }
                return ok(.string(text))
            case "click":
                // Tests: a synthetic click at a point in a tile's content (points at
                // 100%, from its top-left; negative y is the header), delivered
                // through this window only.
                let p = text.split(separator: " ").map(String.init)
                // "window <x> <y>": points from the window's top-left (Harness mode has no tiles).
                if p.count == 3, p[0] == "window", let x = Double(p[1]), let y = Double(p[2]), let w = ctl.canvas.window {
                    let loc = CGPoint(x: x, y: (w.contentView?.bounds.height ?? 0) - y)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        guard let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                        NSApp.sendEvent(e)   // through the app, so its event monitors see it
                    }
                    return ok(.string("\(loc.x),\(loc.y)"))
                }
                let tc = Windows.shared.controller(forTile: p[0]) ?? ctl
                guard p.count == 3, let tv = tc.tileViews[p[0]], let x = Double(p[1]), let y = Double(p[2]),
                      let w = tc.canvas.window else { return fail("ui click <tile|window> <x> <y>") }
                let c = tv.content
                let zoom = c.bounds.width > 0 ? c.bounds.width / max(tv.tile.frame.width, 1) : 1
                let local = CGPoint(x: x * zoom, y: c.isFlipped ? y * zoom : c.bounds.height - y * zoom)
                let loc = c.convert(local, to: nil)
                // Header buttons (negative y): press them directly. A synthetic
                // mouse-down would sit in the button's tracking loop waiting for
                // a real mouse-up.
                if let v = w.contentView?.hitTest(loc) as? NSButton {   // hitTest takes superview (window) coordinates
                    v.performClick(nil)
                    return ok(.string("button \(v.accessibilityLabel() ?? v.toolTip ?? "")"))
                }
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                    w.sendEvent(e)
                }
                return ok(.string("\(loc.x),\(loc.y)"))
            case "render":
                // Tests: "model|perms|addagent <path.png>" draws a picker of the open chat
                // as a popover would show it (popovers are separate windows; snapshots miss them).
                let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2, let s = model.selectedSession else { return fail("ui render model|perms|addagent <path>") }
                let r = s.record, a = s.agent
                let view: AnyView
                // "model:<id>:<effort>" draws it with that pick.
                let pick = parts[0].split(separator: ":").map(String.init)
                switch pick[0] {
                case "model":
                    view = AnyView(ModelPicker(engine: s.engine, model: pick.count > 1 ? pick[1] : r?.model ?? a?.model,
                                               effort: pick.count > 2 ? pick[2] : r?.effort ?? a?.effort,
                                               resolved: s.model, busy: pick.count > 2, setModel: { _ in }, setEffort: { _ in },
                                               speed: nil, setSpeed: pick.count > 1 ? { _ in } : nil, close: {}))
                case "agent":
                    guard let aid = a?.id else { return fail("no agent") }
                    view = AnyView(AgentPanel(model: model, agentID: aid))
                case "env":
                    view = AnyView(EnvironmentCard(session: s, root: model.board.root, close: {}))
                case "perms":
                    view = AnyView(PermissionPicker(engine: s.engine, mode: r?.permissionMode ?? a?.permissionMode ?? s.engine.permissionModes[0].id,
                                                    set: { _ in }, close: {}))
                default:
                    view = AnyView(AddAgentPicker(add: { _ in }, close: {}))
                }
                let framed = view
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    .padding(16)
                    .environment(\.colorScheme, NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light)
                let wrote = MainActor.assumeIsolated { () -> Bool in
                    let renderer = ImageRenderer(content: framed)
                    renderer.scale = 2
                    guard let img = renderer.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else { return false }
                    return (try? png.write(to: URL(fileURLWithPath: parts[1]))) != nil
                }
                guard wrote else { return fail("couldn't render") }
                return ok(.string(parts[1]))
            case "loadout":
                // Tests: "<chat|agent|workspace> <skill|integration> <name> <on|off|default>" for the open chat.
                let p = text.split(separator: " ").map(String.init)
                guard p.count == 4, let s = model.selectedSession,
                      let level = ["chat": LoadoutLevel.session, "agent": .agent, "workspace": .workspace][p[0]],
                      p[1] == "skill" || p[1] == "integration" else { return fail("ui loadout <chat|agent|workspace> <skill|integration> <name> <on|off|default>") }
                let v: Bool? = p[3] == "default" ? nil : p[3] == "on"
                let field: WritableKeyPath<LoadoutFields, [String: Bool]?> = p[1] == "skill" ? \.skills : \.integrations
                s.editLoadout(level, restart: true, note: (p[1] + p[2], v.map { "\(p[2]) \($0 ? "on" : "off")" } ?? "\(p[2]) back to default")) { f in
                    var m = f[keyPath: field] ?? [:]
                    m[p[2]] = v
                    f[keyPath: field] = m.isEmpty ? nil : m
                }
            case "away":
                // Tests: "on" / "off" (Away by hand), "tick", or "status" (the phone's status text).
                if text == "status" { return ok(.string(AwayRelay.shared.statusText())) }
                if text == "errors" {
                    return ok(.string(AwayRelay.shared.allChannels.map { "\($0.id): \($0.lastError ?? "ok")" }.joined(separator: "\n")))
                }
                if text == "on" || text == "off" { Prefs.shared.awayManual = text == "on" }
                AwayRelay.shared.tick()
                return ok(.string(AwayRelay.shared.away ? "away" : "here"))
            case "addagent":
                // Tests: "claude|codex <name>" adds an agent (as Add agent does).
                let p = text.split(separator: " ", maxSplits: 1).map(String.init)
                let id = model.addAgent(engine: p.first == "codex" ? .codex : .claude)
                if p.count == 2 { model.updateAgent(id) { $0.name = p[1] } }
                return ok(.string(id))
            case "codexmodels":
                // Tests: Codex's models as the pickers see them: label, efforts, speeds.
                return ok(.array(CodexEngine().models.map { m in .string(m.label + " | " + (m.efforts ?? []).map(\.id).joined(separator: ",")
                    + " | " + (m.speeds ?? []).map(\.label).joined(separator: ",")) }))
            case "agents":
                // Tests: the harness agents, in sidebar order.
                return ok(.array(model.harness.agents.map { .string($0.name) }))
            case "removeagent":
                // Tests: what confirming "Remove <agent>…" does.
                guard let a = model.harness.agents.first(where: { $0.name == text || $0.id == text }) else { return fail("no such agent") }
                model.removeAgent(a.id)
                return ok(.number(Double(model.harness.agents.count)))
            case "editagent":
                // Tests: open the agent panel for the open chat's agent ("off" closes it).
                model.editingAgentID = text == "off" ? nil : model.selectedSession?.agent?.id
            case "agenticon":
                // Tests: "<sf symbol>" for the open chat's agent ("off" = initials).
                guard let aid = model.selectedSession?.agent?.id else { return fail("no agent") }
                model.updateAgent(aid) { $0.icon = text == "off" ? nil : text }
            case "agentlocal":
                // Tests: "<ollama model>" runs the open chat's agent locally; "off" goes back.
                guard let aid = model.selectedSession?.agent?.id else { return fail("no agent") }
                model.updateAgent(aid) { $0.local = text == "off" ? nil : LocalModel(model: text) }
            case "inboxkey":
                // Tests: a key in the open Inbox ("a", "A", "d", "down", "return").
                let codes: [String: UInt16] = ["down": 125, "up": 126, "return": 36, "a": 0, "A": 0, "d": 2]
                guard let code = codes[text], let e = NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: text == "A" ? .shift : [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: text.lowercased(), charactersIgnoringModifiers: text == "A" ? "A" : text.lowercased(),
                    isARepeat: false, keyCode: code) else { return fail("ui inboxkey a|A|d|up|down|return") }
                if !InboxView.handleKey(e, model: model) { return fail("key not used") }
            case "press":
                // Tests: press a visible button in a tile by its accessibility label.
                let p = text.split(separator: " ", maxSplits: 1).map(String.init)
                guard p.count == 2, let tv = (Windows.shared.controller(forTile: p[0]) ?? ctl).tileViews[p[0]] else { return fail("ui press <tile> <label>") }
                func find(_ v: NSView) -> NSButton? {
                    if let b = v as? NSButton, !b.isHiddenOrHasHiddenAncestor, b.accessibilityLabel() == p[1] { return b }
                    for s in v.subviews { if let b = find(s) { return b } }
                    return nil
                }
                guard let b = find(tv) else { return fail("no button \"\(p[1])\" in \(p[0])") }
                b.performClick(nil)
            default: return fail("ui dispatch|search|inbox|approve|close|sidebar|appearance|devmode|fullscreen|mode|chat|answer|chatstate|snapshot|click|press")
            }
            return ok()

        case "board.new":
            guard let name = args["name"], !name.isEmpty else { return fail("name required") }
            // An agent adding a board doesn't take the user there.
            let b = store.addBoard(name: name, root: args["root"], switchTo: false)
            if from == nil { ctl.switchBoard(b.id) } else { ctl.model?.objectWillChange.send() }
            return ok(.string(b.id))

        case "board.switch":
            guard let q = args["name"], let b = store.boards.first(where: { $0.id == q || $0.name.caseInsensitiveCompare(q) == .orderedSame }) else {
                return fail("no such board")
            }
            ctl.switchBoard(b.id)
            return ok(.string(b.id))

        case "frame.new":
            let ids = (args["tiles"] ?? "").split(separator: ",").map(String.init).filter { store.findTile($0) != nil }
            let owners = Set(ids.compactMap { store.findTile($0)?.board.id })
            guard owners.count <= 1 else { return fail("tiles are on different boards") }
            let bid = owners.first ?? callerBoard(from)
            let fid = ctl.creating(on: bid, quiet: from != nil) { ctl.newFrame(around: ids.isEmpty ? nil : ids, prompt: false) }
            let owner = store.boards.first { $0.frames.contains { $0.id == fid } }?.id
            if let t = args["title"], !t.isEmpty, let owner {
                store.update(owner) { b in if let i = b.frames.firstIndex(where: { $0.id == fid }) { b.frames[i].title = t } }
                ctl.reconcile()
            }
            return ok(.string(fid))

        case "frame.list":
            let b = actBoard
            return ok(.array(b.frames.map { f in
                .object(["id": .string(f.id), "title": .string(f.title), "collapsed": .bool(f.collapsed),
                         "frame": .string([f.frame.minX, f.frame.minY, f.frame.width, f.frame.height].map { String(Int($0)) }.joined(separator: ",")),
                         "members": .string(b.members(of: f.id).map(\.id).joined(separator: ","))])
            }))

        case "frame.collapse", "frame.expand":
            guard let id = args["id"], store.boards.contains(where: { $0.frames.contains { $0.id == id } }) else { return fail("no such frame") }
            ctl.setCollapsed(id, req.cmd == "frame.collapse")
            return ok()

        case "tile.move":
            guard let id = req.tileID, let t = store.findTile(id)?.tile, let x = Double(args["x"] ?? ""), let y = Double(args["y"] ?? "") else {
                return fail("tile.move <id> x y")
            }
            ctl.moveTile(id, to: CGRect(origin: CGPoint(x: x, y: y), size: t.frame.size), persist: true)
            return ok()

        case "layout.save":
            guard let name = args["name"], !name.isEmpty else { return fail("name required") }
            return ok(.string(onCallerBoard { ctl.saveLayout(name: name).id }))

        case "layout.restore":
            guard let name = args["name"], let l = actBoard.layouts?.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.id == name }) else {
                return fail("no layout named \(args["name"] ?? "")")
            }
            onCallerBoard { ctl.restoreLayout(l.id) }
            return ok()

        case "layout.list":
            return ok(.array((actBoard.layouts ?? []).map { .object(["id": .string($0.id), "name": .string($0.name), "tiles": .string(String($0.tiles.count))]) }))

        case "search":
            // The scan happens off-main below; this just snapshots the tiles.
            return fail("internal")

        case "tile.pr":
            let repo = args["cwd"] ?? from.flatMap { store.findTile($0)?.tile.cwd } ?? ctl.defaultCwd
            guard let id = onCallerBoard({ ctl.newPR(repo: repo, ref: args["ref"].flatMap { $0.isEmpty ? nil : $0 }, from: from) }) else { return fail("not a git repository: \(repo)") }
            if let from, store.findTile(from)?.tile.kind == .agent { ctl.addLink(from: id, to: from) }
            adopt(id)
            if args["explain"] == "1", let b = store.findTile(id)?.board, !Windows.shared.isShown(b.id) {
                return ok(.string("\(id) (on board \(b.name); it starts checking CI when that board is opened. For a background CI wait use wait_for pr)"))
            }
            return ok(.string(id))

        case "tile.open":
            guard let target = args["target"], !target.isEmpty else { return fail("target required") }
            guard let id = onCallerBoard({ ctl.open(target: target, at: near(from)) }) else { return fail("couldn't open \(target)") }
            if let from { ctl.addLink(from: from, to: id, kind: .spawned) }
            adopt(id)
            return ok(.string(id))

        case "tile.close":
            guard let id = req.tileID, store.findTile(id) != nil else { return fail("no such tile") }
            // A shell tile running `pitwall tile close` is the user, not an agent.
            ctl.closeTile(id, by: isAgentCaller(from) && from != id ? .agent(from!) : .user)
            return ok()

        case "tile.focus":
            guard let id = req.tileID, let (b, _) = store.findTile(id) else { return fail("no such tile") }
            // The one command that moves the view: it asks to show a tile.
            ctl.switchBoard(b.id).flyTo(tileID: id, fill: false)
            return ok()

        case "tile.read":
            guard let id = req.tileID, let t = store.findTile(id)?.tile else { return fail("no such tile") }
            guard let sid = t.sessionID, t.isTerminalBacked else { return fail("\(t.displayName) is not a terminal") }
            let bytes = Int(args["bytes"] ?? "") ?? 16000
            guard let text = Sessions.scrollback(sid, bytes: bytes) else { return fail("session not running") }
            return ok(.string(Sessions.plain(text)))

        case "tile.send":
            guard let id = req.tileID else { return fail("tile id required") }
            guard let s = ctl.surface(for: id) else {
                // Not on screen: type it into the session directly.
                if let err = ctl.typeInto(id, chunks: Sessions.textChunks(args["text"] ?? "")) { return fail(err) }
                return ok()
            }
            // Text is pasted; line breaks become Return key presses.
            let text = (args["text"] ?? "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let parts = text.components(separatedBy: "\n")
            for (i, part) in parts.enumerated() {
                if i < parts.count - 1 { s.submit(part) } else if !part.isEmpty { s.sendText(part) }
            }
            return ok()

        case "tile.key":
            guard let id = req.tileID else { return fail("tile id required") }
            guard let s = ctl.surface(for: id) else {
                var bytes = Data()
                for k in (args["keys"] ?? "").split(separator: " ") {
                    guard let b = Sessions.keyBytes[k.lowercased()] else { return fail("unknown key \(k); use up/down/left/right/return/escape/tab/space") }
                    bytes += Data(b.utf8)
                }
                if let err = ctl.typeInto(id, chunks: [(bytes, 50_000)]) { return fail(err) }
                return ok()
            }
            for k in (args["keys"] ?? "").split(separator: " ") {
                guard s.press(key: String(k)) else { return fail("unknown key \(k); use up/down/left/right/return/escape/tab/space") }
            }
            return ok()

        case "agent.status":
            guard let id = req.tileID, store.findTile(id) != nil else { return fail("run this inside a Pitwall tile") }
            guard let state = AgentState(rawValue: args["state"] ?? "") ?? (args["state"] == "needs-you" ? .waiting : nil) else {
                return fail("state must be one of: working, waiting, done, error, idle")
            }
            let msg = args["message"].flatMap { $0.isEmpty ? nil : $0 }
            ctl.setState(id, state, message: msg)
            return ok()

        case "agent.usage":
            guard let raw = req.tileID ?? from, let id = ctl.resolveHookTile(raw, args: args), store.findTile(id) != nil else { return ok() }
            store.updateTile(id) { t in
                if let c = Double(args["cost"] ?? "") { t.costUSD = c }
                if let p = Double(args["context_pct"] ?? "") { t.contextPct = Int(p) }
                if let m = args["model"], !m.isEmpty { t.model = m }
            }
            ctl.reconcileIfVisible(id)
            return ok()

        case "agent.hook":
            guard let raw = req.tileID, let id = ctl.resolveHookTile(raw, args: args) else { return ok() }
            // A remote session's tile may live in another window than its host.
            let hc = Windows.shared.showing(store.findTile(id)?.board.id)?.controller ?? ctl
            if let out = hc.handleHook(tileID: id, args: args) { return ok(.object(["hookOutput": .string(out)])) }
            return ok()

        case "link.list":
            if let chat {
                // A chat's links: the tiles it started, and every other chat of its
                // workspace, which it can message ("paired": the user marked them as working together).
                let started = store.delegated(by: chat.chat.id).map { t -> JSONValue in
                    guard case .object(var o) = describe(t) else { return describe(t) }
                    o["relation"] = .string("started")
                    return .object(o)
                }
                let h = chat.board.harness
                let peers = (h?.sessions ?? []).filter { $0.id != chat.chat.id }
                    .sorted { $0.lastActiveAt > $1.lastActiveAt }.map { r -> JSONValue in
                    let a = h?.agent(r.agentID)
                    let paired = h?.chatsLinked(chat.chat.id, r.id) == true
                    var o: [String: JSONValue] = ["id": .string(r.id), "kind": .string("harness"),
                                                  "relation": .string(h?.relation(from: chat.chat.id, to: r) ?? "workspace"), "paired": .bool(paired),
                                                  "title": .string((a?.name ?? "Harness agent") + ": " + r.displayTitle),
                                                  "agent_state": .string(r.state.rawValue)]
                    if let e = a?.engine.rawValue { o["engine"] = .string(e) }
                    if let c = r.cwd { o["cwd"] = .string(c) }
                    if let branch = r.delegation?.branch { o["branch"] = .string(branch) }
                    return .object(o)
                }
                return ok(.array(started + peers))
            }
            guard let id = req.tileID ?? from else { return fail("run this inside a Pitwall tile") }
            // A tile a harness chat started can talk back to it.
            let starter: [JSONValue] = store.findTile(id)?.tile.delegatedBy.flatMap { store.findChat($0) }.map { c in
                [.object(["id": .string(c.chat.id), "kind": .string("harness"), "title": .string(c.agent?.name ?? "Harness agent"),
                          "relation": .string("started you"), "agent_state": .string(c.chat.state.rawValue)])]
            } ?? []
            let list = ctl.linkedTiles(of: id).map { (l, t) -> JSONValue in
                var d = describe(t)
                if case .object(var o) = d {
                    o["relation"] = .string(l.kind == .manual ? "linked" : (l.from == id ? "child" : "parent"))
                    d = .object(o)
                }
                return d
            }
            let peers = Portals.peers(of: id, boards: store.boards, portals: store.portals).map { p -> JSONValue in
                var d = describe(p.tile)
                if case .object(var o) = d {
                    o["relation"] = .string("portal")
                    o["board"] = .string(p.board.name)
                    o["board_id"] = .string(p.board.id)
                    o["portal_id"] = .string(p.portal.id)
                    d = .object(o)
                }
                return d
            }
            return ok(.array(starter + list + peers))

        case "mesh.status":
            return ok(JSONValue(any: Mesh.shared.status()))
        case "mesh.join":
            Mesh.shared.startJoining()
            return ok(JSONValue(any: Mesh.shared.status()))
        case "mesh.cancel":
            Mesh.shared.cancelJoining()
            return ok()
        case "mesh.adding":
            Mesh.shared.adding = args["on"] != "0"
            return ok()
        case "mesh.pair":
            if let e = Mesh.shared.pair(uri: args["uri"] ?? "") { return fail(e) }
            return ok(.string("pairing"))
        case "mesh.pin":
            if let e = Mesh.shared.pair(nearby: args["mac"] ?? "", code: args["code"] ?? "") { return fail(e) }
            return ok(.string("pairing"))
        case "mesh.drop":
            guard let id = args["mac"], Mesh.shared.peers.contains(where: { $0.id == id }) else { return fail("No such Mac") }
            Mesh.shared.remove(id)
            return ok()
        case "mesh.level":
            guard let id = args["mac"], let l = args["level"].flatMap(MeshPeer.Level.init(rawValue:)) else { return fail("mesh level <mac> see|talk|full") }
            Mesh.shared.setLevel(id, l)
            return ok()

        case "remote.list":
            return ok(.array(RemoteMCP.shared.clients.map { c in
                .object(["id": .string(c.id), "name": .string(c.name), "level": .string(c.level.rawValue),
                         "lastUsed": .string(c.lastUsed.map { ISO8601DateFormatter().string(from: $0) } ?? "")])
            } + [.object(["endpoint": .string(RemoteMCP.shared.endpoint ?? "")])]))
        case "remote.add":
            let l = args["level"].flatMap(MeshPeer.Level.init(rawValue:)) ?? .talk
            let (c, token) = RemoteMCP.shared.add(name: args["name"] ?? "", level: l)
            return ok(.object(["id": .string(c.id), "token": .string(token), "endpoint": .string(RemoteMCP.shared.endpoint ?? "")]))
        case "remote.drop":
            guard let id = args["client"], RemoteMCP.shared.client(id) != nil else { return fail("remote drop <id>") }
            RemoteMCP.shared.remove(id)
            return ok()
        case "remote.level":
            guard let id = args["client"], RemoteMCP.shared.client(id) != nil,
                  let l = args["level"].flatMap(MeshPeer.Level.init(rawValue:)) else { return fail("remote level <id> see|talk|full") }
            RemoteMCP.shared.setLevel(id, l)
            return ok()

        case "phone.send":
            // An agent (or the CLI) sends a message and files to the user's phone.
            var name = "Pitwall", context: String?
            if let chat {
                name = chat.agent?.name ?? "Harness agent"
                context = chat.board.name + " · " + chat.chat.displayTitle
            } else if let f = from, let (b, t) = store.findTile(f) {
                name = t.displayName
                context = b.name
            }
            let paths = (args["files"] ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            switch PhoneSends.shared.send(from: from ?? "", fromName: name, context: context, chatID: chat?.chat.id,
                                          title: args["title"], text: args["text"] ?? "", paths: paths, cwd: args["cwd"]) {
            case .failure(let e): return fail(e.message)
            case .success(let p):
                if chat == nil, let f = from, store.findTile(f) != nil {
                    ctl.model?.toast(.init(kind: .info, title: "\(name) sent to your phone", body: p.title ?? String(p.text.prefix(120)), tileID: f))
                }
                let files = p.files.isEmpty ? "" : " with \(p.files.count) file\(p.files.count == 1 ? "" : "s")"
                return ok(.string("Sending to the user's phone on Telegram\(files) (\(p.id)). It shows highlighted in Pitwall too; don't repeat it in your reply."))
            }

        case "sso.list":
            return ok(.array(AWSSignIn.shared.targets.map { t in
                .object(["name": .string(t.name), "profiles": .array(t.profiles.map { .string($0) })])
            }))
        case "sso.start":
            // An agent (aws_sign_in, wake=1) or the CLI: the link goes to the user's phone.
            var who = "Pitwall's command line"
            if let chat { who = "\(chat.agent?.name ?? "Harness agent") · \(chat.board.name) · \(chat.chat.displayTitle)" }
            else if let f = from, let (b, t) = store.findTile(f) { who = "\(t.displayName) · \(b.name)" }
            let phone = Prefs.shared.agentPhone && !AwayRelay.shared.readyChannels.isEmpty
            // A chat shows a card with the sign-in, so it doesn't need the phone.
            let card = args["wake"] == "1" && chat != nil
            if args["wake"] == "1", !phone, !card {
                return fail("Pitwall can't reach the user's phone (Telegram isn't set up, or messages from agents are off in Settings › Away). Ask them to run aws sso login.")
            }
            switch AWSSignIn.shared.start(args["name"], who: who, sender: from ?? "", wake: args["wake"] == "1" ? from : nil, posts: phone && !card, postsLater: phone && card) {
            case .failure(let e): return fail(e.message)
            case .success(let a): return ok(.object(["id": .string(a.id), "name": .string(a.target.name), "phone": .bool(phone)]))
            }
        case "sso.status":
            guard let a = args["id"].flatMap(AWSSignIn.shared.find) else { return fail("That sign-in was replaced by a newer one") }
            return ok(.object(["status": .string(a.status.rawValue), "code": .string(a.code ?? ""),
                               "url": .string(a.url?.absoluteString ?? ""), "portal": .string(a.target.portal?.absoluteString ?? ""), "error": .string(a.error ?? "")]))
        case "sso.cancel":
            guard let id = args["id"] else { return fail("sign-in id required") }
            AWSSignIn.shared.cancel(id)
            return ok()

        case "link.send":
            if let remote {
                guard let to = req.tileID else { return fail("tile_id required") }
                switch ctl.sendMessage(from: remote.id, to: to, text: args["text"] ?? "", remoteName: remote.name + " (remote agent)") {
                case .failure(let e): return fail(e.message)
                case .success(let d):
                    RemoteMCP.shared.noteTalked(client: remote.id, tile: to)
                    return ok(.string(d.text))
                }
            }
            guard let from, let to = req.tileID else { return fail("tile_id required") }
            switch ctl.sendMessage(from: from, to: to, text: args["text"] ?? "") {
            case .failure(let e): return fail(e.message)
            case .success(let d): return ok(.string(d.text))
            }

        case "portal.open":
            guard let src = from ?? args["source"] else { return fail("run this inside a Pitwall tile") }
            guard let q = args["board"], !q.isEmpty else { return fail("board required") }
            let agent = AgentKind(rawValue: args["agent"] ?? "claude") ?? .claude
            // Anything through the socket is an agent: the Settings toggle and the rate limit apply.
            switch ctl.openPortal(from: src, toBoard: q, task: args["task"], existing: args["to"].flatMap { $0.isEmpty ? nil : $0 },
                                  worktree: args["worktree"] != "0", agent: agent, by: .agent) {
            case .failure(let e): return fail(e.message)
            case .success(let r):
                var o: [String: JSONValue] = [
                    "portal_id": .string(r.portal.id), "tile_id": .string(r.tile.id), "tile_name": .string(r.tile.displayName),
                    "board_id": .string(r.board.id), "board": .string(r.board.name), "created": .bool(r.created),
                    "task_sent": .bool(r.delivery != nil),
                ]
                if let c = store.findTile(r.tile.id)?.tile.cwd { o["cwd"] = .string(c) }
                if let br = store.findTile(r.tile.id)?.tile.branch { o["branch"] = .string(br) }
                if let d = r.delivery { o["delivery"] = .string(d.text) }
                return ok(.object(o))
            }

        case "portal.list":
            guard let src = from ?? args["source"] else { return fail("run this inside a Pitwall tile") }
            return ok(.array(Portals.peers(of: src, boards: store.boards, portals: store.portals).map { p in
                var o: [String: JSONValue] = [
                    "portal_id": .string(p.portal.id), "tile_id": .string(p.tile.id), "tile_name": .string(p.tile.displayName),
                    "board": .string(p.board.name), "board_id": .string(p.board.id), "state": .string(p.tile.state.rawValue),
                ]
                if let c = p.tile.cwd { o["cwd"] = .string(c) }
                if let b = p.tile.branch { o["branch"] = .string(b) }
                return .object(o)
            }))

        case "portal.close":
            guard let src = from ?? args["source"] else { return fail("run this inside a Pitwall tile") }
            let p: Portal
            if let pid = args["portal"], !pid.isEmpty {
                guard let x = store.portal(pid), x.involves(src) else { return fail("no portal \(pid)") }
                p = x
            } else if let to = args["to"], !to.isEmpty {
                let pair: Set<String> = [src, to]
                guard let x = store.portals.first(where: { $0.key == pair }) else { return fail("no portal between this tile and \(to)") }
                p = x
            } else {
                return fail("give portal or to")
            }
            ctl.closePortal(p.id, by: isAgentCaller(src) ? .agent(src) : .user)
            return ok(.string("closed"))

        case "link.inbox":
            guard let id = remote?.id ?? from ?? req.tileID else { return fail("run this inside a Pitwall tile") }
            let msgs = store.inbox[id] ?? []
            store.inbox[id] = nil
            return ok(.array(msgs.map { .object(["from": .string($0.from), "fromName": .string($0.fromName), "text": .string($0.text)]) }))

        default:
            return fail("unknown command \(req.cmd)")
        }
    }
}
