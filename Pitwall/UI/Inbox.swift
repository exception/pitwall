import SwiftUI
import AppKit

/// Everything that needs the user, across all boards (⌘I).
struct InboxView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var approvals = ApprovalCenter.shared
    @ObservedObject var chats = HarnessSessions.shared
    private var selection: String? { model.inboxSelection }

    enum ItemKind {
        case approval(ApprovalCenter.Pending)
        /// A harness chat's tool approval.
        case chatAsk(HarnessSession, PermissionAsk)
        case waiting, done, error
    }
    /// Where an item lives: a tile on the canvas or a harness chat.
    enum Target { case tile(String), chat(board: String, session: String) }
    struct Item: Identifiable {
        let id: String
        let kind: ItemKind
        let title: String
        let since: Date
        let message: String?
        let board: Board
        let target: Target
    }

    static func items(model: AppModel) -> [Item] {
        var out: [Item] = []
        for p in ApprovalCenter.shared.pending {
            if let (b, t) = model.store.findTile(p.tileID) { out.append(tileItem("a-" + p.id, .approval(p), t, b)) }
        }
        let pendingTiles = Set(ApprovalCenter.shared.pending.map(\.tileID))
        for b in model.store.boards {
            for t in b.tiles where t.kind != .subagent && !pendingTiles.contains(t.id) {
                switch t.state {
                case .waiting: out.append(tileItem("w-" + t.id, .waiting, t, b))
                case .error: out.append(tileItem("e-" + t.id, .error, t, b))
                case .done: out.append(tileItem("d-" + t.id, .done, t, b))
                default: break
                }
            }
            out += chatItems(b, model: model)
        }
        // Approvals first, then questions, errors, finished; stable within each.
        func rank(_ k: ItemKind) -> Int {
            switch k { case .approval, .chatAsk: 0; case .waiting: 1; case .error: 2; case .done: 3 }
        }
        return out.enumerated().sorted { (rank($0.element.kind), $0.offset) < (rank($1.element.kind), $1.offset) }.map(\.element)
    }

    private static func tileItem(_ id: String, _ k: ItemKind, _ t: Tile, _ b: Board) -> Item {
        Item(id: id, kind: k, title: t.displayName, since: t.stateSince, message: t.statusMessage, board: b, target: .tile(t.id))
    }

    private static func chatItems(_ b: Board, model: AppModel) -> [Item] {
        guard let h = b.harness else { return [] }
        var out: [Item] = []
        // The chat on screen doesn't need a reminder.
        let open = Windows.shared.isShown(b.id) && b.currentMode == .harness && NSApp.isActive
            ? h.selectedSessionID : nil
        for r in h.activeSessions {
            let agent = h.agent(r.agentID)?.name
            let title = agent.map { "\($0)  \(r.displayTitle)" } ?? r.displayTitle
            let target = Target.chat(board: b.id, session: r.id)
            let live = HarnessSessions.shared.existing(r.id)
            let asks = live?.items.compactMap { i -> PermissionAsk? in if case .ask(let a) = i.kind, a.answer == nil { return a }; return nil } ?? []
            if !asks.isEmpty, let live {
                for a in asks {
                    out.append(Item(id: "c-" + r.id + "-" + a.requestID, kind: .chatAsk(live, a), title: title, since: r.lastActiveAt,
                                    message: nil, board: b, target: target))
                }
                continue
            }
            guard !r.isSnoozed, r.id != open else { continue }
            switch r.state {
            case .waiting: out.append(Item(id: "cw-" + r.id, kind: .waiting, title: title, since: r.lastActiveAt, message: r.preview, board: b, target: target))
            case .error: out.append(Item(id: "ce-" + r.id, kind: .error, title: title, since: r.lastActiveAt, message: r.preview, board: b, target: target))
            case .done: out.append(Item(id: "cd-" + r.id, kind: .done, title: title, since: r.lastActiveAt, message: r.preview, board: b, target: target))
            default: break
            }
        }
        return out
    }

    static func go(_ item: Item, model: AppModel) {
        switch item.target {
        case .tile(let id): model.goTo(tileID: id)
        case .chat(let board, let session): model.openChat(board: board, session: session)
        }
    }

    static func markSeen(_ item: Item, model: AppModel) {
        switch item.target {
        case .tile(let id): model.controller?.setState(id, .idle)
        case .chat(let board, let session):
            model.store.update(board) { b in
                guard let i = b.harness?.sessions.firstIndex(where: { $0.id == session }) else { return }
                b.harness!.sessions[i].state = .idle
            }
        }
    }

    var body: some View {
        let list = Self.items(model: model)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Inbox").font(.system(size: 15, weight: .bold))
                if !list.isEmpty {
                    Text("\(list.count)").font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                Spacer()
                Button { model.inboxOpen = false } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close inbox")
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)

            if list.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(Color(ns: Theme.green))
                    Text("Nothing needs you").font(.system(size: 13, weight: .semibold))
                    Text("Approvals, questions and finished agents show up here.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 36)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(list) { item in
                                InboxRow(item: item, selected: selection == item.id, model: model)
                                    .id(item.id)
                                    .onTapGesture { model.inboxSelection = item.id }
                            }
                        }
                        .padding(.horizontal, 10).padding(.bottom, 10)
                    }
                    .onChange(of: selection) { s in if let s { withAnimation { proxy.scrollTo(s) } } }
                }
                Text("↑↓ select · A allow · ⇧A always · D deny · ↩ go to")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
        }
        .frame(width: 380)
        .frame(maxHeight: 560)
        .pitwallGlass(cornerRadius: 20)
        .onAppear { if model.inboxSelection == nil { model.inboxSelection = list.first?.id } }
    }

    /// Keyboard handling for the open Inbox (driven by a window key monitor).
    /// Returns true if the key was used.
    static func handleKey(_ e: NSEvent, model: AppModel) -> Bool {
        let list = items(model: model)
        let ids = list.map(\.id)
        // Nothing (or something stale) selected: act on the top item.
        if model.inboxSelection.flatMap({ ids.firstIndex(of: $0) }) == nil { model.inboxSelection = ids.first }
        let i = model.inboxSelection.flatMap { ids.firstIndex(of: $0) } ?? -1
        switch e.keyCode {
        case 125: model.inboxSelection = ids.isEmpty ? nil : ids[min(i + 1, ids.count - 1)]; return true   // ↓
        case 126: model.inboxSelection = ids.isEmpty ? nil : ids[max(i - 1, 0)]; return true               // ↑
        case 36: if let it = list.first(where: { $0.id == model.inboxSelection }) { go(it, model: model) }; return true // ↩
        case 53: model.inboxOpen = false; return true                                                      // esc
        default: break
        }
        guard e.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let c = e.charactersIgnoringModifiers?.lowercased(), c == "a" || c == "d",
              let it = list.first(where: { $0.id == model.inboxSelection }) else { return false }
        let shift = e.modifierFlags.contains(.shift)
        let next = list.firstIndex { $0.id == it.id }.flatMap { list.indices.contains($0 + 1) ? list[$0 + 1].id : nil }
        switch it.kind {
        case .approval(let p):
            if c == "d" { ApprovalCenter.shared.decide(p.id, .deny) }
            else if shift && p.canAlwaysAllow { ApprovalCenter.shared.decide(p.id, .allowAlways) }
            else { ApprovalCenter.shared.decide(p.id, .allow) }
        case .chatAsk(let s, let a):
            // A question needs its choices; A/D don't make sense for it.
            if a.isQuestion { return false }
            s.answer(a.requestID, c == "d" ? .deny : shift && a.canAlways ? .allowAlways : .allow)
        default:
            return false
        }
        model.inboxSelection = next
        return true
    }
}

private struct InboxRow: View {
    let item: InboxView.Item
    let selected: Bool
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(item.since.elapsedShort).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 3).fill(Color(ns: Theme.boardColors[item.board.colorIndex % Theme.boardColors.count])).frame(width: 8, height: 8)
                Text(item.board.name).font(.system(size: 11)).foregroundStyle(.secondary)
                Text("· " + label).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            switch item.kind {
            case .approval(let p):
                Text(p.summary)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(4)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                if let d = p.detail { Text(d).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
                HStack(spacing: 6) {
                    Button("Go to") { InboxView.go(item, model: model) }.buttonStyle(.action(.secondary))
                    Spacer(minLength: 0)
                    Button("Deny") { ApprovalCenter.shared.decide(p.id, .deny) }.buttonStyle(.action(.destructive))
                    if p.canAlwaysAllow {
                        Button("Always allow") { ApprovalCenter.shared.decide(p.id, .allowAlways) }.buttonStyle(.action(.secondary))
                    }
                    Button("Allow") { ApprovalCenter.shared.decide(p.id, .allow) }.buttonStyle(.action(.primary))
                }
            case .chatAsk(_, let a) where a.isQuestion:
                Text(a.summary).font(.system(size: 12)).lineLimit(3)
                if let opts = a.questions?.first?.options, !opts.isEmpty {
                    Text(opts.map(\.label).joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button("Answer") { InboxView.go(item, model: model) }.buttonStyle(.action(.primary))
                }
            case .chatAsk(let s, let a):
                Text(a.summary)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(4)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                if let d = a.detail, d != a.summary { Text(d).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
                HStack(spacing: 6) {
                    Button("Go to") { InboxView.go(item, model: model) }.buttonStyle(.action(.secondary))
                    Spacer(minLength: 0)
                    Button("Deny") { s.answer(a.requestID, .deny) }.buttonStyle(.action(.destructive))
                    if a.canAlways {
                        Button("Always allow") { s.answer(a.requestID, .allowAlways) }.buttonStyle(.action(.secondary))
                    }
                    Button("Allow") { s.answer(a.requestID, .allow) }.buttonStyle(.action(.primary))
                }
            default:
                if let m = item.message, !m.isEmpty {
                    Text(m).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    if case .done = item.kind {
                        Button("Mark seen") { InboxView.markSeen(item, model: model) }.buttonStyle(.action(.secondary))
                    }
                    Button("Go to") { InboxView.go(item, model: model) }.buttonStyle(.action(.primary))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(selected ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(selected ? Color(ns: Theme.amber).opacity(0.6) : Color.primary.opacity(0.06)))
        .contentShape(Rectangle())
    }

    private var color: Color {
        switch item.kind {
        case .approval, .chatAsk, .waiting: return Color(ns: Theme.amber)
        case .done: return Color(ns: Theme.blue)
        case .error: return Color(ns: Theme.red)
        }
    }

    private var label: String {
        switch item.kind {
        case .approval(let p): return "Wants to use \(p.tool)"
        case .chatAsk(_, let a): return a.isQuestion ? "Has a question" : "Wants to use \(a.tool)"
        case .waiting: return "Needs you"
        case .done: return "Finished"
        case .error: return "Error"
        }
    }
}

/// A tile's timeline: prompts, tool calls, approvals, messages.
struct TimelineView_: View {
    let tileID: String
    var height: CGFloat = 420
    @ObservedObject var timelines = Timelines.shared

    var body: some View {
        let events = (timelines.events[tileID] ?? []).reversed()
        VStack(alignment: .leading, spacing: 0) {
            Text("Timeline").font(.system(size: 13, weight: .semibold)).padding(.bottom, 8)
            if events.isEmpty {
                Text("Nothing yet. Prompts, tool calls and approvals appear here.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(events)) { e in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(spacing: 0) {
                                Image(systemName: icon(e.kind)).font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(tint(e.kind))
                                    .frame(width: 20, height: 20)
                                    .background(Circle().fill(tint(e.kind).opacity(0.15)))
                                Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1).frame(maxHeight: .infinity)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(e.text).font(.system(size: 12, design: e.kind == .tool || e.kind == .permission ? .monospaced : .default))
                                    .lineLimit(4)
                                Text(e.at.formatted(date: .omitted, time: .shortened))
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            .padding(.bottom, 10)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 380, height: height)
        .onAppear { timelines.load(tileID) }
    }

    private func icon(_ k: TimelineEvent.Kind) -> String {
        switch k {
        case .prompt: return "text.bubble"
        case .tool: return "wrench.and.screwdriver"
        case .permission: return "hand.raised"
        case .approved: return "checkmark"
        case .denied: return "xmark"
        case .notification: return "bell"
        case .message: return "arrow.left.arrow.right"
        case .done: return "flag.checkered"
        case .error: return "exclamationmark.triangle"
        case .subagent: return "person.2"
        }
    }

    private func tint(_ k: TimelineEvent.Kind) -> Color {
        switch k {
        case .permission, .notification: return Color(ns: Theme.amber)
        case .approved, .done: return Color(ns: Theme.green)
        case .denied, .error: return Color(ns: Theme.red)
        case .message, .subagent: return Color(ns: Theme.blue)
        default: return .secondary
        }
    }
}
