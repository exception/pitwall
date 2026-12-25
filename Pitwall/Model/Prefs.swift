import AppKit
import Combine

/// User preferences, persisted in UserDefaults. Observable so the UI and
/// canvas react immediately when a setting changes.
final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d: UserDefaults

    private func bool(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }
    private func double(_ k: String, _ def: Double) -> Double { d.object(forKey: k) as? Double ?? def }
    private func string(_ k: String, _ def: String) -> String { d.string(forKey: k) ?? def }

    // MARK: General
    @Published var appearance: String { didSet { d.set(appearance, forKey: "appearance"); NotificationCenter.default.post(name: .pitwallAppearance, object: nil) } }
    @Published var defaultAgent: String { didSet { d.set(defaultAgent, forKey: "defaultAgent") } }
    @Published var worktreeByDefault: Bool { didSet { d.set(worktreeByDefault, forKey: "worktreeByDefault") } }

    // MARK: Motion
    /// Master switch for canvas animations (flying, toasts, glows).
    @Published var animations: Bool { didSet { d.set(animations, forKey: "animations") } }
    /// Flowing current on links when agents talk.
    @Published var liveWires: Bool { didSet { d.set(liveWires, forKey: "liveWires") } }
    /// Agents may open portals to other boards (the menu always can).
    @Published var agentPortals: Bool { didSet { d.set(agentPortals, forKey: "agentPortals") } }

    // MARK: Canvas
    @Published var showGrid: Bool { didSet { d.set(showGrid, forKey: "showGrid") } }
    @Published var snapToGrid: Bool { didSet { d.set(snapToGrid, forKey: "snapToGrid") } }
    /// Below this zoom, agent tiles turn into status cards.
    @Published var cardZoom: Double { didSet { d.set(cardZoom, forKey: "cardZoom") } }
    @Published var showSubagents: Bool { didSet { d.set(showSubagents, forKey: "showSubagents") } }
    /// Show what agents have spent ($) on tiles and the board pill.
    @Published var showCost: Bool { didSet { d.set(showCost, forKey: "showCost") } }
    /// Developer HUD (fps, memory, counters) in the bottom-right corner.
    @Published var devMode: Bool { didSet { d.set(devMode, forKey: "devMode") } }

    // MARK: Notifications
    @Published var toasts: Bool { didSet { d.set(toasts, forKey: "toasts") } }
    @Published var systemNotifications: Bool { didSet { d.set(systemNotifications, forKey: "systemNotifications") } }
    @Published var dockBadge: Bool { didSet { d.set(dockBadge, forKey: "dockBadge") } }
    @Published var sound: Bool { didSet { d.set(sound, forKey: "sound") } }

    // MARK: Agents
    @Published var detectPrompts: Bool { didSet { d.set(detectPrompts, forKey: "detectPrompts") } }
    @Published var imageGallery: Bool { didSet { d.set(imageGallery, forKey: "imageGallery") } }

    // MARK: Harness
    /// Default model and effort for new chats, by engine ("claude", "codex"). Missing = the engine's own.
    @Published var chatModels: [String: String] { didSet { d.set(chatModels, forKey: "chatModels") } }
    @Published var chatEfforts: [String: String] { didSet { d.set(chatEfforts, forKey: "chatEfforts") } }

    // MARK: Away
    /// Away turned on by hand: requests go to the phone at once.
    @Published var awayManual: Bool { didSet { d.set(awayManual, forKey: "awayManual") } }
    /// No input for this long counts as away.
    @Published var awayIdleMinutes: Double { didSet { d.set(awayIdleMinutes, forKey: "awayIdleMinutes") } }
    /// A request unanswered this long goes to the phone even if you're here.
    @Published var awayUnansweredMinutes: Double { didSet { d.set(awayUnansweredMinutes, forKey: "awayUnansweredMinutes") } }
    /// "Finished" messages for chats and wall agents while away.
    @Published var awayDoneNotices: Bool { didSet { d.set(awayDoneNotices, forKey: "awayDoneNotices") } }
    /// The Telegram Mini App (served through a Cloudflare quick tunnel).
    /// Agents can send messages and files to the paired Telegram chat (send_to_phone).
    @Published var agentPhone: Bool { didSet { d.set(agentPhone, forKey: "agentPhone") } }
    /// A Cloudflare named tunnel on your own domain (stable address), instead
    /// of quick tunnels. Both empty: quick tunnels.
    @Published var tunnelName: String { didSet { d.set(tunnelName, forKey: "tunnelName"); MiniApp.shared.restartTunnel() } }
    @Published var tunnelHost: String { didSet { d.set(tunnelHost, forKey: "tunnelHost"); MiniApp.shared.restartTunnel() } }
    @Published var miniApp: Bool { didSet { d.set(miniApp, forKey: "miniApp"); DispatchQueue.main.async { MiniApp.shared.sync() } } }

    // MARK: Terminal
    @Published var fontFamily: String { didSet { d.set(fontFamily, forKey: "fontFamily"); NotificationCenter.default.post(name: .pitwallTerminalConfig, object: nil) } }
    /// Report the terminal as xterm-256color instead of xterm-ghostty, for
    /// programs that can't load custom terminfo (e.g. macOS `top`, servers).
    @Published var compatTerm: Bool { didSet { d.set(compatTerm, forKey: "compatTerm"); NotificationCenter.default.post(name: .pitwallTerminalConfig, object: nil) } }
    @Published var fontSize: Double { didSet { d.set(fontSize, forKey: "fontSize"); NotificationCenter.default.post(name: .pitwallTerminalConfig, object: nil) } }

    init(defaults d: UserDefaults = .pitwall) {
        self.d = d
        func b(_ k: String, _ v: Bool) -> Bool { d.object(forKey: k) as? Bool ?? v }
        appearance = d.string(forKey: "appearance") ?? "system"
        defaultAgent = d.string(forKey: "defaultAgent") ?? "claude"
        worktreeByDefault = b("worktreeByDefault", true)
        animations = b("animations", true)
        liveWires = b("liveWires", true)
        agentPortals = b("agentPortals", true)
        showGrid = b("showGrid", true)
        snapToGrid = b("snapToGrid", true)
        cardZoom = d.object(forKey: "cardZoom") as? Double ?? 0.5
        showSubagents = b("showSubagents", true)
        showCost = b("showCost", true)
        devMode = b("devMode", false) || ProcessInfo.processInfo.environment["PITWALL_DEV"] == "1"
        toasts = b("toasts", true)
        systemNotifications = b("systemNotifications", true)
        dockBadge = b("dockBadge", true)
        sound = b("sound", false)
        detectPrompts = b("detectPrompts", true)
        imageGallery = b("imageGallery", true)
        fontFamily = d.string(forKey: "fontFamily") ?? ""
        fontSize = d.object(forKey: "fontSize") as? Double ?? 13
        compatTerm = b("compatTerm", false)
        chatModels = d.dictionary(forKey: "chatModels") as? [String: String] ?? [:]
        chatEfforts = d.dictionary(forKey: "chatEfforts") as? [String: String] ?? [:]
        awayManual = b("awayManual", false)
        awayIdleMinutes = d.object(forKey: "awayIdleMinutes") as? Double ?? 5
        awayUnansweredMinutes = d.object(forKey: "awayUnansweredMinutes") as? Double ?? 3
        awayDoneNotices = b("awayDoneNotices", true)
        miniApp = b("miniApp", false)
        tunnelName = d.string(forKey: "tunnelName") ?? ""
        tunnelHost = d.string(forKey: "tunnelHost") ?? ""
        agentPhone = b("agentPhone", true)
    }

    /// Animations are on only if enabled here and macOS Reduce Motion is off.
    var motion: Bool { animations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var wiresOn: Bool { liveWires && motion }
}

extension Notification.Name {
    static let pitwallAppearance = Notification.Name("pitwall.appearance")
    static let pitwallTerminalConfig = Notification.Name("pitwall.terminalConfig")
}

extension UserDefaults {
    /// App preferences. Test instances (PITWALL_HOME set) get their own
    /// domain so they never change the real app's settings.
    static let pitwall: UserDefaults = {
        if let home = ProcessInfo.processInfo.environment["PITWALL_HOME"], !home.isEmpty,
           let d = UserDefaults(suiteName: "dev.pitwall.app.isolated") {
            return d
        }
        return .standard
    }()
}
