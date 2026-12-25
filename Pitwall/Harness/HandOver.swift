import AppKit

/// Terminal ⇄ chat hand-over. The same engine conversation moves between a
/// chat and a terminal tile on the wall; only one side runs it at a time.
extension HarnessSession {
    var canMoveToWall: Bool { record?.engineSessionID != nil }

    /// Remote Control needs Claude Code's interactive mode, which a chat's
    /// headless engine isn't, so "continue on phone" goes through the terminal.
    var canContinueOnPhone: Bool { canMoveToWall && engine.kind == .claude && agent?.local == nil }

    /// Ends the chat's engine and opens the conversation in a terminal tile.
    /// `remote`: with Remote Control on, so it also shows in the Claude app.
    func moveToWall(remote: Bool = false) {
        guard let r = record, let sid = r.engineSessionID, let c0 = Windows.shared.controller(forBoard: boardID) else { return }
        var command: String
        switch engine.kind {
        case .claude: command = ClaudeIntegration.resumeCommand(launchedWith: nil, session: sid, transcript: nil)
        case .codex: command = CodexEngine.terminalCommand + " resume " + shellQuote(sid)
        }
        if remote, engine.kind == .claude { command += " --remote-control " + shellQuote(r.displayTitle) }
        // The chat's engine stops; the next message here resumes it again.
        let id = self.id
        DispatchQueue.global().async { Sessions.kill(id) }
        let c = c0.switchBoard(boardID)
        guard let model = c.model else { return }
        model.setMode(.code)
        var t = Tile(kind: .agent, frame: .zero)
        t.cwd = r.cwd
        t.sessionID = t.id
        t.name = r.displayTitle
        t.command = command
        t.agentKind = engine.kind == .claude ? .claude : .codex
        if engine.kind == .claude {
            t.claudeSession = sid
            c.hookedTiles.insert(t.id)
        }
        let tid = c.addTile(t)
        WorkflowInsights.shared.record(.handoffs)
        append(ChatItem(id: "moved-\(tid)", kind: .divider(remote
            ? "On your phone through Remote Control (a terminal on the wall)  sending here picks it back up"
            : "Moved to the wall as a terminal  sending here picks it back up")))
        updateRecord { $0.movedToTile = tid }
    }

    /// The tile this chat was moved to, if it's still on the wall.
    var wallTile: String? {
        guard let id = record?.movedToTile, Store.shared.board(boardID)?.tiles.contains(where: { $0.id == id }) == true else { return nil }
        return id
    }
}

extension CanvasController {
    /// A Claude terminal whose conversation can continue as a chat.
    func canMoveToChat(_ t: Tile) -> Bool {
        t.kind == .agent && t.claudeSession != nil && hookedTiles.contains(t.id)
    }

    /// Closes the terminal and continues its conversation as a harness chat.
    func moveToChat(_ id: String) {
        guard let t = board.tiles.first(where: { $0.id == id }), let sid = t.claudeSession, let model else { return }
        model.ensureHarness()
        guard let agent = store.board(board.id)?.harness?.agents.first(where: { $0.engine == .claude && $0.local == nil }) else {
            model.toast(.init(kind: .error, title: "No Claude agent", body: "Add a Claude agent in Harness first."))
            return
        }
        var r = HarnessSessionRecord(agentID: agent.id, cwd: t.cwd)
        r.engineSessionID = sid
        r.title = t.displayName
        r.fromTile = t.displayName
        // The terminal's claude must stop before the chat resumes the conversation.
        closeTile(id)
        store.update(board.id) { b in
            b.harness?.sessions.append(r)
            b.harness?.selectedSessionID = r.id
        }
        model.setMode(.harness)
        model.selectSession(r.id)
    }
}

extension AppModel {
    /// Stops the session daemon and relaunches Pitwall, which starts the current
    /// daemon; tiles resume as after a reboot.
    static func restartDaemonAndRelaunch() {
        _ = try? UnixSocket.roundTrip(PitwallPaths.daemonSocket.path, DaemonRequest(op: .shutdown), as: DaemonResponse.self, timeout: 3)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // A test instance (PITWALL_HOME) relaunches its own binary with the same environment;
        // `open` would start it against the real home.
        let isolated = !(ProcessInfo.processInfo.environment["PITWALL_HOME"] ?? "").isEmpty
        let again = isolated ? "nohup " + shellQuote(Bundle.main.executablePath ?? "") + " >/dev/null 2>&1 &"
                             : "/usr/bin/open " + shellQuote(Bundle.main.bundlePath)
        p.arguments = ["-c", "sleep 1.5; " + again]
        try? p.run()
        NSApp.terminate(nil)
    }
}
