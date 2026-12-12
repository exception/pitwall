import SwiftUI

/// A message a wall tile sent a harness chat, as Pitwall typed it:
/// `[Pitwall message from "Name" (tile t-…)…] text`.
struct WallMessage {
    var from: String
    var tileID: String
    var text: String

    init?(_ raw: String) {
        guard raw.hasPrefix("[Pitwall message from \""),
              let m = raw.range(of: #"^\[Pitwall message from "(.*?)" \(tile (t-[0-9a-z]+)\)[^\]]*\] ?"#, options: .regularExpression)
        else { return nil }
        let head = String(raw[m])
        guard let q1 = head.range(of: "\""), let q2 = head.range(of: "\" (tile ", range: q1.upperBound..<head.endIndex),
              let t = head.range(of: "t-[0-9a-z]+", options: .regularExpression, range: q2.upperBound..<head.endIndex) else { return nil }
        from = String(head[q1.upperBound..<q2.lowerBound])
        tileID = String(head[t])
        text = String(raw[m.upperBound...])
    }

    /// What the card shows: a report's result without the line the model needs
    /// ("Wall agent "X" (tile …) finished its turn."), which the header says.
    var shown: String {
        guard text.hasPrefix("Wall agent \"") else { return text }
        if let r = text.range(of: " Its result:\n\n") {
            let note = text[..<r.lowerBound].range(of: " Its work is on branch ").map { String(text[$0.lowerBound..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
            return String(text[r.upperBound...]) + (note.map { "\n\n" + $0 } ?? "")
        }
        return text
    }

    var failed: Bool { text.hasPrefix("Wall agent \"") && text.contains(") stopped with an error.") }
}

/// A wall agent's report in the chat: who it's from, what it said, a way to it.
struct WallMessageCard: View {
    let message: WallMessage
    @State private var open = false

    var body: some View {
        let tile = Store.shared.findTile(message.tileID)?.tile
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.on.rectangle.angled").font(.system(size: 12)).foregroundStyle(.secondary)
                Text(message.failed ? "Wall agent failed" : "From the wall").font(.system(size: 12, weight: .semibold))
                Text(message.from).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                if let s = tile?.state { WorkDot(state: s) }
                Spacer(minLength: 0)
                if tile != nil {
                    Button("Show on wall") { AppModel.current?.showOnWall(message.tileID) }.buttonStyle(.action(.secondary))
                }
            }
            Text(message.shown).font(.system(size: 13)).foregroundStyle(.primary.opacity(0.85))
                .lineLimit(open ? nil : 6).textSelection(.enabled)
            if message.shown.count > 400 || message.shown.filter({ $0 == "\n" }).count > 5 {
                Button(open ? "Less" : "More") { withAnimation(Motion.when(Motion.ease(0.22))) { open.toggle() } }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.blue))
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

/// The tiles a chat started (wall agents, waits, previews), for the loadout panel.
struct WorkList: View {
    let chatID: String
    @ObservedObject var model: AppModel

    var body: some View {
        let tiles = model.store.delegated(by: chatID)
        VStack(alignment: .leading, spacing: 6) {
            if tiles.isEmpty {
                Text("Nothing on the wall yet. Ask this agent to hand work off and it starts wall agents with start_agent; their results come back here.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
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
        return parts.joined(separator: " · ")
    }
}
