import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Model actions

extension AppModel {
    var harness: HarnessData { board.harness ?? HarnessData() }

    func setMode(_ mode: WorkspaceMode) {
        if settingsSection != nil { panel = nil }
        guard board.currentMode != mode else { return }
        WorkflowInsights.shared.record(.modeSwitches)
        if mode == .harness { ensureHarness() }
        store.update(boardID) { $0.mode = mode }
    }

    /// Code mode, on that tile's board, flown to it.
    func showOnWall(_ tileID: String) {
        guard let (b, _) = store.findTile(tileID) else { return }
        // It may be open in another tab: carry on there.
        let m = controller?.switchBoard(b.id).model ?? self
        m.setMode(.code)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak m] in m?.goTo(tileID: tileID) }
    }

    /// A workspace opened in Harness mode for the first time gets an agent.
    func ensureHarness() {
        guard board.harness?.agents.isEmpty ?? true else { return }
        store.update(boardID) { b in
            var h = b.harness ?? HarnessData()
            let engine = b.options.provider ?? .claude
            h.agents.append(HarnessAgent(name: engine == .claude ? "Claude" : "Codex", engine: engine, colorIndex: 1))
            b.harness = h
        }
    }

    /// A harness agent from a Claude Code subagent file: its name, model and
    /// instructions (a copy; editing the agent doesn't touch the file).
    @discardableResult
    func addAgent(from t: AgentTemplate) -> String {
        let id = addAgent(engine: .claude)
        let pretty = t.name.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        store.update(boardID) { b in
            guard let i = b.harness?.agents.firstIndex(where: { $0.id == id }) else { return }
            b.harness!.agents[i].name = pretty
            b.harness!.agents[i].instructions = t.instructions
            b.harness!.agents[i].model = t.modelID
        }
        return id
    }

    /// A new agent on an engine, named after it ("Codex", "Codex 2").
    @discardableResult
    func addAgent(engine: EngineKind) -> String {
        ensureHarness()
        var h = harness
        let id = h.addAgent(engine: engine)
        store.update(boardID) { $0.harness = h }
        return id
    }

    /// Folder for agents in a workspace without one.
    static func scratchFolder(_ agent: HarnessAgent) -> String {
        let dir = PitwallPaths.support.appendingPathComponent("scratch/\(agent.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    @discardableResult
    func newChat(agentID: String? = nil, first: FirstDraft? = nil) -> String? {
        if settingsSection != nil { panel = nil }
        ensureHarness()
        var preferred = agentID
        if preferred == nil, let engine = board.options.provider {
            preferred = harness.agents.first { $0.engine == engine && $0.local == nil }?.id ?? addAgent(engine: engine)
        }
        guard let agent = preferred.flatMap({ harness.agent($0) }) ?? harness.agents.first else { return nil }
        let cwd = board.root ?? Self.scratchFolder(agent)
        var r = HarnessSessionRecord(agentID: agent.id, cwd: cwd)
        if let first {
            guard !first.isEmpty, harness.session(first.id) == nil else { return nil }
            r.id = first.id
            r.loadout = first.overrides.isEmpty ? nil : first.overrides
        }
        if first?.worktree ?? board.options.chatWorktree ?? false {
            guard board.root != nil, let wt = controller?.makeWorktree(task: "chat " + String(r.id.dropFirst(2)), in: cwd) else {
                toast(.init(kind: .error, title: "Couldn’t create a worktree", body: "Check this workspace’s folder and base branch."))
                return nil
            }
            r.cwd = wt.path
            r.managedWorktree = wt.path
        }
        store.update(boardID) { b in
            if first != nil { b.harness?.firstDraft = nil }
            b.harness?.sessions.append(r)
            b.harness?.selectedSessionID = r.id
        }
        harnessFocusToken += 1
        return r.id
    }

    /// Shows a chat from anywhere (Inbox, toasts): its workspace, Harness mode, the chat.
    func openChat(board: String, session: String) {
        if settingsSection != nil { panel = nil }
        if board != boardID, let m = controller?.switchBoard(board).model, m !== self {
            m.openChat(board: board, session: session)   // open in another tab
            return
        }
        store.update(board) { $0.mode = .harness }
        revealChat(session)
    }

    /// A chat needs the user; tell them unless they're looking at it.
    func chatNeedsYou(_ s: HarnessSession) {
        let isKey = controller?.canvas.window?.isKeyWindow ?? true
        let looking = NSApp.isActive && isKey && s.boardID == boardID && board.currentMode == .harness
            && chatsOnScreen.contains(s.id)
        // On a card of the chat that started it, which has to be on screen itself.
        let inline = s.boardID == boardID && board.currentMode == .harness && settingsSection == nil &&
            chatsOnScreen.contains { harness.isBelow(s.id, $0) }
        if looking || (inline && isKey && NSApp.isActive) { return }
        // Open on screen (the app just isn't frontmost): the card is already there.
        let onScreen = settingsSection == nil && s.boardID == boardID && board.currentMode == .harness && chatsOnScreen.contains(s.id)
        let title = [s.agent?.name, s.record?.displayTitle].compactMap { $0 }.joined(separator: "  ")
        let body = s.openAsks.first.map { "Wants to use \($0.tool): \($0.summary)" } ?? "Needs your input"
        let prefs = Prefs.shared
        if prefs.toasts && !onScreen && !inline {
            toasts.removeAll { $0.chatSessionID == s.id }
            toast(.init(kind: .attention, title: title, body: body, tileID: nil, chatBoardID: s.boardID, chatSessionID: s.id))
        }
        if prefs.sound { NSSound(named: "Glass")?.play() }
        if !NSApp.isActive && prefs.systemNotifications {
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            c.userInfo = ["chatBoard": s.boardID, "chatSession": s.id]
            if let a = s.openAsks.first {
                c.userInfo["request"] = a.requestID
                // Allow / Deny right on the notification (questions open the chat).
                if !a.isQuestion { c.categoryIdentifier = "pw.approval" }
            }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pwc-\(s.id)-\(Date().timeIntervalSince1970)", content: c, trigger: nil))
        }
    }

    /// Removes an agent with its chats (their engines stop) and schedules.
    func removeAgent(_ id: String) {
        for c in harness.sessions(of: id) { deleteChat(c.id) }
        for s in Scheduler.shared.schedules(agent: id) { Scheduler.shared.remove(s.id) }
        if editingAgentID == id { editingAgentID = nil }
        store.update(boardID) { b in b.harness?.agents.removeAll { $0.id == id } }
    }

    func moveAgent(_ id: String, by delta: Int) {
        store.update(boardID) { b in
            guard var agents = b.harness?.agents, let i = agents.firstIndex(where: { $0.id == id }) else { return }
            let j = i + delta
            guard agents.indices.contains(j) else { return }
            agents.swapAt(i, j)
            b.harness?.agents = agents
        }
    }

    func moveAgent(_ id: String, to index: Int) {
        store.update(boardID) { b in
            guard var agents = b.harness?.agents, let i = agents.firstIndex(where: { $0.id == id }) else { return }
            let a = agents.remove(at: i)
            agents.insert(a, at: min(max(index, 0), agents.count))
            b.harness?.agents = agents
        }
    }

    /// Links two chats so their agents can message each other (or unlinks them).
    func toggleChatLink(_ x: String, _ y: String) {
        store.update(boardID) { b in
            guard let h = b.harness else { return }
            b.harness!.setChatLink(x, y, on: !h.chatsLinked(x, y))
        }
    }

    func toggleFavorite(_ id: String) {
        store.update(boardID) { b in
            guard let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
            b.harness!.sessions[i].favorite = b.harness!.sessions[i].favorite == true ? nil : true
        }
    }

    /// Folds or expands a sidebar section or a chat’s agents.
    func toggleCollapsed(_ key: String) {
        store.update(boardID) { b in
            var c = Set(b.harness?.collapsed ?? [])
            if c.contains(key) { c.remove(key) } else { c.insert(key) }
            b.harness?.collapsed = c.isEmpty ? nil : c.sorted()
        }
    }

    /// Shows a chat on the left, with whatever was open beside it.
    func selectSession(_ id: String) {
        focusedSide = .main
        if sidePanes[id]?.full == true { sidePanes[id]?.full = false }
        store.update(boardID) { b in b.harness?.selectedSessionID = id }
        markSeen(id)
        harnessFocusToken += 1
    }

    /// Opening a finished chat is seeing it.
    func markSeen(_ id: String) {
        if harness.session(id)?.state == .done {
            store.update(boardID) { b in
                guard let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
                b.harness!.sessions[i].state = .idle
            }
        }
        toasts.removeAll { $0.chatSessionID == id }
    }

    /// Deletes a chat: stops its engine, forgets it, and removes its transcript.
    /// The engine's own conversation (Claude's session file, Codex's thread) stays.
    func deleteChat(_ id: String) {
        toasts.removeAll { $0.chatSessionID == id }
        Self.deleteChat(id, boardID: boardID)
    }

    /// The same without a window (the Mini App).
    static func deleteChat(_ id: String, boardID: String) {
        let store = Store.shared
        guard let previous = store.board(boardID), let rec = previous.harness?.session(id) else { return }
        HarnessSessions.shared.existing(id)?.shutDown()
        HarnessSessions.shared.forget(id)
        store.update(boardID) { b in
            guard var h = b.harness else { return }
            h.sessions.removeAll { $0.id == id }
            h.dropChatLinks(id)
            if h.selectedSessionID == id {
                // The agent's next most recent chat, or nothing.
                h.selectedSessionID = h.activeSessions(of: rec.agentID).first?.id
            }
            b.harness = h
        }
        HarnessSessions.shared.permissionsChanged(from: previous)
        DispatchQueue.global().async {
            Sessions.kill(id)
            let fm = FileManager.default
            try? fm.removeItem(at: PitwallPaths.support.appendingPathComponent("chats/\(id).log"))
            try? fm.removeItem(at: PitwallPaths.support.appendingPathComponent("chats/\(id).stderr"))
            Attachments.remove(chat: id)
            try? fm.removeItem(at: PitwallPaths.support.appendingPathComponent("chat-mcp/\(id).json"))
        }
    }

    var selectedSession: HarnessSession? {
        guard let id = harness.selectedSessionID else { return nil }
        return HarnessSessions.shared.session(id, boardID: board.id)
    }
}

// MARK: - Harness mode

struct HarnessView: View {
    @ObservedObject var model: AppModel

    @AppStorage("reviewFraction", store: UserDefaults.pitwall) private var reviewFraction = 0.5
    @AppStorage("subagentFraction", store: UserDefaults.pitwall) private var agentFraction = 0.5
    @GestureState private var drag: CGFloat = 0

    private func handle(_ width: CGFloat, _ rule: SplitRule, _ fraction: Binding<Double>, _ label: String) -> some View {
        Divider()
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { if $0 { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($drag) { event, offset, _ in offset = event.translation.width }
                        .onEnded { event in fraction.wrappedValue = rule.fraction(width, from: fraction.wrappedValue, delta: event.translation.width) })
                    .onTapGesture(count: 2) { fraction.wrappedValue = 0.5 }
                    .accessibilityLabel(label)
                    .accessibilityAdjustableAction { direction in
                        fraction.wrappedValue = rule.fraction(width, from: fraction.wrappedValue, delta: direction == .increment ? -30 : 30)
                    }
            }.zIndex(1)
    }

    var body: some View {
        GeometryReader { area in
            HStack(spacing: 0) {
                if let s = model.selectedSession {
                    let docked = area.size.width >= 720 && model.sidePane == nil
                    GeometryReader { proxy in split(s, proxy.size, compactLoadout: !docked) }
                    if docked && model.loadoutOpen && model.panel != .insights && model.inspection?.owner != s.id {
                        Divider().opacity(0.6)
                        LoadoutPanel(model: model, session: s).id(s.id)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                } else {
                    HarnessEmpty(model: model).id(model.boardID)
                }
            }
        }
        .animation(Motion.when(Motion.ease(0.3)), value: model.loadoutOpen)
        .padding(.top, model.topShift)
        .background(Color(ns: Theme.canvas))
        .ignoresSafeArea()
    }

    /// The chat, and beside it an agent or Review. The chat stays mounted
    /// whatever happens on the right: remounting it would scroll it to the end,
    /// stop dictation and take the cursor. An AppKit split can silently
    /// collapse a newly inserted pane in a small window.
    private func split(_ s: HarnessSession, _ size: CGSize, compactLoadout: Bool) -> some View {
        let width = size.width
        let view = model.inspection.flatMap { $0.owner == s.id && model.panel == nil ? $0 : nil }
        let review = view.flatMap { HarnessSessions.shared.session($0.target, boardID: s.boardID) }
        let side = model.sidePane
        let pairing = side != nil && review == nil
        let rule = pairing ? SplitRule.agent : .review
        let narrow = width < rule.breakpoint
        let full = pairing && !narrow && side?.full == true
        let coverMain = review != nil ? narrow : pairing && (full || narrow && model.activeSide == .side)
        let coverSide = review != nil || narrow && model.activeSide == .main
        let right = narrow ? width : rule.trailing(width, fraction: pairing ? agentFraction : reviewFraction, delta: drag)
        let left = max(0, narrow || (review == nil && !pairing) ? width : width - right - 1)
        let tabs = pairing && narrow
        let height = max(0, size.height - (tabs ? 39 : 0))
        let sideWidth = full || review != nil ? width : right
        let main = ChatPlace(side: .main, paired: pairing, covered: coverMain, beside: pairing && !coverSide ? side?.target : nil, narrow: narrow)
        return VStack(spacing: 0) {
            if tabs {
                PaneSwitcher(model: model, title: side.map { title($0.target) } ?? "")
                Divider().opacity(0.6)
            }
            HStack(spacing: 0) {
                ChatPane(model: model, session: s, width: left, compactLoadout: compactLoadout, place: main).id(s.id)
                    .background(PaneSensor(model: model, side: .main))
                    .frame(width: left, height: height)
                    .frame(width: coverMain ? 0 : left).clipped()
                    .accessibilityElement(children: .contain).accessibilityLabel("Main chat, \(s.record?.displayTitle ?? "")")
                    .disabled(coverMain).accessibilityHidden(coverMain)
                if let side {
                    if pairing && !coverMain && !coverSide {
                        handle(width, .agent, $agentFraction, "Agent pane width").frame(width: 1, height: height)
                    }
                    SideContent(model: model, target: side.target, boardID: s.boardID, width: sideWidth,
                                place: ChatPlace(side: .side, paired: pairing, covered: coverSide, narrow: narrow))
                        .id(side.target)
                        .background(PaneSensor(model: model, side: .side))
                        .frame(width: sideWidth, height: height)
                        .frame(width: coverSide ? 0 : sideWidth).clipped()
                        .accessibilityElement(children: .contain).accessibilityLabel("Agent, \(title(side.target))")
                        .disabled(coverSide).accessibilityHidden(coverSide)
                }
                if let review, let view {
                    if !narrow { handle(width, .review, $reviewFraction, "Review width").frame(width: 1, height: height) }
                    ReviewPanel(model: model, session: review, owner: s, chat: view.chat)
                        .id(view).frame(width: right, height: height).clipped()
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
        }
        .onChange(of: coverMain) { _, covered in if !covered { model.harnessFocusToken += 1 } }
        // The agent went away by itself (archived, deleted): the cursor returns to the chat.
        .onChange(of: side == nil) { _, gone in if gone { model.focusedSide = .main; model.harnessFocusToken += 1 } }
        .onChange(of: coverMain ? ChatSide.main : side != nil && coverSide ? .side : nil, initial: true) { _, c in model.coveredSide = c }
        .onChange(of: narrow, initial: true) { _, n in model.splitNarrow = n }
    }

    private func title(_ c: Companion) -> String {
        switch c {
        case .chat(let id): return model.harness.session(id)?.displayTitle ?? "Agent"
        case .tool(let ref):
            guard let sub = HarnessSessions.shared.existing(ref.chat)?.subagent(ref.id)?.sub else { return "Agent" }
            return sub.description.isEmpty ? (sub.shell ? "Background command" : "Subagent") : sub.description
        }
    }
}

/// Only the selected segment moves when switching modes.
struct ModeSwitch: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var prefs = Prefs.shared
    @Namespace private var pill

    /// Lighter than what's behind it in dark mode (the canvas, the glass
    /// sidebar), white in light mode, so the selection reads as raised on both.
    private static let thumb = Theme.dynamic(light: Theme.hex(0xFFFFFF), dark: Theme.hex(0x45474D))

    var body: some View {
        HStack(spacing: 2) {
            seg("Harness", "bubble.left.and.bubble.right.fill", .harness, "⌘1")
            seg("Code", "square.grid.2x2.fill", .code, "⌘2")
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .animation(prefs.motion ? .snappy(duration: 0.2) : nil, value: model.board.currentMode)
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
    }

    private func seg(_ title: String, _ icon: String, _ m: WorkspaceMode, _ key: String) -> some View {
        let on = model.board.currentMode == m
        return Button {
            model.setMode(m)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                Text(title).font(.system(size: 12, weight: on ? .semibold : .medium))
            }
            .frame(maxWidth: .infinity).frame(height: 22)
            .foregroundStyle(on ? Color.primary : Color.secondary)
            .background {
                if on {
                    Capsule().fill(Color(ns: Self.thumb))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.22), radius: 1.5, y: 1)
                        .matchedGeometryEffect(id: "pill", in: pill)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("\(title) mode (\(key))")
        .accessibilityLabel("\(title) mode")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct AgentAvatar: View {
    let agent: HarnessAgent?
    var size: CGFloat = 22

    static func color(_ a: HarnessAgent?) -> Color {
        Color(ns: Theme.boardColors[(a?.colorIndex ?? 1) % Theme.boardColors.count])
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            .fill(Color(ns: Theme.boardColors[(agent?.colorIndex ?? 1) % Theme.boardColors.count]))
            .frame(width: size, height: size)
            .overlay {
                if let icon = agent?.icon {
                    Image(systemName: icon).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white)
                } else {
                    Text(agent?.initials ?? "?").font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(.white)
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: Sidebar

struct HarnessSidebar: View {
    @ObservedObject var model: AppModel
    /// Reordering agents by dragging: which one, where the pointer is, and
    /// where on it it was grabbed.
    @State private var dragAgent: String?
    @State private var dragY: CGFloat = 0
    @State private var dragGrab: CGFloat = 0
    @State private var agentFrames: [String: CGRect] = [:]
    @ObservedObject private var chats = HarnessSessions.shared
    @ObservedObject private var relay = AwayRelay.shared
    @State private var addingAgent = false
    @State private var deleting: HarnessSessionRecord?
    /// A working chat waiting for "Archive and Stop" to be confirmed.
    @State private var archivingBusy: HarnessSessionRecord?
    /// The row slid open to show its actions.
    @State private var slidOpen: String?
    @ObservedObject private var hints = ArchiveHints.shared
    @State private var hoverRow: String?
    @Namespace private var rows

    var body: some View {
        let h = model.harness
        let active = h.activeSessions
        let archived = h.archivedSessions
        let needs = active.filter { $0.needsYou == true || $0.state == .waiting }
        let needIDs = Set(needs.map(\.id))
        let collapsed = Set(h.collapsed ?? [])
        // Wall agents each chat started, and the ones of those waiting on the user.
        let chatIDs = Set(h.sessions.map(\.id))
        let started = Dictionary(grouping: model.store.boards.flatMap(\.tiles).filter {
            $0.kind == .agent && $0.delegatedBy.map(chatIDs.contains) == true
        }, by: { $0.delegatedBy! })
        let waitingTiles = active.flatMap { started[$0.id] ?? [] }.filter { $0.state == .waiting }
        let favorites = active.filter { !$0.isSnoozed && $0.favorite == true && !needIDs.contains($0.id) }.sorted { $0.lastActiveAt > $1.lastActiveAt }
        // Across agents, minus what's already listed above. With one agent its
        // own list is already the recent one.
        let nested = h.sidebarChildren
        let nestedIDs = Set(nested.values.joined().map(\.id))
        let sections = ChatSection.groups(active, excluding: nestedIDs.union(needIDs).union(favorites.map(\.id)), smart: model.board.options.smartSections ?? true)
        let grouped = Set(sections.flatMap { $0.chats.map(\.id) })
        let recent = h.agents.count > 1
            ? Array(active.filter { $0.favorite != true && !needIDs.contains($0.id) && !nestedIDs.contains($0.id) && !grouped.contains($0.id) }
                .sorted { $0.lastActiveAt > $1.lastActiveAt }.prefix(4))
            : []
        // Each chat shows once: Needs you, then Favorites, then Recent, then its agent.
        let above = grouped.union(nestedIDs).union(needIDs).union(favorites.map(\.id)).union(recent.map(\.id))
        let finished = active.filter { hints.hints[$0.id] != nil }
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                action("square.and.pencil", "New chat", key: "⌘N") { model.beginChat() }
                Button { addingAgent.toggle() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.badge.plus").frame(width: 20)
                        Text("Add agent")
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $addingAgent, arrowEdge: .trailing) {
                    AddAgentPicker(add: { e in
                        let id = model.addAgent(engine: e)
                        model.beginChat(agentID: id)
                        // Straight to naming it, once this popover has gone.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { model.editingAgentID = id }
                    }, templateFolder: model.board.root, addTemplate: { t in
                        let id = model.addAgent(from: t)
                        model.beginChat(agentID: id)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { model.editingAgentID = id }
                    }, close: { addingAgent = false })
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if finished.count >= 2 { finishedBanner(finished) }
                    if !needs.isEmpty || !waitingTiles.isEmpty {
                        header("Needs you", count: needs.count + waitingTiles.count)
                        ForEach(needs) { r in chat(r, agent: h.agent(r.agentID), avatar: true, started: started, nested: nested, collapsed: collapsed) }
                        ForEach(waitingTiles) { t in wallRow(t, from: t.delegatedBy.flatMap { h.session($0) }) }
                        Spacer().frame(height: 10)
                    }
                    if !favorites.isEmpty {
                        section("favorites", "Favorites", count: favorites.count, collapsed: collapsed)
                        if !collapsed.contains("favorites") {
                            ForEach(favorites) { r in chat(r, agent: h.agent(r.agentID), avatar: true, started: started, nested: nested, collapsed: collapsed) }
                        }
                        Spacer().frame(height: 10)
                    }
                    ForEach(sections) { group in
                        section(group.id, group.label, count: group.chats.count, collapsed: collapsed)
                        if !collapsed.contains(group.id) {
                            ForEach(group.chats) { r in chat(r, agent: h.agent(r.agentID), avatar: true, started: started, nested: nested, collapsed: collapsed) }
                        }
                        Spacer().frame(height: 10)
                    }
                    if !recent.isEmpty {
                        section("recent", "Recent", count: nil, collapsed: collapsed)
                        if !collapsed.contains("recent") {
                            ForEach(recent) { r in chat(r, agent: h.agent(r.agentID), avatar: true, started: started, nested: nested, collapsed: collapsed) }
                        }
                        Spacer().frame(height: 10)
                    }
                    section("agents", "Agents", count: nil, collapsed: collapsed)
                    if !collapsed.contains("agents") { ForEach(h.agents) { a in
                        let lifted = dragAgent == a.id
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                HStack(spacing: 8) {
                                    AgentAvatar(agent: a, size: 20)
                                    Text(a.name).font(.system(size: 13, weight: .semibold))
                                    Text(a.local != nil ? "On this Mac" : a.engine.label).font(.system(size: 11)).foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                                .help("Edit \(a.name), or drag to reorder")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityLabel("Agent \(a.name)")
                                .contextMenu {
                                    Button("Edit \(a.name)…") { model.editingAgentID = a.id }
                                    Button("New chat with \(a.name)") { model.beginChat(agentID: a.id) }
                                    Divider()
                                    Button("Move up") { model.moveAgent(a.id, by: -1) }.disabled(h.agents.first?.id == a.id)
                                    Button("Move down") { model.moveAgent(a.id, by: 1) }.disabled(h.agents.last?.id == a.id)
                                    Divider()
                                    Button("Remove \(a.name)…", role: .destructive) { model.removingAgentID = a.id }
                                }
                                .popover(isPresented: Binding(get: { model.editingAgentID == a.id }, set: { if !$0 { model.editingAgentID = nil } }), arrowEdge: .trailing) {
                                    AgentPanel(model: model, agentID: a.id)
                                }
                                Spacer()
                                Button { model.beginChat(agentID: a.id) } label: { Image(systemName: "plus") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .help("New chat with \(a.name)")
                            }
                            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                            .contentShape(Rectangle())
                            // Drag an agent (with its chats) to reorder; the others make room.
                            // A click (no movement) edits it.
                            .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("agents"))
                                .onChanged { v in dragAgentMoved(a.id, v, agents: h.agents) }
                                .onEnded { _ in withAnimation(Motion.when(.snappy)) { dragAgent = nil } }
                                .exclusively(before: TapGesture().onEnded { model.editingAgentID = a.id }))
                            // A chat listed above (needs you, starred, recent) moves up there, and back.
                            ForEach(h.activeSessions(of: a.id).filter { !above.contains($0.id) }) { r in
                                chat(r, agent: a, avatar: false, started: started, nested: nested, collapsed: collapsed)
                            }
                            if h.activeSessions(of: a.id).isEmpty {
                                Text(h.sessions(of: a.id).isEmpty ? "No chats yet" : "No open chats").font(.system(size: 12)).foregroundStyle(.tertiary).padding(.horizontal, 38).padding(.vertical, 4)
                            }
                        }
                        .background(GeometryReader { g in
                            Color.clear.preference(key: AgentFrames.self, value: [a.id: g.frame(in: .named("agents"))])
                        })
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(ns: Theme.sidebarFill)).shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                            .opacity(lifted ? 1 : 0))
                        .scaleEffect(lifted ? 1.02 : 1, anchor: .center)
                        .offset(y: lifted ? dragY - dragGrab - (agentFrames[a.id]?.minY ?? 0) : 0)
                        .zIndex(lifted ? 1 : 0)
                    } }
                    if !archived.isEmpty {
                        Spacer().frame(height: 10)
                        // Folded until opened ("archived.open" is the unusual key: open, not folded).
                        section("archived.open", "Archived", count: archived.count, collapsed: collapsed, inverted: true)
                        if collapsed.contains("archived.open") {
                            ForEach(archived) { r in archivedRow(r, agent: h.agent(r.agentID)) }
                        }
                    }
                }
                .coordinateSpace(name: "agents")
                .onPreferenceChange(AgentFrames.self) { agentFrames = $0 }
            }
            Spacer(minLength: 0)
            if let last = model.lastArchived { undoStrip(last) }
        }
        .onAppear { ArchiveHints.shared.start() }
        .animation(Motion.when(.spring(duration: 0.3, bounce: 0.12)), value: needIDs)
        .animation(Motion.when(.spring(duration: 0.3, bounce: 0.12)), value: archived.map(\.id))
        .animation(Motion.when(.snappy), value: model.lastArchived?.id)
        .animation(Motion.when(.snappy), value: collapsed)
        .animation(Motion.when(.spring(duration: 0.3, bounce: 0.12)), value: above)
        .frame(maxHeight: .infinity, alignment: .top)
        .modifier(DeleteChatAlert(chat: $deleting, model: model))
        .modifier(ArchiveBusyAlert(chat: $archivingBusy, model: model))
        .modifier(RemoveAgentAlert(model: model))
        .background(Color(ns: Theme.sidebarFill))
    }

    /// The pointer moved while dragging an agent: it follows, and passing
    /// another agent's middle moves it there.
    private func dragAgentMoved(_ id: String, _ v: DragGesture.Value, agents: [HarnessAgent]) {
        if dragAgent != id {
            dragGrab = v.startLocation.y - (agentFrames[id]?.minY ?? v.startLocation.y)
            dragAgent = id
        }
        dragY = v.location.y
        let ids = agents.map(\.id)
        let target = Self.reorderTarget(id, pointerY: v.location.y, order: ids, frames: agentFrames)
        guard let cur = ids.firstIndex(of: id), target != cur else { return }
        withAnimation(Motion.when(.snappy)) { model.moveAgent(id, to: target) }
    }

    /// Where a dragged agent goes: after every other agent whose middle is above the pointer.
    static func reorderTarget(_ id: String, pointerY y: CGFloat, order: [String], frames: [String: CGRect]) -> Int {
        order.filter { $0 != id && (frames[$0]?.midY ?? .infinity) < y }.count
    }

    private func header(_ title: String, count: Int) -> some View {
        HStack {
            Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).kerning(0.6).foregroundStyle(.secondary)
            Spacer()
            Text("\(count)").font(.system(size: 10, weight: .bold)).contentTransition(.numericText(value: Double(count)))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color(ns: Theme.amber).opacity(0.25))).foregroundStyle(Color(ns: Theme.amberText))
        }
        .padding(.leading, 23).padding(.trailing, 10).padding(.top, 2).padding(.bottom, 3)
    }

    private func action(_ icon: String, _ title: String, key: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20)
                Text(title)
                Spacer()
                Text(key).font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A sidebar section's title; click it to fold the section away.
    private func section(_ key: String, _ title: String, count: Int?, collapsed: Set<String>, inverted: Bool = false) -> some View {
        let folded = collapsed.contains(key) != inverted
        return Button { model.toggleCollapsed(key) } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(folded ? -90 : 0))
                Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).kerning(0.6)
                Spacer()
                if let count { Text("\(count)").font(.system(size: 11)).monospacedDigit() }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(folded ? "collapsed" : "expanded")")
    }

    /// A child chat is a normal selectable conversation. Its own delegates,
    /// in-engine subagents and any preexisting wall agents fold underneath it.
    @ViewBuilder private func chat(_ r: HarnessSessionRecord, agent: HarnessAgent?, avatar: Bool,
                                   started: [String: [Tile]], nested: [String: [HarnessSessionRecord]],
                                   collapsed: Set<String>, lastChild: Bool? = nil) -> some View {
        let kids = started[r.id] ?? []
        let children = nested[r.id] ?? []
        let subs = subagents(of: r.id)
        row(r, agent: agent, selected: model.harness.selectedSessionID == r.id, avatar: avatar,
            children: kids.count + children.count + subs.count, folded: collapsed.contains(r.id), lastChild: lastChild)
        if !collapsed.contains(r.id) {
            ForEach(Array(subs.enumerated()), id: \.element.id) { i, e in
                subagentRow(e, chat: r.id, agent: agent, last: kids.isEmpty && children.isEmpty && i == subs.count - 1)
            }
            ForEach(Array(kids.enumerated()), id: \.element.id) { i, t in
                childRow(t, last: children.isEmpty && i == kids.count - 1)
            }
            ForEach(children) { child in
                AnyView(chat(child, agent: model.harness.agent(child.agentID), avatar: true,
                             started: started, nested: nested, collapsed: collapsed, lastChild: child.id == children.last?.id))
                    .padding(.leading, lastChild == nil ? 0 : 12)
            }
        }
    }

    /// The open one stays listed after it finishes, until its pane closes.
    private func subagents(of chat: String) -> [HarnessSession.SubagentEntry] {
        guard let live = chats.existing(chat) else { return [] }
        let list = live.sidebarSubagents
        guard case .tool(let ref)? = model.sidePane?.target, ref.chat == chat, !list.contains(where: { $0.id == ref.id }),
              let sub = live.subagent(ref.id)?.sub else { return list }
        return list + [.init(id: ref.id, sub: sub)]
    }

    /// A subagent the chat's agent started (Claude's Agent tool), nested under
    /// the chat. Clicking it opens it: its steps or output, Stop, and a message box.
    private func subagentRow(_ e: HarnessSession.SubagentEntry, chat: String, agent: HarnessAgent?, last: Bool) -> some View {
        let s = e.sub
        let provider = s.sidebarProvider(for: agent)
        let state: AgentState = switch s.status {
        case .running: .working
        case .completed: .done
        case .failed: .error
        case .stopped: .idle
        }
        let title = s.description.isEmpty ? (s.shell ? "Background command" : "Subagent") : s.description
        let line: String? = switch s.status {
        case .running: s.doing ?? (s.shell ? "Running" : nil)
        case .completed: s.endedAt.map { "Done in \(Int($0.timeIntervalSince(s.startedAt).rounded()))s" } ?? "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
        return Button {
            model.showSubagent(e.id, in: chat)
        } label: {
            HStack(spacing: 6) {
                TreeElbow(last: last).stroke(Color.primary.opacity(0.18), lineWidth: 1).frame(width: 10)
                SidebarAgentMark(icon: provider?.icon) { stateMark(state) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5)).lineLimit(1)
                    Text([s.shell ? "background" : s.kind, line].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "  "))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 3)
            .frame(minHeight: 26)
            .background(RowHighlight(mark: model.mark(.tool(SubagentRef(chat: chat, id: e.id))), paired: true))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([provider?.name, title, s.shell ? "Open its output" : "Open"].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel([provider?.name, s.shell ? "Background command" : "Subagent", title, state.label]
            .compactMap { $0 }.joined(separator: ", "))
    }

    /// A chat. Under its agent it's indented; elsewhere (Needs you, Favorites,
    /// Recent) it carries its agent's avatar. Its children fold under it.
    private func row(_ r: HarnessSessionRecord, agent: HarnessAgent?, selected: Bool, avatar: Bool = false,
                     children: Int = 0, folded: Bool = false, lastChild: Bool? = nil) -> some View {
        let hovered = hoverRow == r.id
        let fav = r.favorite == true
        let live = chats.existing(r.id)
        let uses = r.state == .working ? live?.connectors ?? [] : []
        let forwarded = r.state == .waiting ? relay.forwarded[r.id] ?? [] : []
        let paired = model.harness.linkedChats(of: r.id)
        let hint = hints.hints[r.id]
        let mark = model.mark(.chat(r.id))
        return HStack(spacing: 6) {
            Button { model.revealChat(r.id) } label: {
                HStack(spacing: 8) {
                    if let lastChild {
                        TreeElbow(last: lastChild).stroke(Color.primary.opacity(0.18), lineWidth: 1).frame(width: 10)
                    }
                    if r.delegation != nil, let agent {
                        SidebarAgentMark(icon: .engine(agent.engine)) { stateMark(r.state) }
                    } else if avatar {
                        AgentAvatar(agent: agent, size: 22)
                            .overlay(alignment: .bottomTrailing) {
                                if r.remoteChannel == nil { stateMark(r.state).offset(x: 3, y: 3) }
                            }
                    } else {
                        stateMark(r.state).frame(width: 11)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.displayTitle).font(.system(size: 13, weight: mark == .active ? .semibold : .regular)).lineLimit(1)
                        let subtitle = r.delegation != nil ? agent?.engine.label : (avatar ? agent?.name : r.preview)
                        if let sub = subtitle, !sub.isEmpty {
                            Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if !hovered && !fav && children == 0 && uses.isEmpty && r.remoteChannel == nil && forwarded.isEmpty && paired.isEmpty {
                        if let hint {
                            // Looks finished: a quiet note, the Archive button on hover.
                            HStack(spacing: 3) {
                                Image(systemName: "archivebox").font(.system(size: 9))
                                Text(hint.short).font(.system(size: 11))
                            }
                            .foregroundStyle(.tertiary)
                            .help("Looks finished: \(hint.reason). Archive it from here, or right-click › Not Finished.")
                        } else {
                            Text(r.lastActiveAt.elapsedShort).font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay(alignment: .leading) {
                if avatar, let channel = r.remoteChannel {
                    RemoteBadge(channel: channel, sessionID: r.id, conversation: true)
                        .offset(x: 10, y: 8)
                        .transition(.opacity)
                }
            }
            .animation(Motion.when(.easeOut(duration: 0.16)), value: r.remoteChannel)
            if let channel = r.remoteChannel {
                if avatar { stateMark(r.state) }
                else { RemoteBadge(channel: channel, sessionID: r.id, conversation: true) }
            }
            ForEach(forwarded.filter { $0 != r.remoteChannel }, id: \.self) { channel in
                RemoteBadge(channel: channel, sessionID: r.id, conversation: false)
            }
            if !uses.isEmpty {
                ConnectorStack(uses: uses) { item in
                    model.revealChat(r.id)
                    live?.revealTool = item
                }
            }
            if !paired.isEmpty {
                let names = paired.map { (model.harness.agent($0.agentID)?.name ?? "Agent") + ": " + $0.displayTitle }
                HStack(spacing: 3) {
                    Image(systemName: "link").font(.system(size: 9, weight: .semibold))
                    Text(paired.count == 1 ? "Paired" : "Paired ×\(paired.count)").font(.system(size: 11))
                }
                .foregroundStyle(Color(ns: Theme.blue))
                .help("Paired with " + names.joined(separator: ", ") + ": these chats work together.")
                .accessibilityLabel("Paired with " + names.joined(separator: ", "))
            }
            if children > 0 {
                Button { model.toggleCollapsed(r.id) } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).rotationEffect(.degrees(folded ? -90 : 0))
                        Text(children == 1 ? "1 agent" : "\(children) agents").font(.system(size: 11))
                    }
                    .foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(folded ? "Show the agents this chat started" : "Hide the agents this chat started")
            }
            if hovered, let hint {
                Button { archive(r) } label: {
                    Text("Archive").font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Looks finished: \(hint.reason). Archive keeps it to reopen later.")
                .transition(.opacity)
            }
            if fav || hovered {
                Button { model.toggleFavorite(r.id) } label: {
                    Image(systemName: fav ? "star.fill" : "star").font(.system(size: 11))
                        .foregroundStyle(fav ? Color(ns: Theme.amber) : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(fav ? "Remove from Favorites" : "Add to Favorites")
            }
        }
        .padding(.leading, lastChild != nil ? 18 : avatar ? 8 : 14).padding(.trailing, 10).padding(.vertical, avatar ? 4 : 5)
        .background(RowHighlight(mark: mark, paired: model.sidePane != nil && !model.reviewing))
        .contentShape(Rectangle())
        .onHover { hoverRow = $0 ? r.id : (hoverRow == r.id ? nil : hoverRow) }
        // Two fingers left: Archive (slide all the way to archive straight off), Delete.
        .slideActions(id: r.id, open: $slidOpen, [
            SwipeAction(id: "archive", title: "Archive", icon: "archivebox.fill", tint: Color(ns: Theme.blue)) { archive(r) },
            SwipeAction(id: "delete", title: "Delete", icon: "trash.fill", tint: Color(ns: Theme.red)) { deleting = r },
        ])
        .matchedGeometryEffect(id: r.id, in: rows)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(r.displayTitle), \(r.state.label)\(fav ? ", favorite" : "")\(paired.isEmpty ? "" : ", paired")\(children > 0 ? ", \(children) agents" : "")")
        .contextMenu {
            if model.harness.selectedSessionID != nil {
                Button("Review changes") { model.inspect(r.id) }
                if r.id != model.harness.selectedSessionID {
                    if model.harness.parent(of: r.id) != nil {
                        Button("Full width") { model.revealChat(r.id); model.setSideFull(true) }
                    } else { Button("Open beside chat") { model.inspect(r.id, chat: true) } }
                }
            }
            Button(fav ? "Remove from Favorites" : "Add to Favorites") { model.toggleFavorite(r.id) }
            if r.isSnoozed {
                Button("Wake now") { model.snooze(r.id, until: nil) }
            } else if r.state != .waiting && r.state != .error {
                Menu("Snooze") {
                    Button("For an hour") { model.snooze(r.id, until: Date().addingTimeInterval(3600)) }
                    Button("Until tomorrow at 9 AM") { model.snooze(r.id, until: Calendar.current.date(byAdding: .hour, value: 9, to: Calendar.current.startOfDay(for: Date().addingTimeInterval(86400)))) }
                }
            }
            if r.reviewPending == true { Button("Mark reviewed") { model.setReviewed(r.id) } }
            let others = model.harness.activeSessions.filter { $0.id != r.id }.sorted { $0.lastActiveAt > $1.lastActiveAt }
            if !others.isEmpty {
                Menu("Pair with Chat") {
                    ForEach(others, id: \.id) { o in
                        let on = model.harness.chatsLinked(r.id, o.id)
                        Toggle("\(model.harness.agent(o.agentID)?.name ?? "Agent"): \(o.displayTitle)", isOn: Binding(
                            get: { on }, set: { _ in model.toggleChatLink(r.id, o.id) }))
                    }
                }
                .help("Mark chats that work together; their agents see it in list_links")
            }
            Divider()
            Button("Archive Chat") { archive(r) }
            if hint != nil { Button("Not Finished") { model.keepChat(r.id) } }
            Button("Delete Chat…", role: .destructive) { deleting = r }
        }
    }

    /// Archives now, or asks first when that would stop work in progress.
    private func archive(_ r: HarnessSessionRecord) {
        withAnimation(Motion.when(.snappy)) {
            if !model.archiveChat(r.id) { archivingBusy = r }
        }
    }

    /// "N chats look finished": archive them all at once, or say they aren't.
    private func finishedBanner(_ chats: [HarnessSessionRecord]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "archivebox").font(.system(size: 11)).foregroundStyle(.secondary)
                Text("\(chats.count) chats look finished").font(.system(size: 12, weight: .medium))
                Spacer(minLength: 4)
                Button { withAnimation(Motion.when(.snappy)) { chats.forEach { model.keepChat($0.id) } } } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help("They aren't finished: stop suggesting these")
                .accessibilityLabel("Not finished")
            }
            HStack(spacing: 6) {
                Text(Set(chats.compactMap { hints.hints[$0.id]?.short }).sorted().joined(separator: "  "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button("Archive All") {
                    withAnimation(Motion.when(.snappy)) { model.archiveAllSuggested() }
                }
                .buttonStyle(.action(.secondary))
                .controlSize(.small)
                .fixedSize()
                .help(chats.map { "\($0.displayTitle): \(hints.hints[$0.id]?.reason ?? "")" }.joined(separator: "\n"))
            }
            .padding(.leading, 18)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .padding(.bottom, 10)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    /// An archived chat: opens to read; Unarchive brings it back, Delete removes it.
    private func archivedRow(_ r: HarnessSessionRecord, agent: HarnessAgent?) -> some View {
        let hovered = hoverRow == r.id
        let selected = model.harness.selectedSessionID == r.id
        return HStack(spacing: 6) {
            Button { model.selectSession(r.id) } label: {
                HStack(spacing: 8) {
                    AgentAvatar(agent: agent, size: 22).opacity(0.55)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.displayTitle).font(.system(size: 13, weight: selected ? .semibold : .regular)).lineLimit(1)
                            .foregroundStyle(.secondary)
                        Text([agent?.name, r.archivedLabel].compactMap { $0 }.joined(separator: "  "))
                            .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if hovered {
                Button { withAnimation(Motion.when(.snappy)) { model.unarchiveChat(r.id) } } label: {
                    Image(systemName: "tray.and.arrow.up").font(.system(size: 11))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Unarchive")
            }
        }
        .padding(.leading, 8).padding(.trailing, 10).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hoverRow = $0 ? r.id : (hoverRow == r.id ? nil : hoverRow) }
        .slideActions(id: r.id, open: $slidOpen, [
            SwipeAction(id: "unarchive", title: "Unarchive", icon: "tray.and.arrow.up.fill", tint: Color(ns: Theme.blue)) {
                withAnimation(Motion.when(.snappy)) { model.unarchiveChat(r.id) }
            },
            SwipeAction(id: "delete", title: "Delete", icon: "trash.fill", tint: Color(ns: Theme.red)) { deleting = r },
        ])
        .matchedGeometryEffect(id: r.id, in: rows)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(r.displayTitle), archived")
        .contextMenu {
            Button("Unarchive") { withAnimation(Motion.when(.snappy)) { model.unarchiveChat(r.id) } }
            Button("Unarchive and Open") { withAnimation(Motion.when(.snappy)) { model.unarchiveChat(r.id, open: true) } }
            Divider()
            Button("Delete Chat…", role: .destructive) { deleting = r }
        }
    }

    /// "Archived “…”  Undo", for a few seconds after archiving.
    private func undoStrip(_ last: (id: String, title: String, ids: [String])) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "archivebox.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(last.ids.count > 1 ? "Archived \(last.title)" : "Archived “\(last.title)”").font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Button("Undo") { withAnimation(Motion.when(.snappy)) { model.undoArchive() } }
                .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(ns: Theme.blue))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07)))
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .task(id: last.id) {
            try? await Task.sleep(for: .seconds(6))
            if model.lastArchived?.id == last.id { withAnimation(Motion.when(.snappy)) { model.lastArchived = nil } }
        }
    }

    @ViewBuilder private func stateMark(_ s: AgentState) -> some View {
        if s == .working || s == .waiting {
            ActivityGlyph(phase: s == .waiting ? .waiting : .thinking, tint: Color(ns: Theme.color(for: s)))
                .frame(width: 11, height: 11)
        } else {
            Circle().fill(Color(ns: Theme.color(for: s))).frame(width: 7, height: 7)
                .opacity(s == .idle ? 0.6 : 1)
        }
    }

    /// A wall agent a chat started, nested under that chat.
    private func childRow(_ t: Tile, last: Bool) -> some View {
        let provider = t.agentProvider
        return Button { model.showOnWall(t.id) } label: {
            HStack(spacing: 6) {
                TreeElbow(last: last).stroke(Color.primary.opacity(0.18), lineWidth: 1).frame(width: 10)
                SidebarAgentMark(icon: provider.map(PickerIcon.agent)) { stateMark(t.state) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.displayName).font(.system(size: 12.5)).lineLimit(1)
                    if let message = t.statusMessage, !message.isEmpty {
                        Text(message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    } else if let provider {
                        Text(provider.title).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.forward").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
            .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 3)
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([provider?.title, t.displayName, t.statusMessage, "Show on wall"].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel([provider?.title, "Wall agent \(t.displayName)", t.state.label].compactMap { $0 }.joined(separator: ", "))
        .contextMenu { Button("Show on Wall") { model.showOnWall(t.id) } }
    }

    /// A wall agent waiting on the user, in Needs you.
    private func wallRow(_ t: Tile, from chat: HarnessSessionRecord?) -> some View {
        let provider = t.agentProvider
        let source = provider?.title ?? "On the wall"
        return Button { model.showOnWall(t.id) } label: {
            HStack(spacing: 8) {
                if let provider {
                    SidebarAgentMark(icon: .agent(provider)) { stateMark(t.state) }
                } else {
                    RoundedRectangle(cornerRadius: 22 * 0.3, style: .continuous).fill(Color.primary.opacity(0.08))
                        .frame(width: 22, height: 22)
                        .overlay(Image(systemName: "rectangle.on.rectangle.angled").font(.system(size: 10)).foregroundStyle(.secondary))
                        .overlay(alignment: .bottomTrailing) { stateMark(t.state).offset(x: 3, y: 3) }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.displayName).font(.system(size: 13)).lineLimit(1)
                    Text(chat.map { "\(source)  from \($0.displayTitle)" } ?? source)
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.forward").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
            .padding(.leading, 8).padding(.trailing, 10).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([provider?.title, t.displayName, t.statusMessage, "Show on wall"].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel([provider?.title, "Wall agent \(t.displayName) needs you"].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The line from a chat down to one of its wall agents.
private struct TreeElbow: Shape {
    let last: Bool
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + 1, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + 1, y: last ? r.midY : r.maxY))
        p.move(to: CGPoint(x: r.minX + 1, y: r.midY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        return p
    }
}

private struct AgentFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct RemoveAgentAlert: ViewModifier {
    @ObservedObject var model: AppModel

    func body(content: Content) -> some View {
        let a = model.removingAgentID.flatMap { model.harness.agent($0) }
        let chats = a.map { model.harness.sessions(of: $0.id) } ?? []
        let busy = chats.contains { $0.state == .working || $0.state == .waiting }
        content.alert("Remove “\(a?.name ?? "agent")”?",
                      isPresented: Binding(get: { a != nil }, set: { if !$0 { model.removingAgentID = nil } }),
                      presenting: a) { a in
            Button("Remove", role: .destructive) { withAnimation(Motion.when(.snappy)) { model.removeAgent(a.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(chats.isEmpty ? "This can't be undone."
                 : "Its \(chats.count == 1 ? "chat is" : "\(chats.count) chats are") deleted too\(busy ? ", and work in progress stops" : ""). This can't be undone.")
        }
    }
}

/// Archiving a chat that's working stops it: only once the user says so.
struct ArchiveBusyAlert: ViewModifier {
    @Binding var chat: HarnessSessionRecord?
    let model: AppModel

    func body(content: Content) -> some View {
        content.alert("Archive “\(chat?.displayTitle ?? "chat")”?",
                      isPresented: Binding(get: { chat != nil }, set: { if !$0 { chat = nil } }),
                      presenting: chat) { r in
            Button("Archive and Stop") { withAnimation(Motion.when(.snappy)) { _ = model.archiveChat(r.id, stop: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It's still working. Archiving stops it; the conversation stays, and you can pick it up again from Archived.")
        }
    }
}

/// Over an archived chat: it's put away, and how to bring it back.
struct ArchivedBanner: View {
    @ObservedObject var model: AppModel
    let record: HarnessSessionRecord

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "archivebox").foregroundStyle(.secondary)
            Text("\(record.archivedLabel?.capitalizedFirst ?? "Archived"). Sending a message brings it back.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            Button("Unarchive") { withAnimation(Motion.when(.snappy)) { model.unarchiveChat(record.id) } }
                .buttonStyle(.action(.secondary)).controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 7)
        .background(Color.primary.opacity(0.04))
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
    }
}

struct DeleteChatAlert: ViewModifier {
    @Binding var chat: HarnessSessionRecord?
    let model: AppModel

    func body(content: Content) -> some View {
        content.alert("Delete “\(chat?.displayTitle ?? "chat")”?",
                      isPresented: Binding(get: { chat != nil }, set: { if !$0 { chat = nil } }),
                      presenting: chat) { r in
            Button("Delete", role: .destructive) { withAnimation(Motion.when(.snappy)) { model.deleteChat(r.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text(r.state == .working || r.state == .waiting
                 ? "It's still working; deleting stops it. The conversation is removed from Pitwall."
                 : "The conversation is removed from Pitwall. This can't be undone.")
        }
    }
}

// MARK: Chat

struct LiveReply: View {
    @ObservedObject var output: HarnessSession.LiveOutput
    var preview = false

    var body: some View {
        if !output.text.isEmpty {
            if preview {
                if !output.thinking { Text(output.text).textSelection(.enabled) }
            } else if output.thinking {
                ThinkingView(text: output.text, live: true)
            } else {
                MessageText(text: output.text, streaming: true)
            }
        }
    }
}

/// Keep following even when the live row is offscreen in the lazy stack.
private struct FollowLiveReply: ViewModifier {
    @ObservedObject var output: HarnessSession.LiveOutput
    let follow: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: output.text.count / 40) { _, _ in follow() }
    }
}

private struct ChatActivity: View {
    @ObservedObject var session: HarnessSession
    @ObservedObject var output: HarnessSession.LiveOutput
    let tint: Color

    var body: some View {
        if let activity = session.activity {
            ActivityBar(activity: activity, tint: tint, tokens: output.tokens,
                        persistent: session.turnEffort == "persistent", connectors: session.connectors,
                        jump: { session.revealTool = $0 })
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct ChatPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    @State private var draft = ""
    @State private var history = PromptHistory()
    @State private var focused = false
    @StateObject private var mentions = MentionPicker()
    @State private var submittedAt = Date.distantPast
    /// Items from here on arrived while the chat was open (they animate in).
    @State private var floor: Int
    /// Pinned to the bottom (new output scrolls into view) until you scroll up.
    @State private var atBottom = true
    /// Files to send with the next message (copies in the chat's folder).
    @State private var files: [URL]
    @StateObject private var voice = VoiceDraft()
    let composerWidth: CGFloat
    let compactLoadout: Bool
    let place: ChatPlace
    @State private var reading = ReadingPlace()
    @State private var showCompactLoadout = false
    private func dictate() {
        let before = draft
        voice.start { text in draft = before + (before.isEmpty ? "" : " ") + text }
    }
    /// The `/` menu: skills and commands, and Pitwall's own.
    @StateObject private var slashCatalog = SlashCatalog()
    @State private var slashIndex = 0
    @State private var slashDismissed = false
    /// Why a Pitwall command didn't run ("No model …"), shown in place of the key hints.
    @State private var slashNote: String?

    init(model: AppModel, session: HarnessSession, width: CGFloat, compactLoadout: Bool = false, place: ChatPlace = ChatPlace()) {
        self.compactLoadout = compactLoadout
        self.place = place
        self.model = model
        self.session = session
        composerWidth = width
        _floor = State(initialValue: session.items.count)
        _draft = State(initialValue: session.record?.draft ?? "")
        _files = State(initialValue: session.pendingFiles)
    }

    private func attach(_ urls: [URL]) {
        let new = urls.filter { u in !files.contains(u) }
        guard !new.isEmpty else { return }
        withAnimation(Motion.when(.snappy)) { files += new }
        session.pendingFiles = files
        focused = true
    }

    /// Keeps the unsent text with the chat, so it's there when you come back.
    private func saveDraft() {
        let d = draft.isEmpty ? nil : draft
        guard session.record != nil, session.record?.draft != d else { return }
        session.updateRecord { $0.draft = d }
    }

    private func focusComposer() {
        guard !focused, model.activeSide == place.side, !place.covered,
              model.settingsSection == nil, model.board.currentMode == .harness else { return }
        focused = true
    }

    private var active: Bool { !place.paired || model.activeSide == place.side }
    private var inset: CGFloat { composerWidth < 450 ? 12 : 28 }

    var body: some View {
        let record = session.record
        let agent = session.agent
        VStack(spacing: 0) {
            header(record, agent)
            Divider().opacity(0.5)
            if let record, record.isArchived { ArchivedBanner(model: model, record: record) }
            ScrollViewReader { proxy in
                ScrollView {
                    if session.loaded {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if let transfer = record?.transfer {
                                DisclosureGroup("Continued from “\(transfer.title)”") {
                                    Text(transfer.context).textSelection(.enabled).font(.callout)
                                    Button("Open original") { model.selectSession(transfer.source) }
                                        .disabled(model.harness.session(transfer.source) == nil)
                                }.foregroundStyle(.secondary)
                            }
                            if session.hasOlder { EarlierMessages(session: session) }
                            ForEach(session.transcriptRows) { item in
                                // Give LazyVStack one child per ID. Otherwise scrollTo
                                // evaluates every message to count the conditional views.
                                VStack(alignment: .leading, spacing: 0) {
                                    ChatItemView(item: item, session: session, annotated: { _, copy in attach([copy]) })
                                }
                                    .contextMenu {
                                        if case .assistant(let text) = item.kind {
                                            Button("Quote in reply") {
                                                var quote = text
                                                if let view = model.controller?.canvas.window?.firstResponder as? NSTextView,
                                                   view.selectedRange().length > 0 {
                                                    let selected = (view.string as NSString).substring(with: view.selectedRange())
                                                    if text.contains(selected) { quote = selected }
                                                }
                                                draft += (draft.isEmpty ? "" : "\n") + "> " + quote.replacingOccurrences(of: "\n", with: "\n> ") + "\n"
                                                focused = true
                                            }
                                        }
                                        MessageMenu(item: item, session: session)
                                    }
                                    .arrive(item.id, in: session, eligible: item.arrives && (session.position(of: item.id) ?? 0) >= floor)
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("transcript")) } action: { reading.measure(item.id, $0) }
                                    .onDisappear { reading.measure(item.id, nil) }
                                    .id(item.id)
                            }
                            ForEach(session.shellRuns) { run in
                                ShellRunCard(run: run, session: session, agentName: agent?.name ?? "the agent").id(run.id)
                            }
                            LiveReply(output: session.live).id("live")
                            Color.clear.frame(height: 8).id("bottom")
                        }
                        .padding(.horizontal, inset).padding(.vertical, 20)
                        .frame(maxWidth: 820)
                        .frame(maxWidth: .infinity)
                    }
                }
                .coordinateSpace(.named("transcript"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reading.height = $0 }
                .onChange(of: composerWidth) { _, _ in if !atBottom { reading.hold(proxy) } }
                .background(ScrollWatch { reading.letGo() })
                .overlay {
                    if !session.loaded { ChatLoadingView() }
                }
                .onChange(of: session.loaded) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .modifier(StickToBottom(stuck: $atBottom) { proxy.scrollTo("bottom", anchor: .bottom) })
                .onChange(of: atBottom, initial: true) { _, on in session.pinned = on; if on { reading.letGo() } }
                .modifier(LoadEarlier(session: session, reading: !atBottom, proxy: proxy))
                .onChange(of: session.items.count) { _, _ in
                    guard session.loaded else { return }
                    // Sending something pins the chat again.
                    if case .user? = session.items.last?.kind { atBottom = true }
                    if atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: session.shellRuns.map(\.id)) { _, _ in
                    atBottom = true
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .modifier(FollowLiveReply(output: session.live) {
                    if session.loaded && atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
                })
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: session.revealTool, initial: true) { _, target in
                    guard let target else { return }
                    if session.loaded, session.position(of: target) == nil, session.hasOlder {
                        session.revealTool = nil
                        session.loadOlder(all: true) { if session.position(of: target) != nil { session.revealTool = target } }
                        return
                    }
                    atBottom = false
                    reading.letGo()
                    session.revealTool = nil
                    DispatchQueue.main.async { proxy.scrollTo(target, anchor: .center) }
                }
                .overlay(alignment: .bottom) {
                    if session.loaded && !atBottom {
                        Button {
                            atBottom = true
                            withAnimation(Motion.when(Motion.ease(0.28))) { proxy.scrollTo("bottom", anchor: .bottom) }
                        } label: {
                            Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color(ns: Theme.tile)))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12)))
                                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain).help("Scroll to the latest").accessibilityLabel("Scroll to bottom")
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .animation(Motion.when(Motion.ease(0.18)), value: atBottom)
            }
            .transcriptLinks(session)
            .frame(minHeight: 60)
            // What's waiting for you, and its buttons, get their height before the transcript.
            composer(record, agent).layoutPriority(1)
        }
        .environment(\.beside, place.beside)
        .environment(\.answerKeys, model.takesAnswerKeys(place))
        .onAppear { model.readers[place.side] = reading; focusComposer() }
        .onChange(of: model.harnessFocusToken) { _, _ in focusComposer() }
        .onChange(of: focused) { _, on in
            if on, place.paired, !place.covered, model.focusedSide != place.side { model.focusedSide = place.side }
        }
        .onDisappear {
            voice.stop(cancel: true)
            saveDraft()
            session.pendingFiles = files
        }
        .modifier(ComposerAttachments(model: model, chat: session.id, focused: $focused, attach: attach))
        .modifier(AnnotatesImages(chat: session.id, attach: attach))
        // Saved a moment after typing stops too, so quitting doesn't lose it.
        .task(id: draft) {
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { saveDraft() }
        }
    }

    private func header(_ r: HarnessSessionRecord?, _ a: HarnessAgent?) -> some View {
        HStack(spacing: 12) {
            if r?.delegation != nil, let a {
                PickerIcon.engine(a.engine).image(size: 22).frame(width: 30, height: 30)
            } else {
                AgentAvatar(agent: a, size: 30)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(r?.displayTitle ?? "Chat").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text([a?.name, r?.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath }].compactMap { $0 }.joined(separator: "  "))
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if composerWidth >= 610, let id = r?.delegation?.parentID, let parent = model.harness.session(id) {
                Button { model.selectSession(id) } label: {
                    Label("Reports to \(parent.displayTitle)", systemImage: "arrow.turn.up.left")
                        .font(.system(size: 11.5)).lineLimit(1).frame(maxWidth: 190, alignment: .trailing)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Open \(parent.displayTitle). This chat sends its final replies there.")
            }
            chip {
                if session.loaded { Circle().fill(Color(ns: Theme.color(for: session.state))).frame(width: 7, height: 7) }
                Text(session.loaded ? (session.running || session.state != .idle ? session.state.label : "Asleep") : "Opening")
            }
            if composerWidth >= 560, let c = session.costUSD, c >= 0.005 { chip { Text(String(format: "$%.2f", c)).monospacedDigit() } }
            if composerWidth >= 510, let p = session.contextPct {
                chip {
                    ContextRing(pct: p).frame(width: 12, height: 12)
                    Text("\(p)%").monospacedDigit()
                }
                .help("Context used")
            }
            if let tid = session.wallTile {
                Button { model.showOnWall(tid) } label: {
                    Label("On the wall", systemImage: "rectangle.on.rectangle").font(.system(size: 11.5))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("This conversation is running in a terminal on the wall")
            }
            ConversationActions(model: model, session: session, draft: $draft)
            let showingLoadout = compactLoadout ? showCompactLoadout : model.loadoutOpen && model.panel != .insights && model.inspection?.owner != session.id
            Button {
                if model.panel == .insights { model.panel = nil }
                model.inspection = nil
                if compactLoadout { showCompactLoadout.toggle() }
                else { model.loadoutOpen = !showingLoadout }
            } label: {
                Image(systemName: "sidebar.right").font(.system(size: 13))
                    .foregroundStyle(showingLoadout ? Color.primary : Color.secondary)
                    .frame(width: 28, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(showingLoadout ? 0.08 : 0)))
            }
            .buttonStyle(.plain).help(showingLoadout ? "Hide loadout" : "Show loadout")
            .accessibilityLabel("Loadout")
            .popover(isPresented: $showCompactLoadout, arrowEdge: .bottom) {
                LoadoutPanel(model: model, session: session).frame(height: 430)
            }
            if place.side == .side { SideButtons(model: model, narrow: place.narrow) }
        }
        .padding(.leading, composerWidth < 450 ? 14 : 20).padding(.trailing, place.side == .side ? 10 : 16)
        .frame(height: 56)
    }

    private func chip<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 6, content: c)
            .font(.system(size: 12))
            .padding(.horizontal, 10).frame(height: 24)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .foregroundStyle(.secondary)
    }

    private func composer(_ r: HarnessSessionRecord?, _ a: HarnessAgent?) -> some View {
        let busy = session.loaded && (session.state == .working || session.state == .waiting)
        // `!` at the start runs a shell command instead of messaging the agent.
        let shell = draft.hasPrefix("!") && files.isEmpty
        let pink = Color(ns: Theme.shell)
        return VStack(spacing: 4) {
            if session.loaded { ChildRequests(model: model, parent: session.id, beside: place.beside) }
            if busy {
                ChatActivity(session: session, output: session.live, tint: AgentAvatar.color(a))
            }
            if session.loaded, let err = session.lastError {
                errorTab(err).zIndex(0)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !session.queued.isEmpty {
                QueueTray(session: session, edit: { i in
                    // Back into the composer to change it.
                    let parts = Attachments.split(session.queued[i])
                    let t = Attachments.presentation(parts).text
                    session.dropQueued(i)
                    attach(parts.files.map { URL(fileURLWithPath: $0) })
                    if !t.isEmpty { draft = draft.isEmpty ? t : t + "\n" + draft }
                    focused = true
                })
                .zIndex(0)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            VStack(alignment: .leading, spacing: 8) {
                if !files.isEmpty {
                    AttachmentStrip(files: files.map(\.path), removable: { i in
                        withAnimation(Motion.when(.snappy)) { _ = files.remove(at: i) }
                        session.pendingFiles = files
                    }, thumb: 56, chat: session.id, annotated: { source, copy in
                        if let i = files.firstIndex(of: source) { files[i] = copy; session.pendingFiles = files }
                        focused = true
                    })
                    .padding(.top, 4)
                }
                if !mentionChoices.isEmpty {
                    MentionMenu(choices: mentionChoices, selected: min(mentions.index, mentionChoices.count - 1)) { mentions.pick($0, &draft); focused = true }
                        .task(id: session.record?.cwd) { await mentions.loadFiles(session.record?.cwd) }
                } else if focused, let (engine, _) = ComposerMentions.destination(draft) {
                    Label("Delegate to \(engine.label) in a new worktree", systemImage: "arrow.triangle.branch").font(.caption).foregroundStyle(.secondary)
                }
                if let issue = voice.issue { Text(issue).foregroundStyle(.secondary).font(.caption) }
                if showSlash {
                    SlashMenu(commands: slashMatches, selected: min(slashIndex, slashMatches.count - 1), onPick: completeSlash)
                        .padding(.bottom, 6)
                }
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text("Message \(a?.name ?? "the agent")…").foregroundStyle(.tertiary).padding(.top, ComposerTextView.inset).allowsHitTesting(false)
                    }
                    ComposerField(text: $draft, focused: $focused,
                                  font: shell ? .monospacedSystemFont(ofSize: 13.5, weight: .regular) : .systemFont(ofSize: 14),
                                  color: shell ? Theme.shell : .labelColor,
                                  label: shell ? "Shell command" : "Message",
                                  caret: { if mentions.caret != $0 { mentions.caret = $0 } }, onKey: composerKey)
                        .onChange(of: draft) { _, text in
                            slashIndex = 0
                            slashNote = nil
                            mentions.changed(text)
                            if !text.hasPrefix("/") { slashDismissed = false }
                            if text == "/" { slashCatalog.refresh(repo: session.record?.cwd) }
                        }
                }
                .font(.system(size: shell ? 13.5 : 14, design: shell ? .monospaced : .default))
                if composerWidth < 610 {
                    HStack(spacing: 6) {
                        loadoutMenu(r, a)
                        Spacer(minLength: 0)
                    }
                }
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        Button(action: { Attachments.chooseFiles(chat: session.id, attach: attach) }) { ComposerIcon(symbol: "paperclip") }
                            .buttonStyle(.plain).help("Attach files, images or videos (or paste or drop them)")
                            .accessibilityLabel("Attach")
                        PromptExtras(session: session, draft: $draft, files: $files)
                    }
                    .padding(.leading, -6)   // the icons line up with the text above, not their click areas
                    if composerWidth >= 610 { loadoutMenu(r, a).layoutPriority(1) }
                    EnvironmentPill(session: session, root: model.board.root, compact: composerWidth < 410)
                    Spacer(minLength: 0)
                    if shell {
                        Text("⏎ run in \(((r?.cwd ?? "~") as NSString).lastPathComponent)  output goes to \(a?.name ?? "the agent")")
                            .font(.system(size: 11)).foregroundStyle(pink.opacity(0.8)).lineLimit(1)
                    } else if session.loaded, let note = slashNote {
                        Text(note).font(.system(size: 11)).foregroundStyle(Color(ns: Theme.amberText)).lineLimit(1)
                    }
                    if !shell {
                        Button {
                            if voice.active { voice.stop() } else { dictate() }
                        } label: {
                            ComposerIcon(symbol: voice.active ? "stop.circle.fill" : "mic", color: voice.active ? .red : .secondary)
                        }
                        .buttonStyle(.plain).help("Dictate on this Mac  Hold ⌥Space")
                        .accessibilityLabel(voice.active ? "Stop dictating" : "Dictate")
                    }
                    mainButton(busy: busy, shell: shell, pink: pink)
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(ns: Theme.tile)))
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(pink.opacity(shell ? 0.07 : 0)).allowsHitTesting(false))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(shell ? pink.opacity(focused ? 0.7 : 0.45) : focused && place.paired ? Color(ns: Theme.blue).opacity(0.7)
                              : Color.primary.opacity(focused ? 0.16 : 0.08), lineWidth: shell ? 1.5 : 1))
            .animation(Motion.when(Motion.ease(0.15)), value: shell)
            .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
            .zIndex(1)
        }
        .padding(.horizontal, composerWidth < 450 ? 12 : 28).padding(.bottom, 18).padding(.top, 6)
        .animation(.spring(duration: 0.3, bounce: 0.15), value: busy)
        .animation(Motion.when(.spring(duration: 0.35, bounce: 0.18)), value: session.lastError)
        .animation(Motion.when(.spring(duration: 0.3, bounce: 0.12)), value: session.queued)
        .frame(maxWidth: 876)
        .frame(maxWidth: .infinity)
    }

    /// A problem with the chat, as a glass tab tucked behind the top of the composer.
    private func errorTab(_ err: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12)).foregroundStyle(Color(ns: Theme.red))
            // A fixed colour: glass would pick a vibrant one from whatever is behind it.
            Text(err).font(.system(size: 12))
                .foregroundStyle(Color(ns: Theme.dynamic(light: Theme.hex(0x1D1F23), dark: Theme.hex(0xE8E9EC))))
                .lineLimit(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if err == HarnessSession.oldDaemonMessage {
                Button("Restart") { AppModel.restartDaemonAndRelaunch() }
                    .buttonStyle(.action(.primary))
                    .help("Restart Pitwall's background service")
            }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 10 + 16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(ns: Theme.red).opacity(0.10)))
        .pitwallGlass(cornerRadius: 14)
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(ns: Theme.red).opacity(0.28)))
        .padding(.horizontal, 12)
        .padding(.bottom, -16 - 4) // under the composer's top edge (and the stack's spacing)
    }

    /// One button: sends, queues while the agent works, or stops it when there's nothing written.
    private func mainButton(busy: Bool, shell: Bool, pink: Color) -> some View {
        let written = !files.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stops = busy && !written
        let (symbol, label, help): (String, String, String) =
            stops ? ("stop.fill", "Stop", "Stop (⌘.)")
            : shell ? ("play.fill", "Run", "Run (⏎)")
            : busy ? ("text.append", "Queue", "Queue for when it's done (⏎). \(session.engine.kind == .codex ? "Steer" : "Interrupt") with it now (⌘⏎)")
            : ("arrow.up", "Send", "Send (⏎)")
        let on = stops || written
        return Button {
            guard stops else { submit(); return }
            // A double click on Queue mustn't stop the agent.
            if Date().timeIntervalSince(submittedAt) > 0.6 { session.interrupt() }
        } label: {
            Image(systemName: symbol).font(.system(size: stops || shell ? 10 : 12, weight: .bold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .background(Circle().fill(stops ? Color(ns: Theme.red) : !on ? Color.secondary.opacity(0.4) : shell ? pink : Color(ns: Theme.blue)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).disabled(!session.loaded || !on).help(help).accessibilityLabel(label)
        .animation(Motion.when(Motion.ease(0.15)), value: symbol)
        .background {
            // ⌘. stops it while a message is being written too.
            if busy && active { Button("") { session.interrupt() }.keyboardShortcut(".", modifiers: .command).opacity(0).accessibilityHidden(true) }
        }
    }

    private func loadoutMenu(_ r: HarnessSessionRecord?, _ a: HarnessAgent?) -> some View {
        let e = session.engine
        let model = session.chosenModel
        let effort = session.chosenEffort
        let perm = session.chosenPermissionMode ?? e.permissionModes.first?.id ?? "default"
        let resolved = session.loaded ? session.model : r?.model
        let current = e.models.first { $0.id == (model ?? resolved) }
            ?? (model == nil && resolved == nil ? e.models.first { $0.isDefault } : nil)
        // The alias the user picked, with the version it runs ("Haiku 5.5").
        let running = Self.prettyModel(resolved)
        let displayName = current.flatMap { c in running.flatMap { $0.lowercased().hasPrefix(c.label.lowercased()) ? $0 : nil } ?? c.label }
            ?? Self.prettyModel(model) ?? running ?? "Default model"
        let modelLabel = displayName.replacingOccurrences(of: "(?<=\\d)-(?=[A-Z])", with: " ", options: .regularExpression)
        let efforts = e.efforts(for: current?.id ?? model)
        let effortID = effort ?? current?.defaultEffort
        let selectedEffort = efforts.first { $0.id == effortID }
            ?? (effortID == "persistent" ? EngineOption(id: "persistent", label: "Persistent") : nil)
        let busy = session.loaded && (session.state == .working || session.state == .waiting)
        if let local = a?.local {
            // Loadout comes from the agent's local model; edit it in the agent panel.
            return AnyView(HStack(spacing: 5) {
                PickerIcon.ollama.image(size: 15)
                Text(local.displayName).lineLimit(1)
            }
            .font(.system(size: 12)).padding(.horizontal, 9).frame(height: 24)
            .background(Capsule().fill(Color.primary.opacity(0.06))).foregroundStyle(.secondary)
            .help("Runs on this Mac through Ollama. Change it from the agent in the sidebar."))
        }
        return AnyView(HStack(spacing: 6) {
            PickerPill {
                ModelPickerLabel(engine: e.kind, name: modelLabel, effort: selectedEffort)
            } content: { close in
                VStack(spacing: 0) {
                    ModelPicker(engine: e, model: model, effort: effort, resolved: resolved, busy: busy,
                                setModel: { session.setModel($0) }, setEffort: { session.setEffort($0) },
                                speed: session.chosenSpeed, setSpeed: { session.setSpeed($0) }, close: close)
                    Divider()
                    TransferButton(model: self.model, session: session, draft: draft, close: close)
                }.fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityLabel("\(e.kind.label) model \(modelLabel)" + (selectedEffort.map { ", effort \($0.label)" } ?? ""))
            PickerPill {
                Image(systemName: "lock.shield").font(.system(size: 10))
                Text(e.permissionModes.first { $0.id == perm }?.label ?? perm)
            } content: { close in
                PermissionPicker(engine: e, mode: perm, ceiling: session.permissionCeiling, set: { session.setPermissionMode($0) }, close: close)
            }
            .accessibilityLabel("Permissions")
        })
    }

    private func pill(_ t: String, icon: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 10)) }
            Text(t)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
        }
        .font(.system(size: 12))
        .padding(.horizontal, 9).frame(height: 24)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .foregroundStyle(.secondary)
    }

    static func prettyModel(_ id: String?) -> String? {
        guard let id else { return nil }
        if id.lowercased().hasPrefix("gpt-") {
            return id.split(separator: "-").map { part in
                part.lowercased() == "gpt" ? "GPT" : part.capitalized
            }.joined(separator: " ").replacingOccurrences(of: "GPT ", with: "GPT-")
        }
        // claude-sonnet-5-5 → Sonnet 5.5
        let parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-")
        guard let name = parts.first else { return id }
        let ver = parts.dropFirst().prefix(2).joined(separator: ".")
        return name.capitalized + (ver.isEmpty ? "" : " " + ver)
    }

    private func submit() { submit(interrupt: false) }

    private var mentionChoices: [MentionChoice] {
        focused ? mentions.choices(draft, board: model.board, excluding: session.id) : []
    }

    private func composerKey(_ k: ComposerKey) -> Bool {
        if mentions.key(k, mentionChoices, &draft) { return true }
        switch k {
        case .commandEnter: submit(interrupt: true)
        case .enter:
            // With the `/` menu open, ⏎ completes the highlighted command;
            // typed out in full, ⏎ sends (or runs) it.
            if showSlash, let c = selectedSlash, c.name.lowercased() != slashQuery?.lowercased() { completeSlash(c) }
            else { submit() }
        case .tab:
            guard showSlash, let c = selectedSlash else { return false }
            completeSlash(c)
        case .escape:
            guard showSlash else { return model.escapeSide() }
            slashDismissed = true
        // The `/` menu when it's open, else earlier prompts while the composer is empty or shows one.
        case .up, .down:
            if showSlash {
                let n = slashMatches.count
                let i = min(slashIndex, n - 1)
                slashIndex = k == .down ? (i + 1) % n : (i - 1 + n) % n
                return true
            }
            let entries = PromptHistory.entries(session.items)
            // Older prompts are on their way before the last one here shows.
            if k == .up, let i = history.index, i + 4 >= entries.count { session.loadOlder() }
            guard let next = k == .up ? history.up(draft: draft, entries: entries) : history.down(draft: draft, entries: entries) else { return false }
            draft = next
        case .dictate: dictate()
        case .dictateEnd:
            guard voice.active else { return false }
            voice.stop()
        }
        return true
    }

    // MARK: `/` commands

    private var slashQuery: String? {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return nil }
        return String(draft.dropFirst())
    }

    private var slashMatches: [SlashCommand] {
        slashQuery.map { SlashCommands.matches($0, in: HarnessSlash.commands(for: session, loaded: slashCatalog.commands)) } ?? []
    }

    private var showSlash: Bool { focused && !slashDismissed && !slashMatches.isEmpty }

    private var selectedSlash: SlashCommand? {
        let m = slashMatches
        return m.isEmpty ? nil : m[min(slashIndex, m.count - 1)]
    }

    private func completeSlash(_ c: SlashCommand) {
        // Pitwall's commands without an argument run right away.
        if c.source == .app, c.argumentHint == nil, let act = HarnessSlash.action("/" + c.name, engine: session.engine, model: session.chosenModel) {
            runSlash(act)
            return
        }
        draft = "/" + c.name + " "
        focused = true
    }

    private func runSlash(_ act: HarnessSlash.Action) {
        if case .invalid(let why) = act { slashNote = why; return }
        draft = ""
        saveDraft()
        history.reset()
        switch act {
        case .workflow(let name):
            model.workflowChoice = name.isEmpty ? nil : name
            model.showSettings(.workflows)
        case .newChat: model.beginChat(agentID: session.record?.agentID)
        case .fork:
            if let last = session.items.last, let id = session.fork(at: last.id) { model.selectSession(id) }
            else { slashNote = "Nothing to fork yet: wait for the turn to finish" }
        case .archive:
            withAnimation(Motion.when(.snappy)) {
                if !model.archiveChat(session.id) { slashNote = "Still working: stop it first (⌘.), or archive from the sidebar" }
            }
        case .setModel(let m): session.setModel(m)
        case .setEffort(let e): session.setEffort(e)
        case .invalid: break
        }
    }

    private func submit(interrupt: Bool) {
        guard session.loaded else { return }
        submittedAt = Date()
        voice.stop(cancel: true)
        history.reset()
        if draft.hasPrefix("!") && files.isEmpty {
            let cmd = draft.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return }
            draft = ""
            saveDraft()
            session.runShell(cmd)
            return
        }
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !files.isEmpty else { return }
        if files.isEmpty, let act = HarnessSlash.action(typed, engine: session.engine, model: session.chosenModel) {
            runSlash(act)
            return
        }
        if let (provider, request) = ComposerMentions.destination(typed) {
            guard let cwd = session.record?.cwd, let wt = model.controller?.makeWorktree(task: request, in: cwd) else {
                slashNote = "Choose a Git repository for delegation"
                return
            }
            guard model.startRelated(to: session, provider: provider, cwd: wt.path, task: Attachments.compose(request, files), context: false) != nil else { return }
            draft = ""; files = []; session.pendingFiles = []; saveDraft()
            return
        }
        let t = Attachments.compose(typed, files)
        draft = ""
        files = []
        session.pendingFiles = []
        saveDraft()
        if interrupt { session.interruptAndSend(t) } else { session.send(t) }
    }
}

struct ContextRing: View {
    let pct: Int
    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.15), lineWidth: 2)
            Circle().trim(from: 0, to: CGFloat(pct) / 100).stroke(Color(ns: pct > 80 ? Theme.amber : Theme.blue), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

struct MessageText: View {
    @Environment(\.chatDirectory) private var directory
    let text: String
    /// Still arriving: a blinking caret follows the text.
    var streaming = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { i, block in
                switch block {
                case .prose(let p):
                    Self.prose(Self.render(p, directory: directory))
                case .heading(let level, let t):
                    Text(Self.render(t, directory: directory))
                        .font(.system(size: level == 1 ? 20 : level == 2 ? 17 : level == 3 ? 15 : 14, weight: level <= 2 ? .bold : .semibold))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, i == 0 ? 0 : (level <= 2 ? 6 : 2))
                case .list(let items):
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Self.marker(item)
                                Self.prose(Self.render(item.text, directory: directory))
                            }
                            .padding(.leading, CGFloat(item.indent) * 18)
                        }
                    }
                case .quote(let q):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.18)).frame(width: 3)
                        Self.prose(Self.render(q, directory: directory)).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case .rule:
                    Divider().padding(.vertical, 4)
                case .table(let header, let rows):
                    MarkdownTable(header: header, rows: rows)
                case .code(let lang, let code):
                    CodeBlock(language: lang, code: code)
                }
            }
            if streaming { Caret().padding(.top, -6) }
        }
    }

    private static func prose(_ a: AttributedString) -> some View {
        Text(a)
            .font(.system(size: 14))
            .lineSpacing(3)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private static func marker(_ item: ListItem) -> some View {
        switch item.marker {
        case .bullet:
            Text(item.indent == 0 ? "•" : "◦").font(.system(size: 14)).foregroundStyle(.secondary).frame(minWidth: 10)
        case .number(let n):
            Text("\(n).").font(.system(size: 14).monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 18, alignment: .trailing)
        case .task(let done):
            Image(systemName: done ? "checkmark.square.fill" : "square").font(.system(size: 13))
                .foregroundStyle(done ? Color(ns: Theme.blue) : .secondary)
        }
    }

    struct ListItem: Equatable {
        enum Marker: Equatable { case bullet, number(Int), task(Bool) }
        var indent: Int
        var marker: Marker
        var text: String
    }

    enum Block: Equatable {
        case prose(String), code(language: String?, String)
        case heading(Int, String), list([ListItem]), quote(String), rule
        case table(header: [String], rows: [[String]])
    }

    /// Markdown blocks: ``` fences (an unclosed one, still streaming, runs to
    /// the end), headings, lists, quotes, rules and tables; the rest is prose
    /// with inline markdown.
    static func blocks(_ s: String) -> [Block] {
        var out: [Block] = []
        var prose: [Substring] = []
        var quote: [Substring] = []
        var items: [ListItem] = []
        var table: (header: [String], rows: [[String]])?
        var code: [Substring]?
        var lang: String?
        func flush() {
            let p = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !p.isEmpty { out.append(.prose(p)) }
            prose = []
            if !quote.isEmpty { out.append(.quote(quote.joined(separator: "\n"))); quote = [] }
            if !items.isEmpty { out.append(.list(items)); items = [] }
            if let t = table { out.append(.table(header: t.header, rows: t.rows)); table = nil }
        }
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count {
            let line = lines[i]
            defer { i += 1 }
            let t = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if t.hasPrefix("```") {
                    out.append(.code(language: lang, code!.joined(separator: "\n")))
                    code = nil
                } else {
                    code?.append(line)
                }
                continue
            }
            if t.hasPrefix("```") {
                flush()
                let l = t.dropFirst(3).trimmingCharacters(in: .whitespaces)
                lang = l.isEmpty ? nil : l
                code = []
                continue
            }
            if t.isEmpty { flush(); continue }
            // A table row continues a table.
            if table != nil, t.hasPrefix("|") || t.contains("|") {
                table!.rows.append(Self.cells(t))
                continue
            }
            // A table starts with a header row and a |---|---| line.
            if t.contains("|"), i + 1 < lines.count, Self.isTableRule(lines[i + 1]) {
                flush()
                table = (Self.cells(t), [])
                i += 1
                continue
            }
            if let h = Self.heading(t) { flush(); out.append(.heading(h.0, h.1)); continue }
            if Self.isRule(t) { flush(); out.append(.rule); continue }
            if t.hasPrefix(">") {
                if !prose.isEmpty || !items.isEmpty || table != nil { flush() }
                quote.append(Substring(t.dropFirst().drop { $0 == " " }))
                continue
            }
            if let item = Self.listItem(line) {
                if !prose.isEmpty || !quote.isEmpty || table != nil { flush() }
                items.append(item)
                continue
            }
            // A wrapped line of the item above, or more of the quote.
            if !items.isEmpty, line.first == " " || line.first == "\t" {
                items[items.count - 1].text += " " + t
                continue
            }
            if !quote.isEmpty { quote.append(Substring(t)); continue }
            if !items.isEmpty { flush() }
            prose.append(line)
        }
        if let c = code { out.append(.code(language: lang, c.joined(separator: "\n"))) }
        flush()
        return out
    }

    private static func heading(_ t: String) -> (Int, String)? {
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = t.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }   // "## Title ##"
        return (hashes, text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ t: String) -> Bool {
        let c = t.filter { $0 != " " }
        guard c.count >= 3, let f = c.first, "-*_".contains(f) else { return false }
        return c.allSatisfy { $0 == f }
    }

    private static func listItem(_ line: Substring) -> ListItem? {
        let spaces = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let t = line.drop { $0 == " " || $0 == "\t" }
        var marker: ListItem.Marker
        var rest: Substring
        if let f = t.first, "-*+".contains(f), t.dropFirst().first == " " {
            marker = .bullet
            rest = t.dropFirst(2)
        } else {
            let digits = t.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count < 10, let n = Int(digits) else { return nil }
            let after = t.dropFirst(digits.count)
            guard let d = after.first, d == "." || d == ")", after.dropFirst().first == " " else { return nil }
            marker = .number(n)
            rest = after.dropFirst(2)
        }
        if marker == .bullet, rest.hasPrefix("[ ] ") || rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
            marker = .task(rest.dropFirst().first != " ")
            rest = rest.dropFirst(4)
        }
        return ListItem(indent: min(spaces / 2, 4), marker: marker, text: rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isTableRule(_ line: Substring) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-"), t.contains("|") || t.hasPrefix(":") || t.hasPrefix("-") else { return false }
        return t.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ t: String) -> [String] {
        var row = t
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func render(_ s: String, directory: URL? = nil) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var text = try? AttributedString(markdown: s, options: options) else { return AttributedString(s) }
        // Convert local paths before Text handles the click. A bare path (even
        // an absolute one) is not a file URL and gives Launch Services error -50.
        for (link, range) in text.runs[\.link] {
            guard let link, link.scheme == nil, link.host == nil, !link.path.isEmpty else { continue }
            let path = (link.path as NSString).expandingTildeInPath
            guard path.hasPrefix("/") || directory != nil else { continue }
            let file = URL(fileURLWithPath: path, isDirectory: false, relativeTo: directory)
            text[range].link = file.absoluteURL.standardizedFileURL
        }
        return text
    }
}

/// A markdown table: a header row, hairlines between rows, and a sideways
/// scroll when it's wider than the chat.
struct MarkdownTable: View {
    @Environment(\.chatDirectory) private var directory
    let header: [String]
    let rows: [[String]]

    var body: some View {
        let cols = max(header.count, rows.map(\.count).max() ?? 0)
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                GridRow {
                    ForEach(0..<cols, id: \.self) { c in
                        Text(MessageText.render(c < header.count ? header[c] : "", directory: directory)).fontWeight(.semibold)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(0..<cols, id: \.self) { c in Text(MessageText.render(c < r.count ? r[c] : "", directory: directory)) }
                    }
                }
            }
            .font(.system(size: 13))
            .textSelection(.enabled)
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08)))
    }
}

struct ThinkingView: View {
    let text: String
    var live = false
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(Motion.when(Motion.ease(0.26))) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain").font(.system(size: 11))
                    if live { ShimmerText(text: "Thinking…", color: .secondaryLabelColor) } else { Text("Thought") }
                    Chevron(open: open)
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            if open || live {
                Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(live ? 4 : nil)
                    .padding(.leading, 18)
                    .transition(.opacity)
            }
        }
    }
}

/// The agent sees pixel locations. In the transcript the pin numbers
/// already identify each target, so keep the comments easy to scan.
private struct UserMessageBody: View {
    let text: String
    let files: [String]
    @State private var display: (text: String, notes: [Attachments.FeedbackGroup])?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let display, !display.notes.isEmpty {
                if !display.text.isEmpty { ModelMention.text(display.text) }
                ForEach(display.notes) { group in
                    if files.count > 1 {
                        Text("Attachment \(group.id)").font(.caption).foregroundStyle(.secondary)
                    }
                    if group.comments.isEmpty { Text("Marked on the image").foregroundStyle(.secondary) }
                    ForEach(Array(group.comments.enumerated()), id: \.element.id) { index, note in
                        HStack(alignment: .top, spacing: 6) {
                            CommentNumber(number: index + 1, diameter: 18)
                            Text(verbatim: note.text)
                        }
                    }
                }
            } else {
                ModelMention.text(text)
            }
        }
        .task(id: text) {
            display = nil
            guard !files.isEmpty, text.contains("Feedback on attachment ") else { return }
            let content = await Task.detached { [text, files] in Attachments.presentation((text, files)) }.value
            if !Task.isCancelled { display = content }
        }
    }
}

struct ChatItemView: View {
    let item: ChatItem
    @ObservedObject var session: HarnessSession
    var annotated: ((URL, URL) -> Void)?

    var body: some View {
        switch item.kind {
        case .user(let t) where WallMessage(t) != nil:
            WallMessageCard(message: WallMessage(t)!)
        case .user(let t) where ShellBlock.parse(t) != nil:
            let p = ShellBlock.parse(t)!
            VStack(alignment: .trailing, spacing: 8) {
                ForEach(Array(p.blocks.enumerated()), id: \.offset) { _, b in ShellBlockCard(block: b) }
                if !p.text.isEmpty { ChatItemView(item: ChatItem(id: item.id + "-text", kind: .user(p.text)), session: session) }
            }
        case .user(let t):
            let parts = Attachments.split(ConversationTransfer.visiblePrompt(t))
            HStack {
                Spacer(minLength: 80)
                VStack(alignment: .trailing, spacing: 6) {
                    if !parts.files.isEmpty { AttachmentStrip(files: parts.files, thumb: 120, chat: session.id, annotated: annotated) }
                    if !parts.text.isEmpty {
                        UserMessageBody(text: parts.text, files: parts.files).font(.system(size: 14)).textSelection(.enabled)
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(ns: Theme.blue).opacity(0.14)))
                    }
                }
            }
        case .assistant(let t):
            let aws = AWSCard.suggested(item, in: session)
            MessageText(text: t)
            if !aws.isEmpty { AWSCard(targets: aws, chat: session.id).padding(.top, 10) }
        case .thinking(let t):
            ThinkingView(text: t)
        case .tool(let call):
            // A question replaces its tool row: the card is the call.
            if let q = session.ask(forTool: item.id), q.isQuestion {
                QuestionCard(ask: q, session: session)
            } else if let sub = call.sub, !sub.shell || sub.background {
                SubagentRow(id: item.id, call: call, session: session)
            } else if let p = PhoneCard.sendID(call) {
                PhoneCard(id: p)
            } else if let a = AWSCard.attemptID(call) {
                AWSCard(attemptID: a, chat: session.id)
            } else {
                ToolRow(call: call, ask: session.ask(forTool: item.id), session: session)
            }
        case .ask(let a):
            if !session.isInline(a) {
                if a.isQuestion { QuestionCard(ask: a, session: session) } else { AskCard(ask: a, session: session) }
            }
        case .notice(let t, let isError):
            Label(t, systemImage: isError ? "exclamationmark.triangle" : "info.circle")
                .font(.system(size: 12)).foregroundStyle(isError ? Color(ns: Theme.red) : .secondary)
        case .turnEnd(let s):
            Self.rule(Self.turnLabel(s))
        case .divider(let t):
            Self.rule(t, icon: "slider.horizontal.3")
        }
    }
}

extension ChatItemView {
    static func rule(_ text: String, icon: String? = nil) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 9)) }
                Text(text)
            }
            .font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize()
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
        }
    }

    static func turnLabel(_ s: TurnSummary) -> String {
        var parts = [s.interrupted ? "Stopped" : s.seconds.map { "Done in " + ElapsedText.format(max(1, $0)) } ?? "Done"]
        if let n = s.outputTokens, n > 0 { parts.append(ActivityBar.tokens(n)) }
        return parts.joined(separator: "  ")
    }
}

struct ToolRow: View {
    let call: ToolCall
    /// Its approval, shown in the row while it's open.
    var ask: PermissionAsk?
    @ObservedObject var session: HarnessSession
    @State private var open = false

    private var pending: Bool { ask != nil && ask?.answer == nil }

    private var childChat: String? {
        guard call.name == "mcp__pitwall__start_agent", call.status == .done, let result = call.result,
              let range = result.range(of: "h-[0-9a-f]{8}", options: .regularExpression),
              let child = Store.shared.board(session.boardID)?.harness?.session(String(result[range])),
              child.delegation?.parentID == session.id else { return nil }
        return child.id
    }

    /// The tile a Pitwall tool made (including legacy start_agent calls).
    private var wallTile: String? {
        guard call.name.hasPrefix("mcp__pitwall__"), call.status == .done, let r = call.result,
              ["start_agent", "open", "open_terminal", "watch_command", "wait_for", "follow_pr"].contains(where: { call.name.hasSuffix("__" + $0) }),
              let m = r.range(of: "t-[0-9a-f]{8}", options: .regularExpression) else { return nil }
        return String(r[m])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !pending, let url = call.imageURL(cwd: session.record?.cwd) {
                HStack(spacing: 8) {
                    icon
                    ReadImagePreview(url: url).id(url)
                    trailing
                    if expandable {
                        Button(action: toggleDetails) { Chevron(open: open) }
                            .buttonStyle(.plain).help("Show tool output")
                    }
                }
            } else {
                Button(action: toggleDetails) {
                    HStack(spacing: 8) {
                        icon
                        if let use = ConnectorUse(call, itemID: "") {
                            ConnectorIcon(id: use.id)
                            Text(use.name).font(.system(size: 12, weight: .semibold)).help(call.name)
                        } else {
                            Text(call.name).font(.system(size: 12, weight: .semibold))
                        }
                        Text(call.summary).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        trailing
                        if expandable {
                            Chevron(open: open).foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if pending, let ask { approval(ask) }
            if let childChat {
                HStack {
                    Spacer()
                    Button("Open chat") { AppModel.current?.revealChat(childChat) }
                        .buttonStyle(.action(.secondary))
                }
            } else if let tile = wallTile, Store.shared.findTile(tile) != nil {
                HStack {
                    Spacer()
                    Button("Show on wall") { AppModel.current?.showOnWall(tile) }
                        .buttonStyle(.action(.secondary))
                }
            }
            if open {
                Group {
                    if let d = call.diffs, call.status != .failed {
                        DiffView(diffs: d)
                    } else if let r = call.result {
                        Text(r.prefix(4000)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(ns: Theme.terminalBG)))
                    }
                }
                // Grows in place: the row's edge opens and the content fades in under it.
                .transition(.opacity.animation(Motion.when(Motion.ease(0.18))))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, pending ? 12 : 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(pending ? Color(ns: Theme.dynamic(light: Theme.hex(0xFFF4DE), dark: Theme.hex(0x2B2314))) : Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color(ns: Theme.amber).opacity(pending ? 0.5 : 0)))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .needsHalo(pending, cornerRadius: 10)
        .animation(Motion.when(Motion.ease(0.22)), value: pending)
    }

    private func toggleDetails() {
        guard expandable else { return }
        withAnimation(Motion.when(.spring(duration: 0.3, bounce: 0))) { open.toggle() }
    }

    private var expandable: Bool { call.result?.isEmpty == false || (call.diffs != nil && call.status != .failed) }

    @ViewBuilder private var trailing: some View {
        if pending {
            Text("Needs your OK").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(ns: Theme.amberText))
        } else {
            if ask?.answer == .allowAlways {
                Text("Always allowed").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            if let d = call.diffs, call.status != .failed, !open {
                DiffCounts(added: d.reduce(0) { $0 + $1.added }, removed: d.reduce(0) { $0 + $1.removed })
            }
            if call.status == .running {
                ElapsedText(since: call.startedAt).font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary)
            }
        }
    }

    private func approval(_ ask: PermissionAsk) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // An edit is decided on what it changes.
            if let d = call.diffs {
                DiffView(diffs: d, maxLines: 200)
            } else if ask.summary.count > 60 || ask.summary.contains("\n") {
                // The row truncates; the decision needs the whole command.
                Text(ask.summary).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(ns: Theme.terminalBG)))
            }
            if let d = ask.detail, !d.isEmpty, d != ask.summary {
                Text(d).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            ApprovalBar(ask: ask, session: session)
        }
        .padding(.leading, 22)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    @ViewBuilder private var icon: some View {
        Group {
            if pending {
                ActivityGlyph(phase: .waiting, tint: Color(ns: Theme.amber)).frame(width: 13, height: 13)
            } else {
                switch call.status {
                case .running: ActivityGlyph(phase: .tool, tint: Color(ns: Theme.blue)).frame(width: 13, height: 13)
                case .done: Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(ns: Theme.green))
                case .failed: Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(ns: Theme.red))
                case .denied: Image(systemName: "hand.raised.fill").font(.system(size: 10)).foregroundStyle(Color(ns: Theme.amber))
                }
            }
        }
        .frame(width: 14)
    }
}

struct AskCard: View {
    let ask: PermissionAsk
    @ObservedObject var session: HarnessSession

    var body: some View {
        Group {
            if let a = ask.answer {
                // Decided: the card folds into one line where it stood.
                HStack(spacing: 8) {
                    answered(a)
                    Text(ask.summary).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
                .transition(.opacity)
            } else {
                card.transition(.opacity)
            }
        }
        .animation(Motion.when(Motion.ease(0.22)), value: ask.answer)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color(ns: Theme.amber))
                Text("\(ask.tool) needs your OK").font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            Text(ask.summary).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(ns: Theme.terminalBG)))
            if let d = ask.detail, !d.isEmpty, d != ask.summary {
                Text(d).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if ask.answer == nil {
                ApprovalBar(ask: ask, session: session)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(ns: ask.answer == nil ? Theme.dynamic(light: Theme.hex(0xFFF4DE), dark: Theme.hex(0x2B2314)) : Theme.tile)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(ns: Theme.amber).opacity(ask.answer == nil ? 0.5 : 0.15)))
        .needsHalo(ask.answer == nil, cornerRadius: 14)
    }

    private func answered(_ a: PermissionAsk.Answer) -> some View {
        let (t, c): (String, NSColor) = switch a {
        case .allow: ("Allowed", Theme.green)
        case .allowAlways: ("Always allowed", Theme.green)
        case .deny: ("Denied", Theme.red)
        case .expired: ("Expired", Theme.idle)
        }
        return Label(t, systemImage: a == .deny ? "hand.raised.fill" : a == .expired ? "clock" : "checkmark")
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(ns: c))
    }
}

/// Messages waiting for the agent's turn to end, tucked behind the top of the
/// composer: clearly not sent yet, and each can go now, be edited or dropped.
struct QueueTray: View {
    @ObservedObject var session: HarnessSession
    let edit: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "clock").font(.system(size: 10, weight: .semibold))
                Text(session.queued.count == 1 ? "Queued  sends when this turn ends" : "\(session.queued.count) queued  sent together when this turn ends")
                Spacer()
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            ForEach(Array(session.queued.enumerated()), id: \.offset) { i, text in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    let parts = Attachments.split(text)
                    HStack(spacing: 6) {
                        if !parts.files.isEmpty {
                            Label("\(parts.files.count)", systemImage: "paperclip").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        if let sh = ShellBlock.parse(parts.text) {
                            // A `!` command's output reads as the command, not its tags.
                            Text(sh.blocks.map { "! " + $0.command }.joined(separator: "  "))
                                .font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Color(ns: Theme.shell)).lineLimit(1)
                            if !sh.text.isEmpty { Text(sh.text).font(.system(size: 13)).lineLimit(2).truncationMode(.tail) }
                        } else {
                            Text(parts.text).font(.system(size: 13)).lineLimit(2).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button(session.engine.kind == .codex ? "Steer now" : "Send now") { session.sendQueuedNow(i) }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(ns: Theme.blue))
                        .help(session.engine.kind == .codex ? "Add it to the running turn" : "Stop this turn and send it")
                    Button { edit(i) } label: { Image(systemName: "pencil").font(.system(size: 11)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Edit").accessibilityLabel("Edit queued message")
                    Button { session.dropQueued(i) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Don't send it").accessibilityLabel("Remove queued message")
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            }
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 10 + 16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.horizontal, 12)
        .padding(.bottom, -16 - 4) // under the composer's top edge
    }
}

/// A fenced code block in a message: monospaced, scrolls sideways, copyable.
struct CodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false
    @State private var hover = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(code.isEmpty ? " " : code)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(ns: Theme.terminalBG)))
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 6) {
                if let language, language != "text" {
                    Text(language).font(.system(size: 10, weight: .medium)).foregroundStyle(.tertiary)
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Copy")
                .accessibilityLabel("Copy code")
                .opacity(hover || copied ? 1 : 0)
            }
            .padding(8)
        }
        .onHover { hover = $0 }
    }
}

/// Right-click on a message: copy it, fork the chat from there, or run that
/// turn again with another model.
struct MessageMenu: View {
    let item: ChatItem
    @ObservedObject var session: HarnessSession

    private var text: String? {
        switch item.kind {
        case .user(let t), .assistant(let t), .thinking(let t): return t
        case .tool(let c): return c.summary
        default: return nil
        }
    }

    var body: some View {
        if let text {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        if session.canFork(at: item.id) {
            Button("Fork from here") { session.fork(at: item.id) }
        }
        if session.canRetry(at: item.id) {
            Menu("Retry with") {
                ForEach(session.engine.models.filter { !$0.isOlder }) { m in
                    Button(m.label + (m.id == session.chosenModel ? " (current)" : "")) { session.retry(at: item.id, model: m.id) }
                }
            }
        }
    }
}
