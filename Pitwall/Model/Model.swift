import Foundation
import CoreGraphics

/// What an agent (or plain shell) in a tile is doing.
enum AgentState: String, Codable, CaseIterable {
    case idle, working, waiting, done, error

    /// Sort order for "who needs me first".
    var priority: Int {
        switch self {
        case .waiting: return 0
        case .error: return 1
        case .done: return 2
        case .working: return 3
        case .idle: return 4
        }
    }

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .working: return "Working"
        case .waiting: return "Needs you"
        case .done: return "Done"
        case .error: return "Error"
        }
    }

    var needsAttention: Bool { self == .waiting || self == .error }
}

enum TileKind: String, Codable {
    case terminal, agent, note, code, image, browser, diff, logs, subagent, compare, pr, run
    /// A Claude Code session started from a phone through a Remote Control host.
    case remote
}

/// A tile on a board. Frames are in world coordinates (points at 100% zoom).
struct Tile: Codable, Identifiable, Equatable {
    var id: String = "t-" + UUID().uuidString.prefix(8).lowercased()
    var kind: TileKind
    var frame: CGRect
    var z: Int = 0
    /// User-set name; nil means auto (derived from task / title / cwd).
    var name: String?
    var autoName: String?
    var cwd: String?
    /// Command the session was started with (agent tiles: the agent CLI).
    var command: String?
    /// What this tile launched, independently of the chat that delegated to it.
    var agentKind: AgentKind?
    /// Daemon session id (terminal/agent/logs tiles).
    var sessionID: String?
    /// File path (note/code/image/diff tiles) or URL (browser).
    var target: String?
    /// The terminal tile that runs the dev server this browser shows.
    var serverTileID: String?
    var frameGroupID: String?

    // Live agent info (persisted so the card renders before reconnect).
    var state: AgentState = .idle
    var stateSince: Date = Date()
    var statusMessage: String?
    var task: String?
    var branch: String?
    var worktree: String?
    /// Linked git worktree the tile's current directory is in, found by
    /// polling (covers agents started by hand inside a worktree).
    var detectedWorktree: String?
    var diffAdded: Int?
    var diffRemoved: Int?
    var terminalTitle: String?
    /// Usage reported by Claude Code's status line.
    var costUSD: Double?
    var contextPct: Int?
    var model: String?
    /// Image files this tile's output mentioned (newest last), for the gallery.
    var images: [String]?
    /// Watch tiles (kind .logs): the command being watched, as typed.
    var watchCommand: String?
    /// PR tiles: PR number/URL (nil = the current branch's PR); target is the repo.
    var prRef: String?
    /// Watch/PR tiles: send failures to the linked agent automatically.
    var autoSend: Bool?
    /// Dev servers: restart the command when it exits or crashes.
    var keepAlive: Bool?
    /// Output tiles (kind .logs): the agent's background command whose
    /// output this tile follows ("bun"). Ends quietly when the command does.
    var follows: String?
    var followsPID: Int32?
    /// Agents: work still running after the turn ended (background shell
    /// commands by name, background sub-agents by description).
    var background: [String]?
    /// Agents: blocked in a foreground command that just waits on something
    /// external (`gh run watch`, `kubectl rollout status`, a sleep loop).
    var waitingOn: String?
    var waitingSince: Date?
    /// Wait tiles (kind .logs, made by `wait_for`): what is being waited on,
    /// and what the agent planned to do next. The agent is woken when it ends.
    var waitLabel: String?
    var waitNote: String?
    /// Started by (or for) a harness chat: its id. Results go back to that chat.
    var delegatedBy: String?
    /// Run tiles: the run's repo (owner/name) when it isn't the cwd's; target is the run id.
    var runRepo: String?
    /// Remote Control host terminals: how new sessions get their folder
    /// ("same-dir" or "worktree").
    var rcSpawn: String?
    /// Remote session tiles: Claude Code's session id (target is the transcript).
    var rcSession: String?
    /// Set on creation until the session has been seen running: only then may
    /// the tile run its command as written, first prompt included. Persisted,
    /// because a tile on another board may first start after an app restart.
    /// nil (also boards saved by older versions) = has started before.
    var awaitingLaunch: Bool?
    /// Agent tiles: the Claude Code conversation to resume when the daemon
    /// session is gone (reboot, daemon crash), and its transcript.
    var claudeSession: String?
    var claudeTranscript: String?
    /// Remote Control hosts the user started by typing `claude rc` in this
    /// terminal: it goes back to a plain terminal when they stop it.
    var rcAdopted: Bool?
    /// The host runs without Pitwall's settings, so its sessions can't report here.
    var rcExternal: Bool?
    /// Remote Control hosts: sessions whose tile was closed but that are still
    /// running (the phone can still talk to them). Dropped when they end.
    var rcClosed: [ClosedRemote]?

    var displayName: String {
        if let name, !name.isEmpty { return name }
        if let autoName, !autoName.isEmpty { return autoName }
        switch kind {
        case .browser:
            guard let t = target, let u = URL(string: t), let h = u.host else { return "Browser" }
            return h + (u.port.map { ":\($0)" } ?? "")
        case .pr: return prRef.map { "PR " + ($0.hasPrefix("http") ? "#" + ($0.split(separator: "/").last.map(String.init) ?? $0) : "#" + $0) } ?? "Pull request"
        case .note, .code, .image, .diff: return target.map { ($0 as NSString).lastPathComponent } ?? kind.rawValue.capitalized
        default:
            if let t = terminalTitle, !t.isEmpty { return t }
            return cwd.map { ($0 as NSString).lastPathComponent } ?? "Terminal"
        }
    }

    /// Older boards only saved the launch command. Check its executable,
    /// never the task text, which can name a different provider.
    var agentProvider: AgentKind? {
        if kind == .remote { return .claude }
        guard kind == .agent else { return nil }
        if let agentKind { return agentKind == .shell ? nil : agentKind }
        if claudeSession != nil { return .claude }
        guard let command else { return nil }
        let executable = command.drop(while: \.isWhitespace).prefix(while: { !$0.isWhitespace })
        switch executable.split(separator: "/").last {
        case "claude": return .claude
        case "codex": return .codex
        default: return nil
        }
    }

    /// The git worktree this tile works in, if any.
    var worktreePath: String? { worktree ?? detectedWorktree }

    var isTerminalBacked: Bool { kind == .terminal || kind == .agent || kind == .logs }
    /// Between turns with background work still going: live, but not Working.
    var hasBackgroundWork: Bool { !(background ?? []).isEmpty && state != .working && state != .waiting }
    /// Working, but only waiting on CI, a deploy or a timer.
    var isWaitingExternally: Bool { state == .working && waitingOn != nil }
}

/// A Remote Control session whose tile was closed, kept so the host can list
/// it and open the tile again.
struct ClosedRemote: Codable, Equatable, Identifiable {
    var session: String
    var name: String
    var cwd: String?
    var transcript: String?
    var branch: String?
    var closedAt: Date = Date()
    var id: String { session }
}

/// A connection between two tiles.
struct Link: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case spawned, manual }
    var id: String = "l-" + UUID().uuidString.prefix(8).lowercased()
    var from: String
    var to: String
    var kind: Kind
    /// Last time a message travelled along this link (drives the pulse).
    var lastActivity: Date?
    /// Pipeline: when `from` finishes a turn, its result goes to `to`.
    var handoff: Bool?
    var isHandoff: Bool { handoff == true }
}

/// One end of a portal: an agent tile on some board.
struct PortalEnd: Codable, Equatable, Hashable {
    /// Cache of the tile's board; the source of truth is `Store.findTile`.
    var boardID: String
    var tileID: String
}

/// A connection between two agent tiles on different boards. Lives in
/// `portals.json`, not in either board, so closing tiles on one board can
/// never silently drop it.
struct Portal: Codable, Identifiable, Equatable {
    var id: String = "p-" + UUID().uuidString.prefix(8).lowercased()
    /// The opener.
    var a: PortalEnd
    /// The far side (spawned or connected).
    var b: PortalEnd
    var createdAt = Date()
    /// Last message through it (drives the vortex spin and emerge animation).
    var lastActivity: Date?
    var lastSender: String?
    /// "user" (the in-app menu) or "agent" (anything through the control socket).
    var openedBy: String?
    var task: String?

    func involves(_ tileID: String) -> Bool { a.tileID == tileID || b.tileID == tileID }
    func other(_ tileID: String) -> PortalEnd? { a.tileID == tileID ? b : (b.tileID == tileID ? a : nil) }
    func end(_ tileID: String) -> PortalEnd? { a.tileID == tileID ? a : (b.tileID == tileID ? b : nil) }
    var key: Set<String> { [a.tileID, b.tileID] }
}

/// A labeled group of tiles.
struct FrameGroup: Codable, Identifiable, Equatable {
    var id: String = "f-" + UUID().uuidString.prefix(8).lowercased()
    var title: String
    var frame: CGRect
    var colorIndex: Int = 0
    var collapsed = false

    /// Height of the title strip, and of the whole frame when collapsed.
    static let headerHeight: CGFloat = 56
    /// Where the frame is drawn: just its title strip when collapsed.
    var visibleFrame: CGRect { collapsed ? CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: Self.headerHeight) : frame }
}

struct Viewport: Codable, Equatable {
    /// World point at the top-left of the canvas view.
    var origin: CGPoint = CGPoint(x: -80, y: -80)
    var zoom: CGFloat = 1
}

/// A project canvas. Each board has its own tiles and root folder.
struct Board: Codable, Identifiable, Equatable {
    var id: String = "b-" + UUID().uuidString.prefix(8).lowercased()
    var name: String
    var root: String?
    var colorIndex: Int = 0
    var tiles: [Tile] = []
    var links: [Link] = []
    var frames: [FrameGroup] = []
    var viewport = Viewport()
    /// Named arrangements of this board's tiles.
    var layouts: [SavedLayout]?
    /// Harness or Code, remembered per workspace. nil (older boards) = Code.
    var mode: WorkspaceMode?
    /// The workspace's harness agents and their sessions.
    var harness: HarnessData?
    var workspace: WorkspaceOptions?
    var teams: [TeamWorkflow]?
    var teamRun: TeamRun?
    var options: WorkspaceOptions { workspace ?? WorkspaceOptions() }

    var currentMode: WorkspaceMode { mode ?? .code }

    func tile(_ id: String) -> Tile? { tiles.first { $0.id == id } }
    func members(of frameID: String) -> [Tile] { tiles.filter { $0.frameGroupID == frameID } }
    var maxZ: Int { tiles.map(\.z).max() ?? 0 }
}

/// A saved arrangement: where each tile sat, which frames were collapsed,
/// and the viewport.
struct SavedLayout: Codable, Identifiable, Equatable {
    var id: String = "y-" + UUID().uuidString.prefix(8).lowercased()
    var name: String
    var tiles: [String: CGRect]
    var frames: [String: CGRect]
    var collapsed: [String]
    var viewport: Viewport
    var savedAt = Date()
}

/// A message sent between linked agents.
struct AgentMessage: Codable, Equatable {
    var from: String
    var fromName: String
    var text: String
    var at = Date()
    /// From a watch, wait or PR tile: there's nobody to reply to.
    var noReply: Bool?
}
