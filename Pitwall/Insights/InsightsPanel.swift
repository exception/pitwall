import SwiftUI

private extension WorkflowInsights {
    func option<T>(_ key: WritableKeyPath<ReviewOptions, T>) -> Binding<T> {
        Binding(get: { self.options[keyPath: key] }, set: { value in self.configure { $0[keyPath: key] = value } })
    }
}

struct LocalDataSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var service = WorkflowInsights.shared
    @State private var confirmClear = false
    @State private var cleared = false

    var body: some View {
        Card {
            RecordingRow()
            Text("Only daily totals are saved. Prompts, commands, terminal output, paths, clipboard contents and keystrokes are excluded.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Row("Keep activity for", "Older activity and reviews are deleted automatically.") {
                Picker("Retention", selection: service.option(\.retention)) {
                    ForEach([7, 30, 90], id: \.self) { Text("\($0) days").tag($0) }
                }.labelsHidden().frame(width: 110)
            }
        }
        Card {
            Text("Activity categories").fontWeight(.semibold)
            Text("Turning off a category deletes its counts and clears existing reviews and suggestions.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(WorkflowCategory.allCases, id: \.self) { category in
                Divider()
                Row(category.title, category.detail) {
                    Toggle(category.title, isOn: Binding(get: { service.options.categories.contains(category) }, set: { on in
                        service.configure {
                            if on { $0.categories.insert(category) }
                            else { $0.categories.remove(category) }
                        }
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
        }
        Card {
            Row("Workflow insights", "Review patterns and manage the background schedule.") {
                Button("Open insights") { model.showInsights() }
            }
            Divider()
            Row("Clear local activity", cleared && service.days.isEmpty ? "Activity cleared." : "Keep chats, workspaces and settings.") {
                Button("Clear activity…", role: .destructive) { confirmClear = true }
                    .disabled(service.days.isEmpty && service.history.isEmpty && !service.reviewing)
            }
        }
        .alert("Delete all workflow activity?", isPresented: $confirmClear) {
            Button("Delete activity", role: .destructive) { service.clear(); cleared = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops any review in progress and deletes all counts, suggestions and review history on this Mac. Recording preferences stay the same.")
        }
        if service.saveFailed { Text("Couldn’t save local activity. Check the Pitwall data folder.").foregroundStyle(.red) }
    }
}

private struct RecordingRow: View {
    @ObservedObject private var service = WorkflowInsights.shared

    var body: some View {
        Row("Record local activity", service.options.categories.isEmpty ? "Choose a category in Local data first." :
                "Save counts and durations on this Mac. Turning this off stops reviews.") {
            Toggle("Record local activity", isOn: service.option(\.recording))
                .labelsHidden().toggleStyle(.switch).disabled(service.options.categories.isEmpty)
        }
    }
}

struct InsightsPanel: View {
    enum Tab: String, CaseIterable {
        case suggestions = "Suggestions", activity = "Activity", usage = "Usage", schedule = "Schedule"
    }

    @ObservedObject var model: AppModel
    @ObservedObject private var service = WorkflowInsights.shared
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(.secondary)
                Text("Workflow insights").font(.system(size: 16, weight: .semibold))
                Spacer()
                if service.reviewing {
                    ProgressView().controlSize(.small)
                    Button("Stop") { service.cancel() }
                } else {
                    Button { service.run() } label: { Label("Run review", systemImage: "play") }
                        .disabled(!service.recording || service.totals().isEmpty)
                }
                Button { model.panel = nil } label: {
                    Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Close insights  Esc").accessibilityLabel("Close insights")
            }
            .padding(.horizontal, 18).frame(height: 58)
            HStack(spacing: 24) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    Button { model.insightsTab = tab } label: {
                        HStack(spacing: 6) {
                            Text(tab.rawValue)
                            let n = service.pending(prefs).count
                            if tab == .suggestions && n > 0 {
                                Text("\(n)").font(.caption.bold()).padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                        .frame(height: 36)
                        .foregroundStyle(model.insightsTab == tab ? Color.primary : .secondary)
                        .overlay(alignment: .bottom) {
                            if tab == model.insightsTab { Capsule().frame(height: 2) }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 19)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if service.saveFailed { Text("Couldn’t save local activity. Check the Pitwall data folder.").foregroundStyle(.red) }
                    if let run = service.history.first, run.outcome == .invalid || run.outcome == .unavailable {
                        Label(run.outcome.rawValue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text("Check Ollama or choose the built-in reviewer in Schedule. Previous suggestions are unchanged.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    switch model.insightsTab {
                    case .suggestions:
                        let totals = service.totals()
                        if totals[.edits, default: 0] >= 6 && totals[.commands, default: 0] >= 6 {
                            Card {
                                Text("Automate build and review").font(.headline)
                                Text("This week you made \(totals[.edits, default: 0]) edits and ran \(totals[.commands, default: 0]) commands. Try a reviewer and a test step after implementation.").foregroundStyle(.secondary)
                                Button("Open workflows") { model.showSettings(.workflows) }
                            }
                        }
                        suggestions
                    case .activity: WorkflowActivity()
                    case .usage: AgentUsage(model: model)
                    case .schedule: ReviewSchedule()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(19)
            }.id(model.insightsTab)
            Divider()
            HStack {
                Label(service.recording ? "Recording on this Mac" : "Recording off", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Local data") { model.showSettings(.data) }.buttonStyle(.link)
            }
            .padding(.horizontal, 19).frame(height: 46)
        }
        .padding(.top, model.topShift)
        .background(Color(ns: Theme.sidebarFill))
        .overlay(alignment: .leading) { Color.primary.opacity(0.09).frame(width: 1) }
        .ignoresSafeArea()
    }

    @ViewBuilder private var suggestions: some View {
        if !service.recording {
            Card {
                Label("Learn from your workflow", systemImage: "laptopcomputer").fontWeight(.semibold)
                Text("Pitwall can spot repeated model choices, worktree use and slow approvals. Only daily counts and durations are saved on this Mac.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                RecordingRow()
                Text("Background reviews are a separate choice under Schedule. You approve each change.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        let pending = service.pending(prefs)
        let reviewed = service.findings.filter { service.canUndo($0.id, prefs: prefs) }
        if let run = service.history.first(where: { $0.outcome == .reviewed }) {
            HStack {
                Text("Reviewed \(run.id.formatted(date: .abbreviated, time: .shortened))")
                Spacer()
                Text("7 days")
            }.font(.callout).foregroundStyle(.secondary)
        }
        if service.recording && pending.isEmpty && reviewed.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text(service.totals().isEmpty ? "Waiting for activity" : "No suggestions yet").font(.headline)
                Text("Reviews look at the last seven days. A pattern needs at least eight choices with more than 75% alike, or four approval waits of five minutes or longer.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Review schedule") { model.insightsTab = .schedule }.buttonStyle(.link)
            }
        }
        ForEach(pending) { finding in
            SuggestionRow(finding: finding).disabled(service.reviewing)
            Divider()
        }
        ForEach(reviewed) { finding in
            Row(finding.id.title, service.suppressed(finding.id) ? "Dismissed" : "Applied") {
                Button("Undo") { service.undo(finding.id, prefs: prefs) }.disabled(service.reviewing)
            }
        }
    }
}

private struct SuggestionRow: View {
    let finding: WorkflowFinding
    @ObservedObject private var service = WorkflowInsights.shared
    @ObservedObject private var prefs = Prefs.shared
    @State private var previous: WorkflowValue?

    var body: some View {
        let change = finding.id
        HStack(alignment: .top, spacing: 12) {
            Group {
                switch change {
                case .worktree: Image(systemName: "arrow.triangle.branch")
                case .notifications: Image(systemName: "bell")
                case .opus, .sonnet: PickerIcon.engine(.claude).image(size: 17)
                }
            }
            .frame(width: 31, height: 31).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 10) {
                Text(change.title).font(.headline)
                Text(finding.evidence).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let previous, previous == change.current(prefs) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(change.target).font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Text(previous.label)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(change.desired.label).foregroundStyle(.green)
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    Text(change.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Apply change") { service.apply(change, replacing: previous, prefs: prefs) }
                            .buttonStyle(.borderedProminent)
                        Button("Cancel") { self.previous = nil }
                    }
                } else {
                    HStack(spacing: 18) {
                        Button("Review change") { previous = change.current(prefs) }.buttonStyle(.link)
                        Button("Dismiss") { service.dismiss(change) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct ReviewSchedule: View {
    @ObservedObject private var service = WorkflowInsights.shared
    @State private var models: [String] = []
    @State private var looking = false
    @State private var failure: String?

    var body: some View {
        Card {
            Label("Review on this Mac", systemImage: "laptopcomputer").fontWeight(.semibold)
            Text("The built-in reviewer checks daily totals for patterns. An optional local model can rank suggestions. Neither can open a terminal, read your files or change settings.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        RecordingRow()
        Divider()
        Row("Background reviews", "Check for new activity while Pitwall is open.") {
            Toggle("Background reviews", isOn: service.option(\.scheduled)).labelsHidden().toggleStyle(.switch)
        }.disabled(!service.recording)
        Row("Review every", "Skip periods with no activity.") {
            Stepper(value: service.option(\.hours), in: 1...168) {
                Text(service.options.hours == 1 ? "1 hour" : "\(service.options.hours) hours").monospacedDigit()
            }.fixedSize()
        }
        Row("Wait until idle", "Start after five minutes of inactivity.") {
            Toggle("Wait until idle", isOn: service.option(\.idleOnly)).labelsHidden().toggleStyle(.switch)
        }
        if let date = service.nextCheck {
            Label(date > Date() ? "Next check \(date.formatted(date: .abbreviated, time: .shortened))" :
                    "Waiting for the next eligible check", systemImage: "clock").font(.callout).foregroundStyle(.secondary)
        }
        Divider()
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Reviewer").fontWeight(.medium)
                Spacer()
                Picker("Reviewer", selection: service.option(\.ollamaModel)) {
                    Text("Built-in").tag(String?.none)
                    ForEach(Set(models + [service.options.ollamaModel].compactMap { $0 }).sorted(), id: \.self) { model in
                        Text(model).tag(Optional(model))
                    }
                }.labelsHidden().frame(maxWidth: 210, alignment: .trailing)
            }
            HStack {
                PickerIcon.ollama.image(size: 16)
                Button("Find local Ollama models") {
                    looking = true
                    Task { @MainActor in
                        defer { looking = false }
                        do {
                            models = try await LocalReviewer.models()
                            failure = models.isEmpty ? "No compatible local models found." : nil
                        } catch { failure = "Couldn’t reach Ollama on this Mac." }
                    }
                }.buttonStyle(.link).disabled(looking)
                if looking { ProgressView().controlSize(.small) }
            }
            if let failure { Text(failure).font(.callout).foregroundStyle(.secondary) }
            Text("Selecting a model shares the summary below with Ollama on this Mac when there are suggestions to rank.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Divider()
        DisclosureGroup("Inspect next review input") {
            Text(service.reviewInput).font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
        }
        DisclosureGroup("Review history") {
            if service.history.isEmpty { Text("No reviews yet.").foregroundStyle(.secondary) }
            ForEach(service.history) { run in
                Row(run.outcome.rawValue, run.id.formatted(date: .abbreviated, time: .shortened)) {
                    VStack(alignment: .trailing) {
                        Text(run.scheduled ? "Scheduled" : "Manual")
                        if run.outcome == .reviewed { Text("\(run.count) suggested").foregroundStyle(.secondary) }
                    }.font(.callout)
                }.padding(.top, 9)
            }
        }
    }
}

private struct WorkflowActivity: View {
    @ObservedObject private var service = WorkflowInsights.shared
    @State private var length = 7

    var body: some View {
        let period = min(length, service.options.retention)
        let counts = service.totals(period)
        HStack {
            Text("Local activity").font(.headline)
            Spacer()
            Picker("Period", selection: $length) {
                Text("7 days").tag(7)
                if service.options.retention >= 30 { Text("30 days").tag(30) }
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 150)
        }
        if counts.isEmpty {
            Text("No recorded activity for this period.").foregroundStyle(.secondary)
            if !service.recording { RecordingRow() }
        } else {
            if service.options.categories.contains(.navigation) {
                Card {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\((counts[.chats] ?? 0) + (counts[.agents] ?? 0))").font(.title2.bold())
                        Text("chats and Code launches").foregroundStyle(.secondary)
                    }
                    chart(period)
                }
            }
            VStack(spacing: 10) {
                if service.options.categories.contains(.navigation) {
                    metric("Harness chats", counts[.chats] ?? 0)
                    metric("Code launches", counts[.agents] ?? 0)
                    metric("New worktrees", counts[.worktrees] ?? 0)
                    metric("Workspace switches", counts[.workspaceSwitches] ?? 0)
                    metric("Mode switches", counts[.modeSwitches] ?? 0)
                    metric("Chat handoffs to Code", counts[.handoffs] ?? 0)
                }
                if service.options.categories.contains(.models) {
                    metric("Claude chats", counts[.claudeChats] ?? 0)
                    metric("Codex chats", counts[.codexChats] ?? 0)
                    metric("Local chats", counts[.localChats] ?? 0)
                    metric("Model changes", counts[.modelChanges] ?? 0)
                    metric("Effort changes", counts[.effortChanges] ?? 0)
                }
                if service.options.categories.contains(.waits) {
                    metric("Time waiting for approvals", duration(counts[.waitSeconds] ?? 0))
                    metric("Approval decisions", counts[.approvals] ?? 0)
                    metric("Denied requests", counts[.denials] ?? 0)
                    if let n = counts[.approvals], n > 0 {
                        metric("Average approval wait", duration((counts[.waitSeconds] ?? 0) / n))
                    }
                    metric("Chat turns", counts[.turns] ?? 0)
                    if let n = counts[.timedTurns], n > 0 {
                        metric("Average turn", duration((counts[.turnSeconds] ?? 0) / n))
                    }
                    metric("Interruptions", counts[.interrupted] ?? 0)
                    metric("Errors", counts[.errors] ?? 0)
                }
                if service.options.categories.contains(.tools) {
                    metric("Commands", counts[.commands] ?? 0)
                    metric("Edits", counts[.edits] ?? 0)
                    metric("Reads and searches", counts[.reads] ?? 0)
                    metric("Other tools", counts[.otherTools] ?? 0)
                    metric("Tool failures", counts[.failedTools] ?? 0)
                    metric("Immediate retries", counts[.retries] ?? 0)
                }
                if let n = counts[.outputTokens] { metric("Reported output tokens", n.formatted()) }
                if let n = counts[.costMicros] { metric("Estimated Claude cost", (Double(n) / 1e6).formatted(.currency(code: "USD"))) }
            }
        }
    }

    private func metric(_ label: String, _ value: Any) -> some View {
        Group {
            HStack {
                Text(label).foregroundStyle(.secondary)
                Spacer()
                Text(String(describing: value)).monospacedDigit()
            }
            Divider().opacity(0.55)
        }
    }

    private func duration(_ seconds: Int) -> String {
        seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }

    private func chart(_ days: Int) -> some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let dates = (1 - days...0).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
        let daily = dates.map { date -> Int in
            let counts = service.days.first { $0.id == date }?.counts ?? [:]
            return (counts[.agents] ?? 0) + (counts[.chats] ?? 0)
        }
        let peak = CGFloat(max(daily.max() ?? 0, 1))
        return HStack(alignment: .bottom, spacing: days == 7 ? 12 : 3) {
            ForEach(dates.indices, id: \.self) { i in
                let description = "\(dates[i].formatted(date: .abbreviated, time: .omitted)), \(daily[i]) starts"
                VStack {
                    RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.7))
                        .frame(height: max(1, CGFloat(daily[i]) * 75 / peak))
                    if days == 7 {
                        Text(dates[i].formatted(.dateTime.weekday(.abbreviated))).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity).help(description).accessibilityElement().accessibilityLabel(description)
            }
        }
    }
}
