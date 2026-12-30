import SwiftUI

/// A message from a tile or another Harness chat, as Pitwall sent it.
struct WallMessage {
    var from: String
    var sourceID: String
    var text: String
    var isChat: Bool { sourceID.hasPrefix("h-") }

    init?(_ raw: String) {
        guard let match = raw.firstMatch(of: #/^\[Pitwall message from "(.*?)" \((?:tile|chat) ([th]-[0-9a-z]+)\)[^\]]*\] ?/#)
        else { return nil }
        from = String(match.1)
        sourceID = String(match.2)
        text = String(raw[match.range.upperBound...])
    }

    private var isReport: Bool { text.hasPrefix("Wall agent \"") || text.hasPrefix("Harness agent \"") }

    /// What the card shows: a report's result without the line the model needs
    /// ("Wall agent "X" (tile …) finished its turn."), which the header says.
    var shown: String {
        guard isReport else { return text }
        if let r = text.range(of: " Its result:\n\n") {
            let note = text[..<r.lowerBound].range(of: " Its work is on branch ").map { String(text[$0.lowerBound..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
            return String(text[r.upperBound...]) + (note.map { "\n\n" + $0 } ?? "")
        }
        return text
    }

    var failed: Bool { isReport && text.contains(") stopped with an error.") }
    var stopped: Bool { isReport && text.contains(") was stopped before it finished.") }
}

/// An agent report with a shortcut to the original conversation or tile.
struct WallMessageCard: View {
    let message: WallMessage
    @State private var open = false
    @State private var stats: (Int, Int)?

    var body: some View {
        let tile = Store.shared.findTile(message.sourceID)?.tile
        let chat = Store.shared.findChat(message.sourceID)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let agent = chat?.agent {
                    PickerIcon.engine(agent.engine).image(size: 15)
                } else {
                    Image(systemName: message.isChat ? "bubble.left" : "rectangle.on.rectangle.angled")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Text(message.failed ? "Agent failed" : message.stopped ? "Agent stopped" : chat?.agent?.name ?? (message.isChat ? "From chat" : "From the wall"))
                    .font(.system(size: 12, weight: .semibold))
                Text(chat?.chat.displayTitle ?? message.from)
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                if let s = tile?.state ?? chat?.chat.state { WorkDot(state: s) }
                Spacer(minLength: 0)
                if chat == nil && tile != nil {
                    Button("Show on wall") { AppModel.current?.showOnWall(message.sourceID) }.buttonStyle(.action(.secondary))
                }
            }
            Text(message.shown).font(.system(size: 13)).foregroundStyle(.primary.opacity(0.85))
                .lineLimit(open ? nil : 6).textSelection(.enabled)
            if message.shown.count > 400 || message.shown.filter({ $0 == "\n" }).count > 5 {
                Button(open ? "Less" : "More") { withAnimation(Motion.when(Motion.ease(0.22))) { open.toggle() } }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.blue))
            }
            if let chat {
                if let branch = chat.chat.delegation?.branch {
                    HStack {
                        Label(branch, systemImage: "arrow.triangle.branch").lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let stats { DiffCounts(added: stats.0, removed: stats.1).help("Current tracked changes against the default branch") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .task(id: chat.chat.lastActiveAt) {
                        guard let dir = chat.chat.cwd, chat.chat.state != .working else { return }
                        let counts = await Task.detached(priority: .utility) { Git.diffStat(dir) }.value
                        if !Task.isCancelled { stats = counts }
                    }
                }
                HStack {
                    Button("Review changes") { AppModel.current?.inspect(chat.chat.id) }
                    Button("View chat") { AppModel.current?.revealChat(chat.chat.id) }
                }.buttonStyle(.action(.secondary))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// A tile's agent state as a small dot.
struct WorkDot: View {
    let state: AgentState
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
    }
    private var color: Color {
        switch state {
        case .working: Color(ns: Theme.blue)
        case .waiting: .orange
        case .done: .green
        case .error: .red
        default: .secondary.opacity(0.5)
        }
    }
}

/// Delegated chats and wall tools in the loadout panel.
struct WorkList: View {
    let chatID: String
    @ObservedObject var model: AppModel

    var body: some View {
        let tiles = model.store.delegated(by: chatID)
        let children = model.harness.children(of: chatID)
        VStack(alignment: .leading, spacing: 6) {
            if tiles.isEmpty && children.isEmpty {
                Text("Delegated chats and tools opened on the wall will appear here.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(children) { child in
                Button { model.revealChat(child.id) } label: {
                    HStack(spacing: 8) {
                        if let agent = model.harness.agent(child.agentID) { PickerIcon.engine(agent.engine).image(size: 15) }
                        Text(child.displayTitle).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 0)
                        WorkDot(state: child.state)
                    }
                    .padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open chat")
            }
            ForEach(tiles) { t in
                Button { model.showOnWall(t.id) } label: {
                    HStack(alignment: .top, spacing: 8) {
                        WorkDot(state: t.state).padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.displayName).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                            Text(detail(t)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.forward").font(.system(size: 10)).foregroundStyle(.tertiary).padding(.top, 3)
                    }
                    .padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show on wall")
            }
        }
    }

    private func detail(_ t: Tile) -> String {
        var parts: [String] = []
        if let m = t.statusMessage, !m.isEmpty { parts.append(m) }
        else { parts.append(t.state == .working ? "Working" : t.state == .done ? "Done" : t.state == .error ? "Failed" : t.state == .waiting ? "Needs you" : "Idle") }
        if let b = t.branch { parts.append(b) }
        return parts.joined(separator: "  ")
    }
}
