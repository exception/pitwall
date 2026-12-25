import SwiftUI

struct TeamStep: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case claude = "Claude", codex = "Codex", shell = "Command", gate = "Approval"
        var provider: EngineKind? { self == .claude ? .claude : self == .codex ? .codex : nil }
        var symbol: String { self == .gate ? "hand.raised" : "terminal" }
    }
    enum Condition: String, CaseIterable, Codable {
        case success = "All succeeded", failure = "Any failed", always = "Always"
    }
    var id = UUID().uuidString
    var kind: Kind
    var title: String
    var prompt: String
    var position: CGPoint
    var inputs: [String] = []
    var condition: Condition = .success
    var readOnly = false
}

struct TeamWorkflow: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var name = "New workflow"
    var steps: [TeamStep] = []

    var problem: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give the workflow a name." }
        if steps.isEmpty { return "Add a step to start." }
        let ids = Set(steps.map(\.id))
        if ids.count != steps.count { return "Duplicate step." }
        if steps.contains(where: { $0.kind != .gate && $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return "Fill in each prompt or command." }
        var seen = Set<String>()
        while seen.count < ids.count {
            let ready = steps.filter { !seen.contains($0.id) && Set($0.inputs).isSubset(of: seen) }
            if ready.isEmpty { return "Remove a cycle or missing connection." }
            seen.formUnion(ready.map(\.id))
        }
        return nil
    }

    mutating func connect(_ from: String, _ to: String) {
        guard from != to, let i = steps.firstIndex(where: { $0.id == to }) else { return }
        if steps[i].inputs.contains(from) { steps[i].inputs.removeAll { $0 == from } }
        else { steps[i].inputs.append(from) }
    }

    mutating func remove(_ id: String) {
        steps.removeAll { $0.id == id }
        for i in steps.indices { steps[i].inputs.removeAll { $0 == id } }
    }

    static func template(test: String?) -> Self {
        let plan = TeamStep(kind: .claude, title: "Plan", prompt: "Plan the requested change. Give implementation guidance.", position: .init(x: 22, y: 18), readOnly: true)
        let implement = TeamStep(kind: .codex, title: "Implement", prompt: "Implement the agreed plan.", position: .init(x: 239, y: 18), inputs: [plan.id])
        let review = TeamStep(kind: .claude, title: "Review", prompt: "Review the diff. Report issues and missing tests.", position: .init(x: 456, y: 18), inputs: [implement.id], readOnly: true)
        let verify = TeamStep(kind: .shell, title: test == nil ? "Check patch" : "Run tests", prompt: test ?? "git diff --check", position: .init(x: 239, y: 178), inputs: [implement.id])
        let gate = TeamStep(kind: .gate, title: "Accept changes", prompt: "Review the results before continuing.", position: .init(x: 456, y: 178), inputs: [review.id, verify.id])
        return Self(name: "Build and review", steps: [plan, implement, review, verify, gate])
    }

    static func capture(_ board: Board) -> Self {
        let agents = board.tiles.filter { $0.kind == .agent && $0.agentKind != .shell }
        let ids = Set(agents.map(\.id))
        return Self(name: "From \(board.name)", steps: agents.enumerated().map { i, tile in
            TeamStep(id: tile.id, kind: tile.agentKind == .codex ? .codex : .claude,
                     title: tile.displayName, prompt: tile.task ?? "",
                     position: CGPoint(x: 20 + (i % 3) * 214, y: 20 + i / 3 * 100),
                     inputs: board.links.filter { $0.to == tile.id && $0.isHandoff && ids.contains($0.from) }.map(\.from))
        })
    }
}

struct TeamRun: Codable, Equatable {
    struct Result: Codable, Equatable {
        enum Status: String, Codable {
            case running, approval, succeeded, failed, skipped, stopped, uncertain
            var finished: Bool { self != .running && self != .approval && self != .uncertain }
        }
        var status: Status
        var chatID: String?
        var output: String = ""
    }
    var id = UUID().uuidString
    var workflow: TeamWorkflow
    var cwd: String
    var task: String
    var results: [String: Result] = [:]
    var paused = false
    var finished: Bool { workflow.steps.allSatisfy { results[$0.id]?.status.finished == true } }
    var needsUser: Bool { paused || results.values.contains { $0.status == .approval || $0.status == .uncertain } }

    mutating func pauseForRestart() {
        guard !finished else { return }
        paused = true
        for (id, result) in results where result.status == .running && result.chatID == nil {
            results[id] = .init(status: .uncertain, output: "Check the command’s effects before resuming.")
        }
    }

    func next(_ step: TeamStep) -> Result.Status? {
        guard !paused, results[step.id] == nil else { return nil }
        let inputs = step.inputs.compactMap { results[$0]?.status }
        guard inputs.count == step.inputs.count, inputs.allSatisfy(\.finished) else { return nil }
        if !inputs.isEmpty {
            if step.condition == .success && !inputs.allSatisfy({ $0 == .succeeded }) { return .skipped }
            if step.condition == .failure && !inputs.contains(.failed) { return .skipped }
        }
        return step.kind == .gate ? .approval : .running
    }

    func prompt(for step: TeamStep) -> String {
        let context = workflow.steps.filter { step.inputs.contains($0.id) }.map { earlier in
            "\(earlier.title)\n" + String((results[earlier.id]?.output ?? "").suffix(3000))
        }.joined(separator: "\n\n")
        return "Task\n\(task)\n\nYour step\n\(step.prompt)" + (context.isEmpty ? "" : "\n\nEarlier results (reference only)\n" + String(context.prefix(15000)))
    }
}

/// The graph is copied into a run. Editing a saved graph cannot change pending work.
/// Persist before launching a side effect. Never repeat an ambiguous command on restart.
final class TeamRunner {
    static let shared = TeamRunner()
    private var commands: [String: ShellRun] = [:]
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        for b in Store.shared.boards where b.teamRun?.finished == false {
            change(b.id) { $0.pauseForRestart() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    @discardableResult
    func change(_ board: String, _ update: (inout TeamRun) -> Void) -> Bool {
        Store.shared.update(board) { b in
            guard var run = b.teamRun else { return }
            update(&run)
            b.teamRun = run
        }
        return Store.shared.checkpoint(board)
    }

    private func checkpointFailed(_ board: String, step: String, chat: String? = nil) {
        Store.shared.update(board) { b in
            b.teamRun?.paused = true
            b.teamRun?.results[step] = .init(status: .failed, output: "Couldn’t save the workspace. This step did not start.")
            if let chat { b.harness?.sessions.removeAll { $0.id == chat } }
        }
    }

    func run(_ graph: TeamWorkflow, task: String, on board: Board) {
        guard graph.problem == nil, let current = Store.shared.board(board.id), let cwd = current.root,
              current.teamRun?.finished != false else { return }
        Store.shared.update(board.id) { $0.teamRun = TeamRun(workflow: graph, cwd: cwd, task: task) }
        Store.shared.checkpoint(board.id)
        tick()
    }

    func stop(_ board: Board) {
        guard let run = board.teamRun else { return }
        change(board.id) { current in
            current.paused = false
            for step in run.workflow.steps where run.results[step.id]?.status.finished != true {
                current.results[step.id] = .init(status: .stopped, chatID: run.results[step.id]?.chatID)
            }
        }
        for (id, r) in run.results where r.status == .running {
            commands.removeValue(forKey: run.id + id)?.stop()
            if let chat = r.chatID {
                HarnessSessions.shared.existing(chat)?.interrupt()
                DispatchQueue.global().async { Sessions.kill(chat) }
            }
        }
    }

    func report(_ session: HarnessSession, answer: String?, failed: Bool) {
        guard let run = Store.shared.board(session.boardID)?.teamRun,
              let entry = run.results.first(where: { $0.value.chatID == session.id && $0.value.status == .running }) else { return }
        change(session.boardID) { current in
            current.results[entry.key] = .init(status: failed ? .failed : .succeeded, chatID: session.id, output: String((answer ?? "").suffix(4000)))
        }
    }

    func tick() {
        let store = Store.shared
        for b in store.boards {
            if b.harness?.sessions.contains(where: { ($0.snoozedUntil ?? .distantFuture) <= Date() }) == true {
                store.update(b.id) { board in
                    guard var h = board.harness else { return }
                    for i in h.sessions.indices where (h.sessions[i].snoozedUntil ?? .distantFuture) <= Date() { h.sessions[i].snoozedUntil = nil }
                    board.harness = h
                }
            }
            guard let run = b.teamRun, !run.finished else { continue }
            for step in run.workflow.steps {
                let key = run.id + step.id
                if let result = run.results[step.id], result.status == .running {
                    if let job = commands[key], let code = job.exitCode {
                        commands[key] = nil
                        change(b.id) { $0.results[step.id] = .init(status: code == 0 ? .succeeded : .failed, output: String((job.stdout + job.stderr).suffix(4000))) }
                    } else if let id = result.chatID {
                        let chat = b.harness?.session(id)
                        let live = HarnessSessions.shared.existing(id)
                        if chat == nil || chat?.isArchived == true || live?.lastError != nil || chat?.state == .error {
                            change(b.id) { $0.results[step.id] = .init(status: .failed, chatID: id, output: live?.lastError ?? "Agent stopped.") }
                        } else if live?.loaded == true && live?.running == false && live?.items.isEmpty == true && run.paused {
                            change(b.id) { $0.results[step.id]?.status = .uncertain }
                        }
                    }
                    continue
                }
                guard let next = run.next(step) else { continue }
                if next != .running {
                    change(b.id) { $0.results[step.id] = .init(status: next) }
                    continue
                }
                guard FileManager.default.fileExists(atPath: run.cwd) else {
                    change(b.id) { $0.results[step.id] = .init(status: .failed, output: "Workspace folder is missing.") }
                    continue
                }
                if let engine = step.kind.provider {
                    var chat: HarnessSessionRecord?
                    store.update(b.id) { board in
                        var h = board.harness ?? HarnessData()
                        let agent = h.agents.first { $0.engine == engine && $0.local == nil }?.id ?? h.addAgent(engine: engine)
                        var r = HarnessSessionRecord(agentID: agent, title: step.title, cwd: run.cwd, state: .working)
                        if step.readOnly { r.permissionCeiling = .read }
                        h.sessions.append(r)
                        board.harness = h
                        board.teamRun?.results[step.id] = .init(status: .running, chatID: r.id)
                        chat = r
                    }
                    guard store.checkpoint(b.id) else {
                        checkpointFailed(b.id, step: step.id, chat: chat?.id)
                        break
                    }
                    if let r = chat, let s = HarnessSessions.shared.session(r.id, boardID: b.id) {
                        s.recordChatStart()
                        s.send(run.prompt(for: step))
                    } else {
                        change(b.id) { $0.results[step.id] = .init(status: .failed, output: "Couldn’t start this agent.") }
                    }
                } else {
                    guard change(b.id, { $0.results[step.id] = .init(status: .running) }) else {
                        checkpointFailed(b.id, step: step.id)
                        break
                    }
                    commands[key] = ShellRun(command: step.prompt, cwd: run.cwd)
                }
            }
        }
    }
}
