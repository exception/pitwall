import AppKit
import Combine

struct WorkflowRun: Codable, Identifiable {
    enum Outcome: String, Codable {
        case reviewed = "Review complete"
        case unavailable = "Local model unavailable"
        case invalid = "Invalid model response"
        case cancelled = "Cancelled"
    }
    var id: Date
    var outcome: Outcome
    var scheduled: Bool
    var count: Int
}

/// Owned by the app, never by a particular window. Mutations happen on the
/// main thread, like Store and Scheduler. The model request runs asynchronously.
final class WorkflowInsights: ObservableObject {
    static let shared = WorkflowInsights(file: PitwallPaths.support.appendingPathComponent("workflow-insights.json"))

    private struct State: Codable {
        var options = ReviewOptions()
        var days: [WorkflowDay] = []
        var findings: [WorkflowFinding] = []
        var dismissed: [WorkflowChange: Date] = [:]
        var history: [WorkflowRun] = []
        var nextCheck: Date?
        var changed = false
    }

    private let file: URL?
    private let prefs: Prefs
    private var state = State()
    private var timer: Timer?
    private var pendingSave: DispatchWorkItem?
    private var review: Task<Void, Never>?
    private var runningScheduled = false
    private var undoValues: [WorkflowChange: WorkflowValue] = [:]
    private let clock: () -> Date
    private let rank: (String, String) async throws -> [WorkflowChange]
    private var since: Date
    private var lastDay: Date
    @Published private(set) var saveFailed = false
    @Published private(set) var reviewing = false

    var options: ReviewOptions { state.options }
    var days: [WorkflowDay] { state.days }
    var history: [WorkflowRun] { state.history }
    var nextCheck: Date? { state.nextCheck }
    var findings: [WorkflowFinding] { state.findings }
    var recording: Bool { options.recording }

    init(file: URL?, prefs: Prefs = .shared, clock: @escaping () -> Date = Date.init,
         rank: @escaping (String, String) async throws -> [WorkflowChange] = LocalReviewer.rank) {
        self.file = file
        self.prefs = prefs
        self.clock = clock
        self.rank = rank
        since = clock()
        lastDay = Calendar.current.startOfDay(for: since)
        if let file, FileManager.default.fileExists(atPath: file.path) {
            do {
                state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
                state.options.normalize()
                prune()
            } catch { saveFailed = true }
        }
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        cancel()
        if pendingSave != nil { save() }
    }

    func configure(_ edit: (inout ReviewOptions) -> Void) {
        var next = options
        edit(&next)
        next.normalize()
        guard next != options else { return }
        let old = options
        cancel()
        state.options = next
        if old.categories != next.categories || old.recording != next.recording { since = clock() }
        if !old.categories.isSubset(of: next.categories) {
            for i in state.days.indices {
                state.days[i].counts = state.days[i].counts.filter { next.categories.contains($0.key.category) }
            }
            state.days.removeAll { $0.counts.isEmpty }
            state.findings = []
            state.history = []
            state.dismissed = [:]
            undoValues = [:]
            state.changed = !state.days.isEmpty
        }
        if !next.scheduled { state.nextCheck = nil }
        else if !old.scheduled || next.hours != old.hours { scheduleNext() }
        prune()
        save()
    }

    func clear() {
        cancel()
        state = State(options: options)
        undoValues = [:]
        since = clock()
        if options.scheduled { scheduleNext() }
        save()
    }

    /// Drop any metrics outside the selected categories before aggregating.
    func record(_ metric: WorkflowMetric, _ value: Int = 1) {
        guard recording, options.categories.contains(metric.category), value >= 0, value <= 1_000_000_000_000 else { return }
        assert(Thread.isMainThread)
        let today = Calendar.current.startOfDay(for: clock())
        if today != lastDay { prune() }
        if state.days.last?.id != today { state.days.append(WorkflowDay(id: today)) }
        state.days[state.days.count - 1].counts[metric, default: 0] += value
        state.changed = true
        // Coalesce bursts without delaying persistence indefinitely.
        if pendingSave == nil {
            let work = DispatchWorkItem { [weak self] in self?.save() }
            pendingSave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }

    func approval(start: Date, denied: Bool) {
        guard recording, start >= since else { return }
        let seconds = Int(max(0, clock().timeIntervalSince(start)))
        record(.approvals)
        record(.waitSeconds, seconds)
        if seconds >= 300 { record(.longWaits) }
        if denied { record(.denials) }
    }

    func totals(_ length: Int = 7) -> [WorkflowMetric: Int] {
        WorkflowDay.totals(days, through: clock(), length: min(length, options.retention), categories: options.categories)
    }

    private func scheduleNext() {
        state.nextCheck = clock().addingTimeInterval(Double(options.hours) * 3600)
    }

    func tick(idleSeconds: Double? = nil) {
        let now = clock()
        if Calendar.current.startOfDay(for: now) != lastDay { prune(); objectWillChange.send() }
        guard recording, options.scheduled, !reviewing, now >= (nextCheck ?? .distantPast) else { return }
        if !state.changed || totals().isEmpty {
            state.changed = false
            scheduleNext()
            save()
            return
        }
        if options.idleOnly && (idleSeconds ?? CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .init(rawValue: ~0)!)) < 300 { return }
        run(scheduled: true)
    }

    private func candidates() -> [WorkflowFinding] {
        WorkflowFinding.detect(totals(), at: clock()).filter { !suppressed($0.id) && $0.id.current(prefs) != $0.id.desired }
    }

    var reviewInput: String {
        LocalReviewer.payload(totals(), changes: candidates().map(\.id))
    }

    func run(scheduled: Bool = false) {
        guard recording, !reviewing, !totals().isEmpty, !scheduled || options.scheduled else { return }
        let findings = candidates()
        let input = LocalReviewer.payload(totals(), changes: findings.map(\.id))
        let model = options.ollamaModel
        runningScheduled = scheduled
        reviewing = true
        state.changed = false
        if options.scheduled { scheduleNext() }
        review = Task { @MainActor [weak self, rank] in
            do {
                try Task.checkCancellation()
                var result = findings
                if let model, !findings.isEmpty {
                    let order = try await rank(model, input)
                    result = try LocalReviewer.ordered(findings, by: order)
                }
                guard !Task.isCancelled, let self else { return }
                self.state.findings = result
                self.undoValues = [:]
                self.finish(.reviewed, count: result.count)
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(error as? LocalReviewer.Failure == .invalid ? .invalid : .unavailable)
            }
        }
    }

    func cancel() {
        guard let review else { return }
        review.cancel()
        finish(.cancelled)
    }

    private func finish(_ outcome: WorkflowRun.Outcome, count: Int = 0) {
        review = nil
        reviewing = false
        if outcome != .reviewed { state.changed = true }
        state.history.insert(WorkflowRun(id: clock(), outcome: outcome, scheduled: runningScheduled, count: count), at: 0)
        state.history = Array(state.history.prefix(50))
        save()
    }

    func suppressed(_ change: WorkflowChange) -> Bool {
        guard let at = state.dismissed[change] else { return false }
        return clock().timeIntervalSince(at) < 30 * 86400
    }

    func pending(_ prefs: Prefs) -> [WorkflowFinding] {
        findings.filter { !suppressed($0.id) && $0.id.current(prefs) != $0.id.desired }
    }

    func dismiss(_ change: WorkflowChange) {
        state.dismissed[change] = clock()
        save()
    }

    func apply(_ change: WorkflowChange, replacing old: WorkflowValue, prefs: Prefs) {
        guard !reviewing, pending(prefs).contains(where: { $0.id == change }), change.current(prefs) == old else { return }
        undoValues[change] = old
        change.set(change.desired, on: prefs)
        objectWillChange.send()
    }

    func canUndo(_ change: WorkflowChange, prefs: Prefs) -> Bool {
        suppressed(change) || (undoValues[change] != nil && change.current(prefs) == change.desired)
    }

    func undo(_ change: WorkflowChange, prefs: Prefs) {
        if let value = undoValues.removeValue(forKey: change), change.current(prefs) == change.desired {
            change.set(value, on: prefs)
        }
        state.dismissed[change] = nil
        save()
    }

    private func prune() {
        lastDay = Calendar.current.startOfDay(for: clock())
        let start = Calendar.current.date(byAdding: .day, value: 1 - options.retention, to: lastDay) ?? lastDay
        let before = days.count + findings.count + history.count + state.dismissed.count
        state.days.removeAll { $0.id < start }
        // A suggestion is a snapshot of seven days. Drop it once its
        // supporting data would reach beyond retention or it is a week old.
        let cutoff = Calendar.current.date(byAdding: .day, value: 6, to: start) ?? start
        let fresh = Calendar.current.date(byAdding: .day, value: -6, to: lastDay) ?? lastDay
        state.findings.removeAll { $0.at < max(cutoff, fresh) }
        state.history.removeAll { $0.id < start }
        state.dismissed = state.dismissed.filter { $0.value >= start && clock().timeIntervalSince($0.value) < 30 * 86400 }
        if before != days.count + findings.count + history.count + state.dismissed.count { save() }
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
        objectWillChange.send()
        guard let file else { return }
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            if saveFailed { saveFailed = false }
        } catch { saveFailed = true }
    }
}
