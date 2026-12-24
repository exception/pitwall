import AppKit

/// Runs harness schedules: on a timer and on wake. A missed occurrence runs
/// once if it's within the catch-up window, otherwise it's noted as missed;
/// runs never stack. Each run is a divider in the chat and a dot in the loadout.
final class Scheduler: ObservableObject {
    static let shared = Scheduler()

    @Published private(set) var schedules: [Schedule] = ScheduleFile.load()
    private var timer: Timer?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        let t = Timer(timeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Give the network a moment after waking.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.tick() }
    }

    // MARK: Editing

    func schedules(agent: String) -> [Schedule] { schedules.filter { $0.agentID == agent } }

    func add(_ s: Schedule) {
        schedules.append(s)
        save()
    }

    func update(_ id: String, _ change: (inout Schedule) -> Void) {
        guard let i = schedules.firstIndex(where: { $0.id == id }) else { return }
        change(&schedules[i])
        save()
    }

    func remove(_ id: String) {
        schedules.removeAll { $0.id == id }
        save()
    }

    private func save() { ScheduleFile.save(schedules) }

    // MARK: Running

    func tick(now: Date = Date()) {
        // Another writer (an older build, a hand edit) may have changed the file.
        var changed = false
        for i in schedules.indices {
            guard let (occ, run) = schedules[i].due(now: now) else { continue }
            schedules[i].lastOccurrence = occ
            changed = true
            if run { fire(i, occurrence: occ) }
            else {
                schedules[i].record(.init(at: occ, outcome: .missed, note: "The Mac was asleep or Pitwall was closed"))
            }
        }
        changed = followRuns() || changed
        if changed { save() }
    }

    /// Runs it now (the schedule's "Run now" too).
    func runNow(_ id: String) {
        guard let i = schedules.firstIndex(where: { $0.id == id }) else { return }
        fire(i, occurrence: Date())
        save()
    }

    private func fire(_ i: Int, occurrence: Date) {
        let s = schedules[i]
        guard let b = Store.shared.board(s.boardID), let h = b.harness, let agent = h.agent(s.agentID) else {
            schedules[i].record(.init(at: occurrence, outcome: .skipped, note: "Its agent is gone"))
            return
        }
        var sessionID: String
        switch s.target {
        case .session:
            guard let sid = s.sessionID, h.session(sid) != nil else {
                schedules[i].record(.init(at: occurrence, outcome: .skipped, note: "Its chat is gone"))
                return
            }
            sessionID = sid
            // A run still waiting behind a long turn is skipped rather than piled up.
            if let live = HarnessSessions.shared.existing(sid), live.state == .working || live.state == .waiting,
               let since = live.turnStartedAt, Date().timeIntervalSince(since) > 3600 {
                schedules[i].record(.init(at: occurrence, outcome: .skipped, sessionID: sid, note: "The chat was busy for over an hour"))
                return
            }
        case .fresh:
            var cwd = b.root ?? AppModel.scratchFolder(agent)
            if s.worktree == true, let top = Git.toplevel(cwd),
               case .success(let wt) = Git.addWorktree(repo: top, name: "pw/scheduled-" + String(UUID().uuidString.prefix(6)).lowercased()) {
                cwd = wt
            }
            var r = HarnessSessionRecord(agentID: agent.id, cwd: cwd)
            r.title = "⏰ " + (s.parsed?.words ?? "Scheduled")
            sessionID = r.id
            Store.shared.update(b.id) { $0.harness?.sessions.append(r) }
        }
        guard let live = HarnessSessions.shared.session(sessionID, boardID: b.id) else {
            schedules[i].record(.init(at: occurrence, outcome: .failed, note: "Couldn't open the chat"))
            return
        }
        let words = s.parsed?.words ?? s.cron
        live.append(ChatItem(id: "sched-\(s.id)-\(Int(occurrence.timeIntervalSince1970))", kind: .divider("Scheduled run · " + words)))
        live.send(s.prompt)
        schedules[i].record(.init(at: occurrence, outcome: .running, sessionID: sessionID))
    }

    /// Runs finish (or fail) in their chats: mark them, and pass results on.
    private func followRuns() -> Bool {
        var changed = false
        for i in schedules.indices {
            for j in schedules[i].runs.indices where schedules[i].runs[j].outcome == .running {
                guard let sid = schedules[i].runs[j].sessionID, let c = Store.shared.findChat(sid) else {
                    schedules[i].runs[j].outcome = .failed; changed = true; continue
                }
                switch c.chat.state {
                case .done, .idle:
                    // Still starting up: the chat goes working first.
                    if Date().timeIntervalSince(schedules[i].runs[j].at) < 20 && c.chat.state == .idle { continue }
                    schedules[i].runs[j].outcome = .ran
                    changed = true
                    report(schedules[i], chat: c.chat, board: c.board)
                case .error:
                    schedules[i].runs[j].outcome = .failed
                    changed = true
                default: break
                }
            }
        }
        return changed
    }

    /// "Report to": the result goes to that agent's latest chat on the board.
    private func report(_ s: Schedule, chat: HarnessSessionRecord, board: Board) {
        guard let to = s.reportTo, let h = board.harness, h.agent(to) != nil else { return }
        let target = h.activeSessions(of: to).first?.id ?? {
            let r = HarnessSessionRecord(agentID: to, cwd: board.root)
            Store.shared.update(board.id) { $0.harness?.sessions.append(r) }
            return r.id
        }()
        guard let live = HarnessSessions.shared.session(target, boardID: board.id) else { return }
        let from = h.agent(s.agentID)?.name ?? "An agent"
        let result = chat.preview.map { String($0.prefix(4000)) } ?? "(no reply)"
        live.send("[Scheduled run of \(from) finished: \(s.parsed?.words ?? s.cron)] \(result)")
    }
}
