import AppKit

/// Terminal → chat hand-over. The same engine conversation moves from a
/// terminal tile on the wall into a chat; only one side runs it at a time.
extension HarnessSession {
    /// The tile this chat was moved to (older versions could), if it's still on the wall.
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
