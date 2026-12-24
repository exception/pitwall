import Foundation

/// What a workspace shows: chat-first agents (Harness) or the canvas (Code).
enum WorkspaceMode: String, Codable { case harness, code }

/// The engine a harness agent runs on.
enum EngineKind: String, Codable, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var label: String { self == .claude ? "Claude Code" : "Codex" }
}

/// A workspace's harness side, saved with the board.
struct HarnessData: Codable, Equatable {
    var agents: [HarnessAgent] = []
    var sessions: [HarnessSessionRecord] = []
    /// The session open in the chat pane.
    var selectedSessionID: String?
    /// The workspace's loadout defaults for its agents.
    var defaults: LoadoutFields?
    /// Sidebar sections ("favorites", "recent", "agents") and chats whose
    /// wall agents are folded away.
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

extension HarnessData {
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

    /// Forgets a deleted chat's links.
    mutating func dropChatLinks(_ id: String) {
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
