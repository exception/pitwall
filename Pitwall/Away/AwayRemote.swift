import Foundation

/// Chats from the phone: a list (/chats), a card per chat to change its
/// model, effort and permissions or stop it, and replies that go to the chat.
/// Only the paired owner gets here (the relay checks the sender first).
extension AwayRelay {
    private static func stateWord(_ s: AgentState) -> String {
        switch s {
        case .working: "🟢 Working"
        case .waiting: "🟠 Needs you"
        case .done: "🔵 Finished"
        case .error: "🔴 Error"
        case .idle: "⚪️ Idle"
        }
    }

    private func live(_ sid: String) -> HarnessSession? {
        guard let c = Store.shared.findChat(sid) else { return nil }
        return HarnessSessions.shared.session(sid, boardID: c.board.id)
    }

    // MARK: Messages

    /// "Finished" with the last reply; a reply to it continues the chat.
    func sendChatNotice(_ sid: String) {
        guard let c = Store.shared.findChat(sid) else { return }
        var text = "✓ " + AwayFormat.bold("\(c.agent?.name ?? "Agent") finished") + "\n" + AwayFormat.literal("\(c.board.name) · \(c.chat.displayTitle)")
        if let p = c.chat.preview, !p.isEmpty { text += "\n\n" + AwayFormat.literal(String(p.prefix(600))) }
        text += "\n\n" + AwayFormat.italic("Reply to send \(c.agent?.name ?? "it") a message.")
        let buttons = [[ChannelButton(label: "⚙︎ Chat", data: "c|\(sid)|card")]]
        for ch in readyChannels {
            ch.send(text, buttons: buttons) { [weak self] ref in if let ref { self?.chatRefs[ref] = sid } }
        }
    }

    private func recentChats() -> [(Board, HarnessSessionRecord)] {
        Store.shared.boards.flatMap { b in (b.harness?.activeSessions ?? []).map { (b, $0) } }
            .sorted { ($0.1.state.priority, $1.1.lastActiveAt) < ($1.1.state.priority, $0.1.lastActiveAt) }
            .prefix(8).map { $0 }
    }

    private func listMessage() -> (String, [[ChannelButton]]) {
        let chats = recentChats()
        guard !chats.isEmpty else { return (AwayFormat.italic("No chats yet."), []) }
        let text = AwayFormat.bold("Chats") + "\n" + AwayFormat.italic("Tap one to change its model, effort or permissions.")
        let buttons = chats.map { b, r -> [ChannelButton] in
            let agent = b.harness?.agent(r.agentID)?.name ?? "Agent"
            let dot = Self.stateWord(r.state).prefix(1)
            return [ChannelButton(label: "\(dot) \(agent) · \(r.displayTitle)".prefix(60).description, data: "c|\(r.id)|card")]
        }
        return (text, buttons)
    }

    func sendChatList(via c: AwayChannel) {
        let (text, buttons) = listMessage()
        c.send(text, buttons: buttons) { _ in }
    }

    private func card(_ sid: String) -> (String, [[ChannelButton]])? {
        guard let c = Store.shared.findChat(sid), let s = live(sid) else { return nil }
        let e = s.engine
        let model = e.models.first { $0.id == s.chosenModel }?.label ?? ChatPane.prettyModel(s.model) ?? "Default"
        let effortID = s.chosenEffort ?? e.models.first { $0.id == s.chosenModel }?.defaultEffort
        let effort = e.efforts(for: s.chosenModel).first { $0.id == effortID }?.label ?? "Default"
        let perm = s.chosenPermissionMode ?? e.permissionModes.first?.id ?? "default"
        let permLabel = e.permissionModes.first { $0.id == perm }?.label ?? perm
        var text = AwayFormat.bold("\(c.agent?.name ?? "Agent") · \(c.chat.displayTitle)") + "\n"
            + AwayFormat.literal("\(c.board.name) · \(Self.stateWord(c.chat.state))") + "\n\n"
            + AwayFormat.literal("Model: \(model)\nEffort: \(effort)\nPermissions: \(permLabel)")
        if let cost = s.costUSD, cost >= 0.01 { text += AwayFormat.literal(String(format: "\nCost: $%.2f", cost)) }
        text += "\n\n" + AwayFormat.italic("Reply to this message to send \(c.agent?.name ?? "it") a message.")
        var rows: [[ChannelButton]] = [[
            ChannelButton(label: "Model", data: "c|\(sid)|menu|model"),
            ChannelButton(label: "Effort", data: "c|\(sid)|menu|effort"),
            ChannelButton(label: "Permissions", data: "c|\(sid)|menu|perm"),
        ]]
        var last = [ChannelButton(label: "↻ Refresh", data: "c|\(sid)|card"), ChannelButton(label: "‹ Chats", data: "c|-|list")]
        if s.state == .working || s.state == .waiting { last.insert(ChannelButton(label: "■ Stop", data: "c|\(sid)|stop"), at: 0) }
        rows.append(last)
        return (text, rows)
    }

    private func menu(_ sid: String, _ which: String) -> (String, [[ChannelButton]])? {
        guard let c = Store.shared.findChat(sid), let s = live(sid) else { return nil }
        let e = s.engine
        let options: [(String, String, Bool)]
        let title: String
        switch which {
        case "model":
            title = "Model"
            options = e.models.filter { !$0.isOlder }.map { ($0.id, $0.label, $0.id == s.chosenModel) }
        case "effort":
            title = "Effort"
            let cur = s.chosenEffort ?? e.models.first { $0.id == s.chosenModel }?.defaultEffort
            options = e.efforts(for: s.chosenModel).map { ($0.id, $0.label, $0.id == cur) }
        default:
            title = "Permissions"
            let cur = s.chosenPermissionMode ?? e.permissionModes.first?.id
            options = e.permissionModes.map { ($0.id, $0.label + " · " + $0.detail, $0.id == cur) }
        }
        let text = AwayFormat.bold("\(title) for \(c.agent?.name ?? "Agent") · \(c.chat.displayTitle)")
            + (which == "perm" ? "" : "\n" + AwayFormat.italic("Applies from the next turn."))
        var rows = options.map { id, label, on in [ChannelButton(label: (on ? "✓ " : "") + label, data: "c|\(sid)|\(which)|\(id)")] }
        rows.append([ChannelButton(label: "‹ Back", data: "c|\(sid)|card")])
        return (text, rows)
    }

    // MARK: Buttons and replies

    func chatControl(_ data: String, ref: MessageRef, via c: AwayChannel, ackID: String?) {
        let p = data.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 3 else { return }
        let sid = p[1], action = p[2], arg = p.count > 3 ? p[3] : nil
        var toast: String?
        if action == "list" {
            let (text, buttons) = listMessage()
            c.edit(ref, text: text, buttons: buttons)
            if let ackID { c.acknowledge(ackID, text: nil) }
            return
        }
        guard let s = live(sid) else {
            if let ackID { c.acknowledge(ackID, text: "That chat is gone.") }
            return
        }
        chatRefs[ref] = sid
        switch action {
        case "menu":
            if let (text, buttons) = menu(sid, arg ?? "model") { c.edit(ref, text: text, buttons: buttons) }
            if let ackID { c.acknowledge(ackID, text: nil) }
            return
        case "model": if let arg { s.setModel(arg); toast = "Model set" }
        case "effort": if let arg { s.setEffort(arg); toast = "Effort set" }
        case "perm": if let arg { s.setPermissionMode(arg); toast = "Permissions set" }
        case "stop": s.interrupt(); toast = "Stopping"
        default: break
        }
        if let ackID { c.acknowledge(ackID, text: toast) }
        // The change lands in the record a moment later; draw the card after it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let (text, buttons) = self.card(sid) else { return }
            c.edit(ref, text: text, buttons: buttons)
        }
    }

    func sendToChat(_ sid: String, _ text: String, via c: AwayChannel) {
        guard let s = live(sid), let rec = Store.shared.findChat(sid) else {
            c.send(AwayFormat.italic("That chat is gone."), buttons: []) { _ in }
            return
        }
        let busy = s.state == .working || s.state == .waiting
        s.send(text, via: c.id)
        let name = rec.agent?.name ?? "the agent"
        let note = busy ? "Queued for \(name): it's mid-turn, so it goes when this turn ends." : "Sent to \(name)."
        c.send("✓ " + AwayFormat.italic(note), buttons: [[ChannelButton(label: "⚙︎ Chat", data: "c|\(sid)|card")]]) { [weak self] ref in
            if let ref { self?.chatRefs[ref] = sid }
        }
    }
}
