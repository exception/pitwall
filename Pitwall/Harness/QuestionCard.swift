import SwiftUI

/// An agent asking the user to choose (Claude's AskUserQuestion). One
/// single-choice question answers on click; otherwise pick, then Submit.
struct QuestionCard: View {
    let ask: PermissionAsk
    @ObservedObject var session: HarnessSession
    @State private var picks: [String: Set<String>]
    @State private var other: [String: String]
    @FocusState private var otherFocus: String?
    @Environment(\.answerKeys) private var keys

    init(ask: PermissionAsk, session: HarnessSession) {
        self.ask = ask
        self.session = session
        // Half answered in the other pane, or before the chat was put away.
        let started = session.questionDrafts[ask.requestID]
        _picks = State(initialValue: started?.picks ?? [:])
        _other = State(initialValue: started?.other ?? [:])
    }

    private var questions: [AskQuestion] { ask.questions ?? [] }
    private var oneClick: Bool { questions.count == 1 && !(questions.first?.multiSelect ?? true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(Color(ns: open ? Theme.amber : Theme.blue))
                Text(open ? "\(session.agent?.name ?? "The agent") has a question" : "\(session.agent?.name ?? "The agent") asked")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if ask.answer == .deny || ask.answer == .expired {
                    Text(ask.answer == .expired ? "Expired" : "Skipped").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                }
            }
            ForEach(questions) { q in
                if open { questionView(q) } else { answeredView(q) }
            }
            if open {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button("Skip") { session.answer(ask.requestID, .deny) }
                        .buttonStyle(.action(.destructive))
                        .help("Answer nothing; the agent carries on without it")
                    if !oneClick || hasOther {
                        Button("Submit", action: submit)
                            .buttonStyle(.action(.primary, hint: keys ? "⌘⏎" : nil))
                            .disabled(!complete)
                            .keyboardShortcut(keys ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(ns: open ? Theme.dynamic(light: Theme.hex(0xFFF4DE), dark: Theme.hex(0x2B2314)) : Theme.tile)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color(ns: Theme.amber).opacity(open ? 0.5 : 0.12)))
        .needsHalo(open, cornerRadius: 14)
        .animation(Motion.when(Motion.ease(0.22)), value: ask.answer)
        .onChange(of: picks) { _, _ in keep() }
        .onChange(of: other) { _, _ in keep() }
    }

    private var open: Bool { ask.answer == nil }

    private func keep() { session.questionDrafts[ask.requestID] = open ? .init(picks: picks, other: other) : nil }

    // MARK: Asking

    @ViewBuilder private func questionView(_ q: AskQuestion) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !q.header.isEmpty {
                Text(q.header.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
            }
            Text(q.text).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            if q.multiSelect { Text("Pick any").font(.system(size: 11)).foregroundStyle(.secondary) }
            VStack(spacing: 2) {
                ForEach(Array(q.options.enumerated()), id: \.element.id) { i, o in optionRow(q, o, index: i) }
                if q.allowsOther { otherRow(q) }
            }
        }
    }

    private func optionRow(_ q: AskQuestion, _ o: EngineOption, index: Int) -> some View {
        let on = picks[q.id]?.contains(o.id) == true
        return Button { toggle(q, o.id) } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: q.multiSelect ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                    .font(.system(size: 14)).foregroundStyle(on ? Color(ns: Theme.blue) : .secondary).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(o.label).font(.system(size: 13, weight: .medium))
                    if !o.detail.isEmpty {
                        Text(o.detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(HoverFill(selected: on))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(o.detail.isEmpty ? o.label : "\(o.label). \(o.detail)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func otherRow(_ q: AskQuestion) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 14)
            TextField("Something else…", text: Binding(get: { other[q.id] ?? "" }, set: { other[q.id] = $0 }))
                .textFieldStyle(.plain).font(.system(size: 13))
                .focused($otherFocus, equals: q.id)
                .onSubmit { if complete { submit() } }
        }
        .padding(.horizontal, 10).frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(otherFocus == q.id ? 0.08 : 0.04)))
    }

    private func toggle(_ q: AskQuestion, _ id: String) {
        var set = picks[q.id] ?? []
        if q.multiSelect {
            if set.contains(id) { set.remove(id) } else { set.insert(id) }
        } else {
            set = [id]
            other[q.id] = nil
        }
        picks[q.id] = set
        if oneClick { submit() }
    }

    private var hasOther: Bool { other.values.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }

    private func answer(for q: AskQuestion) -> [String] {
        let typed = (other[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = q.options.map(\.id).filter { picks[q.id]?.contains($0) == true }
        if !typed.isEmpty { return q.multiSelect ? chosen + [typed] : [typed] }
        return chosen
    }

    private var complete: Bool { questions.allSatisfy { !answer(for: $0).isEmpty } }

    private func submit() {
        guard complete else { return }
        var out: [String: [String]] = [:]
        for q in questions { out[q.id] = answer(for: q) }
        session.answerQuestions(ask.requestID, out)
    }

    // MARK: Answered

    private func answeredView(_ q: AskQuestion) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(q.text).font(.system(size: 12)).foregroundStyle(.secondary)
            if let a = ask.answers?[q.id], !a.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.turn.down.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                    Text(a.joined(separator: ", ")).font(.system(size: 13, weight: .semibold))
                }
            }
        }
    }
}
