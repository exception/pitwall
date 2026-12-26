import AppKit

/// Message actions: copy, fork the conversation from a point, and retry a turn
/// with another model (a fork through the turn before, then the same prompt).
extension HarnessSession {
    /// The chat's turns as item index ranges, each ending at its turn-end rule
    /// (the last one may still be open).
    private var turnEnds: [Int] {
        items.indices.filter { if case .turnEnd = items[$0].kind { return true } else { return false } }
    }

    /// Where an engine can cut the conversation right after the turn that
    /// ends at `end`: Claude, its last assistant message; Codex, the turn id.
    private func cut(atTurnEnd end: Int) -> String? {
        switch engine.kind {
        case .codex:
            let id = items[end].id
            return id.hasPrefix("end-") ? String(id.dropFirst(4)) : nil
        case .claude:
            for i in stride(from: end, through: 0, by: -1) where items[i].parent == nil {
                switch items[i].kind {
                case .assistant, .thinking:
                    // Claude items are "<message uuid>-<block>".
                    let id = items[i].id
                    if let dash = id.lastIndex(of: "-"), id.distance(from: id.startIndex, to: dash) == 36 { return String(id[..<dash]) }
                case .user: return nil
                default: continue
                }
            }
            return nil
        }
    }

    /// A fork point through the turn that contains item `index`, or nil when
    /// that can't be cut (an unfinished turn).
    private func forkPoint(throughTurnOf index: Int) -> ForkPoint? {
        guard let eid = record?.engineSessionID else { return nil }
        let ends = turnEnds
        guard let end = ends.first(where: { $0 >= index }) else { return nil }
        // The last finished turn needs no cut.
        let isLast = end == ends.last && state != .working && state != .waiting
        let c = isLast ? nil : cut(atTurnEnd: end)
        if !isLast && c == nil { return nil }
        return ForkPoint(sessionID: id, engineSessionID: eid, cut: c, title: record?.displayTitle, throughItem: items[end].id)
    }

    func canFork(at itemID: String) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == itemID }) else { return false }
        return forkPoint(throughTurnOf: i) != nil
    }

    /// A new chat with this conversation through the turn holding `itemID`.
    @discardableResult
    func fork(at itemID: String) -> String? {
        guard let i = items.firstIndex(where: { $0.id == itemID }), let f = forkPoint(throughTurnOf: i) else { return nil }
        return newChat(forkedFrom: f, note: "Forked from “\(record?.displayTitle ?? "a chat")”")
    }

    /// The prompt that started the turn holding item `index`, and the fork
    /// point just before it (nil: it was the first turn).
    private func turnStart(of index: Int) -> (prompt: String, before: ForkPoint?)? {
        guard let u = items[...index].lastIndex(where: { if case .user(let t) = $0.kind { return WallMessage(t) == nil } else { return false } }),
              case .user(let prompt) = items[u].kind else { return nil }
        guard let prevEnd = turnEnds.last(where: { $0 < u }) else { return (prompt, nil) }
        guard let eid = record?.engineSessionID, let c = cut(atTurnEnd: prevEnd) else { return nil }
        return (prompt, ForkPoint(sessionID: id, engineSessionID: eid, cut: c, title: record?.displayTitle, throughItem: items[prevEnd].id))
    }

    func canRetry(at itemID: String) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == itemID }) else { return false }
        return turnStart(of: i) != nil
    }

    /// Runs that turn again in a new chat, with `model` (nil: the same one).
    @discardableResult
    func retry(at itemID: String, model: String?) -> String? {
        // The turn before the first one shown is where this one branches off.
        loadOlderNow { items.firstIndex { $0.id == itemID }.flatMap { turnStart(of: $0) }?.before != nil }
        guard let i = items.firstIndex(where: { $0.id == itemID }), let t = turnStart(of: i) else { return nil }
        let label = model.flatMap { m in engine.models.first { $0.id == m }?.label ?? m } ?? chosenModel ?? "the same model"
        let note = "Retry of “\(record?.displayTitle ?? "a chat")” with \(label)"
        guard let nid = newChat(forkedFrom: t.before, note: note, model: model ?? chosenModel) else { return nil }
        HarnessSessions.shared.existing(nid)?.send(t.prompt)
        return nid
    }

    /// Adds the new chat next to this one and opens it.
    private func newChat(forkedFrom f: ForkPoint?, note: String, model: String? = nil) -> String? {
        guard let rec = record else { return nil }
        var r = HarnessSessionRecord(agentID: rec.agentID, cwd: rec.cwd)
        r.forkedFrom = f
        r.title = (rec.displayTitle) + (f == nil ? " (retry)" : " (fork)")
        r.loadout = rec.loadout
        r.model = model ?? rec.model
        r.effort = rec.effort
        r.permissionMode = rec.permissionMode
        r.permissionCeiling = permissionCeiling
        Store.shared.update(boardID) { b in
            b.harness?.sessions.append(r)
            b.harness?.selectedSessionID = r.id
        }
        guard let s = HarnessSessions.shared.session(r.id, boardID: boardID) else { return nil }
        if f == nil { s.append(ChatItem(id: "fork-note", kind: .divider(note))) }
        Windows.shared.showing(boardID)?.model.selectSession(r.id)
        return r.id
    }

    /// A forked chat starts with the source's messages (when that chat is
    /// loaded), then a divider.
    func showForkHistory(_ f: ForkPoint) {
        guard items.isEmpty else { return }
        if let src = HarnessSessions.shared.existing(f.sessionID) {
            let end = f.throughItem.flatMap { t in src.items.firstIndex { $0.id == t } } ?? (src.items.count - 1)
            if end >= 0 {
                func copy(_ item: ChatItem) -> ChatItem {
                    var c = item
                    if case .ask(var a) = c.kind, a.answer == nil { a.answer = .expired; c.kind = .ask(a) }
                    return c
                }
                let first = src.items[0].id
                src.items[...end].forEach { append(copy($0)) }
                // The source may only have its last turns read; the rest follows.
                if src.hasOlder {
                    src.loadOlder(all: true) { [weak self, weak src] in
                        guard let self, let src, let n = src.position(of: first) else { return }
                        self.prepend(src.items[..<n].map(copy))
                    }
                }
            }
        }
        append(ChatItem(id: "fork-note", kind: .divider("Forked from “\(f.title ?? "a chat")” · new messages below")))
    }
}
