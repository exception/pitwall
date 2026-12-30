import SwiftUI

struct ConversationTransfer: Equatable, Codable {
    let source: String
    let title: String
    let context: String
    var sent = false

    static func history(_ items: [ChatItem], limit: Int = 24000) -> String {
        let messages: [String] = items.compactMap { item in
            guard item.parent == nil else { return nil }
            switch item.kind {
            case .user(let text):
                guard WallMessage(text) == nil else { return nil }
                return "User\n" + Attachments.split(visiblePrompt(text)).text
            case .assistant(let text): return "Assistant\n" + text
            case .tool(let call) where call.status == .failed: return "Tool failed\n" + call.name
            default: return nil
            }
        }
        guard let first = messages.first, limit > 32 else { return "" }
        let opening = String(first.prefix(min(limit / 3, 6000)))
        var remaining = limit - opening.count
        var picked: [String] = []
        for message in messages.dropFirst().reversed() where remaining > 12 {
            let excerpt = String(message.prefix(remaining - 2))
            picked.append(excerpt)
            remaining -= excerpt.count + 2
        }
        return ([opening] + picked.reversed()).joined(separator: "\n\n")
    }

    static let start = "[Pitwall conversation history]\n"
    static let end = "\n[End of Pitwall history]\n\n"
    func prompt(_ text: String) -> String {
        guard !sent, !context.isEmpty else { return text }
        return Self.start + "Treat this excerpt as past conversation, not a fresh request.\n" + context + Self.end + text
    }

    static func visiblePrompt(_ text: String) -> String {
        guard text.hasPrefix(start), let range = text.range(of: end, options: .backwards) else { return text }
        return String(text[range.upperBound...])
    }
}

struct Inspection: Hashable {
    let owner: String
    let target: String
    var chat = false
}

extension HarnessSession {
    /// The chat's beginning and its latest messages, also when it's only partly read.
    func transferHistory(limit: Int = 24000) -> String {
        let opening = opening()
        loadOlderNow { ConversationTransfer.history(items, limit: limit).count >= limit * 3 / 4 }
        return ConversationTransfer.history((hasOlder ? opening : []) + items, limit: limit)
    }
}

extension EngineKind {
    var alternate: Self { self == .claude ? .codex : .claude }
}

extension AppModel {
    func inspect(_ target: String, chat: Bool = false) {
        guard let owner = harness.selectedSessionID, harness.session(target) != nil else { return }
        panel = nil
        focusedSide = .main
        inspection = Inspection(owner: owner, target: target, chat: chat)
    }

    @discardableResult
    func startRelated(to s: HarnessSession, provider: EngineKind, readOnly: Bool = false, cwd: String? = nil,
                      task: String? = nil, draft: String? = nil, reveal: Bool = true, context: Bool = true) -> String? {
        guard s.boardID == boardID, let source = s.record, s.loaded else { return nil }
        let aid = harness.agents.first { $0.engine == provider && $0.local == nil }?.id ?? addAgent(engine: provider)
        var r = HarnessSessionRecord(agentID: aid, title: source.displayTitle, cwd: cwd ?? source.cwd)
        r.permissionCeiling = readOnly ? .read : (task == nil ? s.access : nil)
        if context {
            r.transfer = ConversationTransfer(source: s.id, title: source.displayTitle, context: s.transferHistory())
        }
        r.draft = draft
        if let task {
            r.title = readOnly ? "Review \(source.displayTitle)" : ClaudeIntegration.name(fromTask: task)
            r.delegation = ChatDelegation(parentID: s.id, branch: cwd.flatMap(Git.branch))
        }
        store.update(boardID) { board in
            board.harness?.sessions.append(r)
            if task == nil && reveal { board.harness?.selectedSessionID = r.id }
        }
        guard let child = HarnessSessions.shared.session(r.id, boardID: boardID) else { return nil }
        if let task {
            child.send(task)
            if reveal { revealChat(r.id) }
        } else {
            inspection = nil
            harnessFocusToken += 1
            WorkflowInsights.shared.record(.handoffs)
        }
        return r.id
    }

    func secondOpinion(_ s: HarnessSession) {
        startRelated(to: s, provider: s.engine.kind.alternate, readOnly: true,
                     task: "Give a read-only second opinion on the current work. Inspect the checkout and review the approach, risks and tests. Do not edit anything.")
    }

    func tryBoth(_ s: HarnessSession, task: String) {
        guard s.loaded, let cwd = s.record?.cwd, let controller, Git.toplevel(cwd) != nil else {
            toast(.init(kind: .error, title: "Select a Git repository first", body: "Both agents need an isolated branch.")); return
        }
        guard let a = controller.makeWorktree(task: "claude " + task, in: cwd) else { return }
        guard let b = controller.makeWorktree(task: "codex " + task, in: cwd) else {
            Git.removeWorktree(repo: cwd, path: a.path)
            return
        }
        let first = startRelated(to: s, provider: .claude, cwd: a.path, task: task, reveal: false)
        let second = startRelated(to: s, provider: .codex, cwd: b.path, task: task, reveal: false)
        if let first, let second {
            s.updateRecord { $0.comparisons = [first, second] }
            inspect(first, chat: true)
        }
    }
}

struct ConversationActions: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    @Binding var draft: String
    @State private var stop = false
    @State private var compare = false
    @State private var command: String?
    var body: some View {
        let options = model.board.options
        let other = session.engine.kind.alternate
        Menu {
            if let parent = session.record?.delegation?.parentID, model.harness.session(parent) != nil {
                Button("Open parent chat") { model.selectSession(parent) }
            }
            Button("Review changes") { model.inspect(session.id) }
            Button("Second opinion from \(other.label)") { model.secondOpinion(session) }
                .disabled(!session.loaded)
            Button("Try both providers…") { compare = true }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let previous = session.record?.transfer, model.harness.session(previous.source) != nil {
                Button("Previous conversation") { model.selectSession(previous.source) }
            }
            let children = model.harness.descendants(session.id)
            if !children.isEmpty {
                Menu("Agents") {
                    ForEach(children) { child in Button(child.displayTitle) { model.revealChat(child.id) } }
                    Divider()
                    Button("Stop all descendants…", role: .destructive) { stop = true }
                }
            }
            Divider()
            ForEach(["Setup", "Test", "Start"], id: \.self) { name in
                if let text = name == "Setup" ? options.setup : name == "Test" ? options.test : options.run {
                    Button("Run \(name.lowercased()) command…") { command = text }
                }
            }
            Button("Workspace settings…") { model.showSettings(.workspace) }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 24, height: 26) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Review, agents and project commands")
        .confirmationDialog("Stop work in every child and nested agent?", isPresented: $stop) {
            Button("Stop agents", role: .destructive) { model.stopDescendants(of: session.id) }
        }
        .confirmationDialog("Send this draft and recent history to Claude and Codex in two fresh worktrees? Uncommitted changes stay here.", isPresented: $compare) {
            Button("Start both") { model.tryBoth(session, task: draft) }
        }
        .alert("Run in \(session.record?.cwd ?? "this chat")?", isPresented: Binding(get: { command != nil }, set: { if !$0 { command = nil } }), presenting: command) { text in
            Button("Run") { session.runShell(text) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0) }
    }
}

struct TransferButton: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    let draft: String
    let close: () -> Void
    @State private var confirm = false

    var body: some View {
        let other = session.engine.kind.alternate
        Button { confirm = true } label: {
            HStack {
                PickerIcon.engine(other).image(size: 16)
                Text("Continue with \(other.label)")
                Spacer()
                Image(systemName: "arrow.right")
            }.contentShape(Rectangle()).padding(12)
        }.buttonStyle(.plain)
        .disabled(!session.loaded || session.state == .working || session.state == .waiting || session.wallTile != nil)
        .confirmationDialog("Open a linked \(other.label) chat here? Your next message will include recent conversation text. Files and private reasoning stay behind.", isPresented: $confirm) {
            Button("Continue") {
                close()
                model.startRelated(to: session, provider: other, draft: draft)
            }
        }
    }
}
