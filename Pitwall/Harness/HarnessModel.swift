import Foundation

/// What a workspace shows: chat-first agents (Harness) or the canvas (Code).
enum WorkspaceMode: String, Codable { case harness, code }

/// The engine a harness agent runs on.
enum EngineKind: String, Codable, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var label: String { self == .claude ? "Claude Code" : "Codex" }
    /// Works on its own, with a safety check on what's risky.
    var autoMode: String { self == .claude ? "auto" : "auto_review" }
    var autoModes: Set<String> { self == .claude ? ["auto"] : ["auto_review", "on-request"] }
}

/// A workspace's harness side, saved with the board.
struct HarnessData: Codable, Equatable {
    var agents: [HarnessAgent] = []
    var sessions: [HarnessSessionRecord] = []
    /// The session open in the chat pane.
    var selectedSessionID: String?
    var firstDraft: FirstDraft?
    /// The workspace's loadout defaults for its agents.
    var defaults: LoadoutFields?
    /// Sidebar sections ("favorites", "recent", "agents") and chats whose
    /// delegated work is folded away.
    var collapsed: [String]?
    /// Chats the user linked so their agents can see and message each other.
    var chatLinks: [ChatPair]?
}

/// Two harness chats on one workspace, linked by the user (either order).
struct ChatPair: Codable, Equatable {
    var a: String
    var b: String
    func involves(_ id: String) -> Bool { a == id || b == id }
    func other(than id: String) -> String? { a == id ? b : (b == id ? a : nil) }
}

/// A persistent persona that owns sessions and the loadout they inherit.
struct HarnessAgent: Codable, Identifiable, Equatable {
    var id: String = "a-" + UUID().uuidString.prefix(8).lowercased()
    var name: String
    var engine: EngineKind = .claude
    var colorIndex: Int = 1
    /// An SF Symbol shown instead of the initials.
    var icon: String?
    /// Loadout. nil = the engine's (or Settings') default.
    var model: String?
    var effort: String?
    var permissionMode: String?
    var instructions: String?
    /// Extra environment for the engine, e.g. a local model server
    /// (ANTHROPIC_BASE_URL for Claude Code, a provider for Codex).
    var env: [String: String]?
    /// Run on a model on this Mac instead of the engine's cloud.
    var local: LocalModel?
    /// Skills, integrations, budget and the rest of the loadout.
    var loadout: LoadoutFields?

    var initials: String {
        let words = name.split(separator: " ")
        let s = words.count > 1 ? String(words[0].prefix(1) + words[1].prefix(1)) : String(name.prefix(2))
        return s.uppercased()
    }
}

/// One conversation of an agent. Its transcript lives in the daemon's log
/// (`chats/<id>.log`); this is what the sidebar needs without opening it.
struct HarnessSessionRecord: Codable, Identifiable, Equatable {
    /// Daemon chat id.
    var id: String = "h-" + UUID().uuidString.prefix(8).lowercased()
    var agentID: String
    var title: String?
    /// The engine's own conversation id (Claude session / Codex thread), for resuming.
    var engineSessionID: String?
    var cwd: String?
    var createdAt = Date()
    var lastActiveAt = Date()
    /// Per-session overrides of the agent's loadout.
    var model: String?
    var effort: String?
    var permissionMode: String?
    var state: AgentState = .idle
    var costUSD: Double?
    var contextPct: Int?
    var preview: String?
    /// Holds a question or approval for the user.
    var needsYou: Bool?
    /// This chat's own loadout overrides beyond model, effort and permissions.
    var loadout: LoadoutFields?
    /// Codex: tokens the thread has used in all (input + output).
    var tokensUsed: Int?
    /// Started as a copy of another chat's conversation (through one of its turns).
    var forkedFrom: ForkPoint?
    /// A task started by another Harness chat in this workspace.
    var delegation: ChatDelegation?
    /// Only the empty chat that created this worktree can discard it.
    var managedWorktree: String?
    var pendingReports: [PendingReport]?
    var snoozedUntil: Date?
    var reviewPending: Bool?
    var stash: [String]?
    var transfer: ConversationTransfer?
    var comparisons: [String]?
    /// Fixed for independent chats and read-only reviews. Ordinary delegations
    /// resolve their limit from the current parent, including after a restart.
    var permissionCeiling: AgentAccess?
    var isSnoozed: Bool {
        state != .waiting && state != .error && needsYou != true && (snoozedUntil ?? .distantPast) > Date()
    }
    /// Moved to a terminal tile on the wall (its id).
    var movedToTile: String?
    /// The paired channel that sent the latest chat message.
    var remoteChannel: String?
    /// Continued from a terminal tile (its name).
    var fromTile: String?
    /// Text typed in the composer but not sent yet.
    var draft: String?
    /// Starred: listed under Favorites in the sidebar.
    var favorite: Bool?
    /// Put away: out of the lists, its engine stopped, everything kept to reopen.
    /// (Deleting is the destructive one.)
    var archivedAt: Date?
    /// The user said a chat Pitwall thought was finished isn't. No suggestion
    /// again until it's active after this.
    var keepAt: Date?

    var displayTitle: String { (title?.isEmpty == false ? title : nil) ?? "New chat" }
    var isArchived: Bool { archivedAt != nil }
}

struct ChatDelegation: Codable, Equatable {
    let parentID: String
    let branch: String?
    /// The daemon log is replayed on reconnect. Only newer results go back.
    var reportedThrough = -1
}

extension HarnessData {
    @discardableResult
    mutating func addAgent(engine: EngineKind) -> String {
        let base = engine == .claude ? "Claude" : "Codex"
        let taken = Set(agents.map(\.name))
        var name = base
        var n = 2
        while taken.contains(name) { name = "\(base) \(n)"; n += 1 }
        let used = Set(agents.map(\.colorIndex))
        let color = (1..<Theme.boardColors.count).first { !used.contains($0) } ?? agents.count
        let a = HarnessAgent(name: name, engine: engine, colorIndex: color)
        agents.append(a)
        return a.id
    }

    /// Use the requested provider, even if the workspace also has a local
    /// agent. Per-task choices belong to the child, never the shared agent.
    mutating func delegate(from parent: String, engine: EngineKind, task: String,
                           cwd: String, branch: String?, model: String?, effort: String?, ceiling: AgentAccess? = nil) -> String? {
        guard session(parent) != nil else { return nil }
        let agentID = agents.first { $0.engine == engine && $0.local == nil }?.id ?? addAgent(engine: engine)
        var child = HarnessSessionRecord(agentID: agentID, title: ClaudeIntegration.name(fromTask: task),
                                         cwd: cwd, model: model, effort: effort, state: .working)
        child.permissionCeiling = ceiling
        child.delegation = ChatDelegation(parentID: parent, branch: branch)
        sessions.append(child)
        return child.id
    }

    func children(of parent: String) -> [HarnessSessionRecord] {
        sessions.filter { !$0.isArchived && $0.delegation?.parentID == parent }
    }

    /// Favorites and requests for input already have their own sections.
    /// If a parent is archived, its active children stay visible as normal chats.
    var sidebarChildren: [String: [HarnessSessionRecord]] {
        let active = activeSessions
        let ids = Set(active.map(\.id))
        var nested: [String: [HarnessSessionRecord]] = [:]
        for chat in active where !chat.isSnoozed && chat.favorite != true && chat.needsYou != true && chat.state != .waiting {
            if let parent = chat.delegation?.parentID, ids.contains(parent) {
                nested[parent, default: []].append(chat)
            }
        }
        return nested
    }

    func relation(from id: String, to peer: HarnessSessionRecord) -> String {
        if peer.delegation?.parentID == id { return "started" }
        if session(id)?.delegation?.parentID == peer.id { return "started you" }
        return chatsLinked(id, peer.id) ? "paired" : "workspace"
    }

    struct Permissions {
        var mode: String?
        var ceiling: AgentAccess?
        var inherited: String?
    }

    /// Resolve from the root down so a grandchild can only inherit the access its
    /// parent actually has. The same calculation serves open and unopened chats.
    func permissions(of id: String, options: WorkspaceOptions) -> Permissions {
        var chain: [(HarnessSessionRecord, EngineKind)] = []
        var seen = Set<String>()
        var next: String? = id
        while let key = next, let record = session(key), let engine = agent(record.agentID)?.engine {
            guard seen.insert(key).inserted else {
                let mode = chain.first?.1 == .claude ? "plan" : "read-only"
                return Permissions(mode: mode, ceiling: .read)
            }
            chain.append((record, engine))
            next = record.delegation?.parentID
        }

        var result = Permissions()
        var parentEngine: EngineKind?
        for (record, engine) in chain.reversed() {
            let explicit = record.permissionMode ?? record.loadout?.permissionMode
            var ceiling = record.permissionCeiling
            var inherited: String?
            if record.delegation != nil {
                // Early previews saved the parent's initial access here. Keep
                // hard read-only restrictions, ignore stale Ask/Auto snapshots.
                if ceiling != .read {
                    ceiling = parentEngine == nil ? .ask : AgentAccess(result.mode)
                }
                if explicit == nil, let parentEngine, let mode = result.mode, parentEngine.autoModes.contains(mode) {
                    inherited = parentEngine == engine ? mode : engine.autoMode
                }
            }
            let a = agent(record.agentID)
            let agentMode = a?.permissionMode ?? a?.loadout?.permissionMode
            let workspaceMode = options.loadout(engine, common: defaults).permissionMode
            let requested = explicit ?? inherited ?? agentMode ?? workspaceMode
            let mode = AgentAccess.bounded(requested, by: ceiling, for: engine)
            result = Permissions(mode: mode, ceiling: ceiling, inherited: mode == inherited ? inherited : nil)
            parentEngine = engine
        }
        return result
    }

    func inheritedPermissionMode(of id: String, options: WorkspaceOptions = .init()) -> String? {
        permissions(of: id, options: options).inherited
    }

    func permissionMode(of id: String, options: WorkspaceOptions = .init()) -> String? {
        permissions(of: id, options: options).mode
    }

    func agent(_ id: String) -> HarnessAgent? { agents.first { $0.id == id } }
    func session(_ id: String) -> HarnessSessionRecord? { sessions.first { $0.id == id } }

    /// Chats linked to this one that still exist.
    func linkedChats(of id: String) -> [HarnessSessionRecord] {
        (chatLinks ?? []).compactMap { $0.other(than: id) }.compactMap { session($0) }
    }

    func chatsLinked(_ x: String, _ y: String) -> Bool {
        x != y && (chatLinks ?? []).contains { $0.involves(x) && $0.involves(y) }
    }

    /// Links (or, with `on: false`, unlinks) two chats of this workspace.
    /// Returns an error when that can't be done.
    @discardableResult
    mutating func setChatLink(_ x: String, _ y: String, on: Bool) -> String? {
        guard x != y else { return "a chat can't be linked to itself" }
        guard session(x) != nil, session(y) != nil else { return "both chats must be in this workspace" }
        var l = (chatLinks ?? []).filter { !($0.involves(x) && $0.involves(y)) }
        if on { l.append(ChatPair(a: x, b: y)) }
        chatLinks = l.isEmpty ? nil : l
        return nil
    }

    /// Keep child conversations accessible when their parent is deleted.
    mutating func dropChatLinks(_ id: String) {
        for i in sessions.indices where sessions[i].delegation?.parentID == id {
            sessions[i].delegation = nil
        }
        let l = (chatLinks ?? []).filter { !$0.involves(id) }
        chatLinks = l.isEmpty ? nil : l
    }
    /// Every chat of an agent, archived ones too, most recent first.
    func sessions(of agentID: String) -> [HarnessSessionRecord] {
        sessions.filter { $0.agentID == agentID }.sorted { $0.lastActiveAt > $1.lastActiveAt }
    }
    /// The chats the lists show: not archived.
    var activeSessions: [HarnessSessionRecord] { sessions.filter { !$0.isArchived } }
    func activeSessions(of agentID: String) -> [HarnessSessionRecord] { sessions(of: agentID).filter { !$0.isArchived } }
    /// Archived chats, most recently archived first.
    var archivedSessions: [HarnessSessionRecord] {
        sessions.filter(\.isArchived).sorted { ($0.archivedAt ?? .distantPast) > ($1.archivedAt ?? .distantPast) }
    }
}

/// Where a forked chat branched off: the source chat, its engine conversation,
/// and the point to cut at (Claude: an assistant message uuid; Codex: a turn id).
/// No cut means the whole conversation so far.
struct ForkPoint: Codable, Equatable {
    var sessionID: String
    var engineSessionID: String
    var cut: String?
    var title: String?
    /// The source's last chat item that the copy includes, to show its history.
    var throughItem: String?
}
