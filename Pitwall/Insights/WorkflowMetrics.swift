import Foundation

enum WorkflowCategory: String, Codable, CaseIterable {
    case navigation, models, waits, tools, usage

    var title: String {
        switch self {
        case .navigation: "Sessions & navigation"
        case .models: "Models & reasoning"
        case .waits: "Approvals & outcomes"
        case .tools: "Tools & edits"
        case .usage: "Usage & cost"
        }
    }

    var detail: String {
        switch self {
        case .navigation: "Chat starts, agent launches, worktrees, switches and handoffs."
        case .models: "Provider counts and explicit model and effort choices."
        case .waits: "Decisions, delays, interruptions, turn times and errors."
        case .tools: "Tool counts by family, duration and failure totals."
        case .usage: "Reported output tokens and Claude cost estimates."
        }
    }
}

/// The only data accepted by the activity store. Never persist a tool name,
/// session ID, free-form model identifier or any part of the transcript.
enum WorkflowMetric: String, Codable, CaseIterable {
    case chats, agents, worktrees, dispatches, requestedWorktrees, workspaceSwitches, modeSwitches, handoffs
    case claudeChats, codexChats, localChats, modelChanges, effortChanges, claudeChoices, opusHigh, sonnetHigh
    case approvals, denials, waitSeconds, longWaits, turns, turnSeconds, timedTurns, interrupted, errors
    case commands, edits, reads, otherTools, failedTools, toolSeconds, retries
    case outputTokens, costMicros

    var category: WorkflowCategory {
        switch self {
        case .chats, .agents, .worktrees, .dispatches, .requestedWorktrees, .workspaceSwitches, .modeSwitches, .handoffs: .navigation
        case .claudeChats, .codexChats, .localChats, .modelChanges, .effortChanges, .claudeChoices, .opusHigh, .sonnetHigh: .models
        case .approvals, .denials, .waitSeconds, .longWaits, .turns, .turnSeconds, .timedTurns, .interrupted, .errors: .waits
        case .commands, .edits, .reads, .otherTools, .failedTools, .toolSeconds, .retries: .tools
        case .outputTokens, .costMicros: .usage
        }
    }

    static func family(_ name: String) -> Self {
        switch name.lowercased() {
        case "bash", "shell", "exec_command", "commandexecution": .commands
        case "edit", "write", "multiedit", "apply_patch", "filechange", "notebookedit": .edits
        case "read", "grep", "glob", "search", "read_file": .reads
        default: .otherTools
        }
    }
}

struct WorkflowDay: Codable, Identifiable {
    var id: Date
    var counts: [WorkflowMetric: Int] = [:]

    static func totals(_ days: [Self], through now: Date, length: Int,
                       categories: Set<WorkflowCategory>, calendar: Calendar = .current) -> [WorkflowMetric: Int] {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: 1 - length, to: today) ?? today
        var result: [WorkflowMetric: Int] = [:]
        for day in days where day.id >= start && day.id <= now {
            for (metric, n) in day.counts where categories.contains(metric.category) {
                result[metric, default: 0] += n
            }
        }
        return result
    }
}

struct ReviewOptions: Codable, Equatable {
    var recording = false
    var scheduled = false
    var hours = 24
    var idleOnly = true
    var retention = 30
    var categories = Set(WorkflowCategory.allCases)
    /// nil selects the built-in reviewer, which needs no model server.
    var ollamaModel: String?

    mutating func normalize() {
        hours = min(168, max(1, hours))
        if ![7, 30, 90].contains(retention) { retention = 30 }
        if categories.isEmpty { recording = false }
        if !recording { scheduled = false }
    }
}

/// The reviewer can prioritize these changes. Only the user can apply one.
enum WorkflowChange: String, Codable, CaseIterable {
    case worktree, notifications, opus, sonnet

    var title: String {
        switch self {
        case .worktree: "Start agents in a new worktree"
        case .notifications: "Get notified about pending approvals"
        case .opus: "Use Opus with High effort"
        case .sonnet: "Use Sonnet with High effort"
        }
    }

    var target: String {
        switch self {
        case .worktree: "New worktree by default"
        case .notifications: "System notifications"
        case .opus, .sonnet: "Claude default for new chats"
        }
    }

    var detail: String {
        switch self {
        case .worktree: "Use a separate branch for new Code agents. Existing work stays in place."
        case .notifications: "Notify you when Pitwall is in the background. Approval rules stay the same."
        case .opus, .sonnet: "Applies to new Claude chats without overrides. Higher effort may increase usage."
        }
    }

    var desired: WorkflowValue {
        switch self {
        case .worktree, .notifications: .toggle(true)
        case .opus, .sonnet: .model(rawValue, "high")
        }
    }

    func current(_ prefs: Prefs) -> WorkflowValue {
        switch self {
        case .worktree: .toggle(prefs.worktreeByDefault)
        case .notifications: .toggle(prefs.systemNotifications)
        case .opus, .sonnet: .model(prefs.chatModels["claude"], prefs.chatEfforts["claude"])
        }
    }

    func set(_ value: WorkflowValue, on prefs: Prefs) {
        switch (self, value) {
        case (.worktree, .toggle(let on)): prefs.worktreeByDefault = on
        case (.notifications, .toggle(let on)): prefs.systemNotifications = on
        case (.opus, .model(let model, let effort)), (.sonnet, .model(let model, let effort)):
            prefs.chatModels["claude"] = model
            prefs.chatEfforts["claude"] = effort
        default: break
        }
    }
}

enum WorkflowValue: Equatable {
    case toggle(Bool)
    case model(String?, String?)

    var label: String {
        switch self {
        case .toggle(let on): on ? "On" : "Off"
        case .model(let model, let effort): (model?.capitalized ?? "Default") + "  " + (effort.map(CodexEngine.effortLabel) ?? "Default effort")
        }
    }
}

struct WorkflowFinding: Identifiable, Equatable, Codable {
    let id: WorkflowChange
    let count: Int
    let total: Int
    let at: Date

    var evidence: String {
        switch id {
        case .worktree: "You requested a worktree for \(count) of \(total) individual Code launches with the default off."
        case .notifications: "\(count) of \(total) approval decisions took at least five minutes."
        case .opus, .sonnet: "You selected this combination in \(count) of \(total) new Claude chats with explicit choices."
        }
    }

    static func detect(_ totals: [WorkflowMetric: Int], at date: Date) -> [Self] {
        func repeated(_ change: WorkflowChange, _ numerator: WorkflowMetric, _ denominator: WorkflowMetric) -> Self? {
            let n = totals[numerator] ?? 0, total = totals[denominator] ?? 0
            guard total >= 8, n <= total, Double(n) / Double(total) > 0.75 else { return nil }
            return Self(id: change, count: n, total: total, at: date)
        }
        var results = [repeated(.worktree, .requestedWorktrees, .dispatches),
                       repeated(.opus, .opusHigh, .claudeChoices),
                       repeated(.sonnet, .sonnetHigh, .claudeChoices)].compactMap { $0 }
        if let waits = totals[.longWaits], let n = totals[.approvals], waits >= 4, waits <= n {
            results.append(Self(id: .notifications, count: waits, total: n, at: date))
        }
        return results
    }
}


/// A chat has a replay phase on every connection. Count only new live
/// transitions and keep request timestamps in memory until the answer.
struct WorkflowSessionMetrics {
    private var requests: [String: Date] = [:]
    private var failedOperation: Int?
    private var previousCost: Double = 0
    var live = false

    mutating func processStarted() { previousCost = 0 }

    mutating func cost(_ total: Double, in insights: WorkflowInsights = .shared) {
        guard total.isFinite, total >= 0 else { return }
        defer { previousCost = total }
        let delta = total - previousCost
        if live, delta > 0, delta < 1_000_000 { insights.record(.costMicros, Int((delta * 1_000_000).rounded())) }
    }

    mutating func received(_ kind: ChatItem.Kind, in insights: WorkflowInsights = .shared) {
        guard live, insights.recording else { return }
        switch kind {
        case .turnEnd(let turn):
            insights.record(.turns)
            if turn.interrupted { insights.record(.interrupted) }
            if let seconds = turn.seconds, (0...31_536_000).contains(seconds) {
                insights.record(.timedTurns)
                insights.record(.turnSeconds, Int(seconds.rounded()))
            }
            if let n = turn.outputTokens, n > 0 { insights.record(.outputTokens, n) }
        case .ask(let ask) where !ask.isQuestion && ask.answer == nil && insights.options.categories.contains(.waits):
            requests[ask.requestID] = Date()
        case .tool(let tool) where tool.status != .running:
            insights.record(.family(tool.name))
            let operation = (tool.name + "\n" + tool.summary).hashValue
            if operation == failedOperation { insights.record(.retries) }
            failedOperation = tool.status == .failed ? operation : nil
            if tool.status == .failed { insights.record(.failedTools) }
            insights.record(.toolSeconds, Int(max(0, -tool.startedAt.timeIntervalSinceNow).rounded()))
        default: break
        }
    }

    mutating func answer(_ id: String, _ answer: PermissionAsk.Answer) {
        guard let start = requests.removeValue(forKey: id), answer != .expired else { return }
        WorkflowInsights.shared.approval(start: start, denied: answer == .deny)
    }

    mutating func endRequests() { requests.removeAll() }
}

extension HarnessSession {
    func recordChatStart() {
        let insights = WorkflowInsights.shared
        guard insights.recording else { return }
        insights.record(.chats)
        if agent?.local != nil { insights.record(.localChats); return }
        guard engine.kind == .claude else { insights.record(.codexChats); return }
        insights.record(.claudeChats)
        // A global default would not affect an agent or workspace override.
        let levels = loadoutLevels()
        guard let chat = levels.first?.1, chat.model != nil || chat.effort != nil,
              !levels.contains(where: { ($0.0 == .agent || $0.0 == .workspace) && ($0.1.model != nil || $0.1.effort != nil) })
        else { return }
        insights.record(.claudeChoices)
        if chosenEffort == "high" {
            if chosenModel == "opus" { insights.record(.opusHigh) }
            if chosenModel == "sonnet" { insights.record(.sonnetHigh) }
        }
    }
}
