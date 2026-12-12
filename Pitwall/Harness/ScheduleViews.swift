import SwiftUI

/// The loadout's Schedules section: this agent's schedules, their next runs
/// and a strip of past runs (green ran, grey missed, red failed).
struct ScheduleList: View {
    @ObservedObject var session: HarnessSession
    @ObservedObject private var scheduler = Scheduler.shared
    @State private var adding = false

    var body: some View {
        let list = scheduler.schedules(agent: session.agent?.id ?? "")
        VStack(alignment: .leading, spacing: 10) {
            if list.isEmpty {
                Text("Nothing scheduled. A schedule sends a prompt on a timetable, into this chat or a fresh one, even while you're away.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(list) { s in ScheduleRow(schedule: s, session: session) }
            Button { adding = true } label: { Label("Add schedule", systemImage: "plus") }
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.blue))
                .popover(isPresented: $adding, arrowEdge: .leading) {
                    ScheduleEditor(session: session) { adding = false }
                }
        }
    }
}

private struct ScheduleRow: View {
    let schedule: Schedule
    @ObservedObject var session: HarnessSession

    var body: some View {
        let s = schedule
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(s.parsed?.words ?? s.cron).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { s.enabled }, set: { v in
                    Scheduler.shared.update(s.id) { $0.enabled = v; if v { $0.lastOccurrence = Date() } }
                })).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            Text(s.prompt).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
            Text(targetLine(s)).font(.system(size: 10.5)).foregroundStyle(.tertiary)
            if s.enabled {
                Text("Next: " + s.nextRuns(3).map(Self.short).joined(separator: " · "))
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
            }
            if !s.runs.isEmpty {
                HStack(spacing: 3) {
                    ForEach(Array(s.runs.suffix(20).enumerated()), id: \.offset) { _, r in
                        Circle().fill(color(r.outcome)).frame(width: 6, height: 6)
                            .help("\(Self.short(r.at)): \(r.outcome.rawValue)" + (r.note.map { " · \($0)" } ?? ""))
                    }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        .contextMenu {
            Button("Run now") { Scheduler.shared.runNow(s.id) }
            Button("Delete", role: .destructive) { Scheduler.shared.remove(s.id) }
        }
    }

    private func targetLine(_ s: Schedule) -> String {
        switch s.target {
        case .session:
            let mine = s.sessionID == session.id
            return mine ? "Into this chat" : "Into “\(s.sessionID.flatMap { Store.shared.findChat($0)?.chat.displayTitle } ?? "a chat")”"
        case .fresh:
            var t = "A fresh chat each time" + (s.worktree == true ? ", in a new worktree" : "")
            if let r = s.reportTo, let name = Store.shared.board(s.boardID)?.harness?.agent(r)?.name { t += " · reports to \(name)" }
            return t
        }
    }

    private func color(_ o: Schedule.Run.Outcome) -> Color {
        switch o {
        case .ran: .green
        case .failed: .red
        case .running: Color(ns: Theme.blue)
        case .missed, .skipped: .secondary.opacity(0.5)
        }
    }

    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDate(d, inSameDayAs: Date()) ? "jmm" : "EEE jmm")
        return f.string(from: d)
    }
}

/// New schedule: when (plain words or cron), what to send, and where.
struct ScheduleEditor: View {
    @ObservedObject var session: HarnessSession
    let close: () -> Void

    enum Repeat: String, CaseIterable, Identifiable {
        case weekdays, daily, weekends, weekly, hourly, everyHours, everyMinutes, cron
        var id: String { rawValue }
        var label: String {
            switch self {
            case .weekdays: "Every weekday"
            case .daily: "Every day"
            case .weekends: "Weekends"
            case .weekly: "Every week on"
            case .hourly: "Every hour"
            case .everyHours: "Every few hours"
            case .everyMinutes: "Every few minutes"
            case .cron: "Custom (cron)"
            }
        }
    }

    @State private var rep: Repeat = .weekdays
    @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var weekday = 1
    @State private var every = 2
    @State private var cron = "0 9 * * 1-5"
    @State private var prompt = ""
    @State private var target: Schedule.Target = .fresh
    @State private var worktree = false
    @State private var reportTo = ""
    @State private var catchUp = 120

    private var expression: String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
        let (h, m) = (c.hour ?? 9, c.minute ?? 0)
        switch rep {
        case .weekdays: return "\(m) \(h) * * 1-5"
        case .daily: return "\(m) \(h) * * *"
        case .weekends: return "\(m) \(h) * * 0,6"
        case .weekly: return "\(m) \(h) * * \(weekday)"
        case .hourly: return "\(m) * * * *"
        case .everyHours: return "\(m) */\(max(1, min(every, 23))) * * *"
        case .everyMinutes: return "*/\(max(5, min(every, 59))) * * * *"
        case .cron: return cron
        }
    }

    var body: some View {
        let parsed = Cron(expression)
        let agents = Store.shared.board(session.boardID)?.harness?.agents.filter { $0.id != session.agent?.id } ?? []
        VStack(alignment: .leading, spacing: 12) {
            Text("New schedule for \(session.agent?.name ?? "this agent")").font(.system(size: 13, weight: .semibold))
            HStack {
                Picker("", selection: $rep) { ForEach(Repeat.allCases) { Text($0.label).tag($0) } }.labelsHidden().frame(width: 170)
                switch rep {
                case .weekly:
                    Picker("", selection: $weekday) { ForEach(0..<7, id: \.self) { Text(Cron.dayNames[$0]).tag($0) } }.labelsHidden().frame(width: 110)
                    DatePicker("", selection: $time, displayedComponents: .hourAndMinute).labelsHidden()
                case .weekdays, .daily, .weekends:
                    DatePicker("", selection: $time, displayedComponents: .hourAndMinute).labelsHidden()
                case .everyHours, .everyMinutes:
                    Stepper("\(every) \(rep == .everyHours ? "hours" : "min")", value: $every, in: rep == .everyHours ? 1...23 : 5...59)
                case .hourly: EmptyView()
                case .cron:
                    TextField("m h dom mon dow", text: $cron).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                }
            }
            if let parsed {
                Text(parsed.words + " · next " + Schedule(boardID: "", agentID: "", prompt: "", cron: parsed.expression).nextRuns(3).map { Self.short($0) }.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Text("That isn't a valid cron expression (minute hour day month weekday).").font(.system(size: 11)).foregroundStyle(.red)
            }
            Text("Prompt").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            TextField("What should it do each time?", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(3...8).padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            Picker("", selection: $target) {
                Text("A fresh chat each time").tag(Schedule.Target.fresh)
                Text("Into this chat (keeps its context)").tag(Schedule.Target.session)
            }
            .pickerStyle(.radioGroup).labelsHidden()
            if target == .fresh {
                Toggle("Start in a new git worktree", isOn: $worktree).font(.system(size: 12))
                if !agents.isEmpty {
                    Picker("Report to", selection: $reportTo) {
                        Text("Nobody").tag("")
                        ForEach(agents) { Text($0.name).tag($0.id) }
                    }
                    .font(.system(size: 12)).frame(width: 260)
                }
            }
            Stepper("If the Mac was asleep, still run within \(catchUp / 60) h", value: $catchUp, in: 0...720, step: 60).font(.system(size: 12))
            HStack {
                Spacer()
                Button("Cancel", action: close).buttonStyle(.action(.secondary))
                Button("Add schedule") { add() }
                    .buttonStyle(.action(.primary))
                    .disabled(parsed == nil || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    private func add() {
        guard let agent = session.agent else { return }
        var s = Schedule(boardID: session.boardID, agentID: agent.id, prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines), cron: expression)
        s.target = target
        if target == .session { s.sessionID = session.id }
        s.worktree = target == .fresh && worktree ? true : nil
        s.reportTo = target == .fresh && !reportTo.isEmpty ? reportTo : nil
        s.catchUpMinutes = catchUp
        s.lastOccurrence = Date()
        Scheduler.shared.add(s)
        session.noteChange("schedule-\(s.id)", "Scheduled: " + (s.parsed?.words ?? s.cron), afterTurn: false)
        close()
    }

    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE jmm")
        return f.string(from: d)
    }
}
