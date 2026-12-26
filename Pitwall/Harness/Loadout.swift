import Foundation

// MARK: - Fields and levels

/// One level's say in a loadout. Every field is optional: nil means "whatever
/// the level above says". Skills and integrations are per name, so a chat can
/// turn off one skill its agent has on without restating the rest.
struct LoadoutFields: Codable, Equatable {
    var model: String?
    var effort: String?
    var permissionMode: String?
    var instructions: String?
    /// Skill name → on/off.
    var skills: [String: Bool]?
    /// Only the skills turned on somewhere load; nil/false = installed + chosen.
    var onlyChosenSkills: Bool?
    /// Integration (MCP server) name → on/off. Integrations are strict: one
    /// that no level turns on isn't loaded.
    var integrations: [String: Bool]?
    /// Claude Code stops the session past this many dollars.
    var budgetUSD: Double?
    /// Claude Code switches to this model when the main one is overloaded.
    var fallbackModel: String?
    /// Codex: tokens a chat may use in all; Pitwall stops sending past it.
    var tokenCap: Int?
    /// Send this level's approvals and questions to the phone when away (default on).
    var awayRelay: Bool?
    /// A faster service tier for models that offer one (Codex "priority" =
    /// Fast); "default" = standard speed.
    var speed: String?

    var isEmpty: Bool { self == LoadoutFields() }
}

/// Where a value comes from, closest first.
enum LoadoutLevel: Int, CaseIterable, Comparable, Identifiable {
    case session, agent, workspace, pitwall
    var id: Int { rawValue }
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .session: "This chat"
        case .agent: "Agent"
        case .workspace: "Workspace"
        case .pitwall: "Pitwall"
        }
    }
}

/// A resolved value and the level that supplied it.
struct Sourced<T> {
    var value: T
    var from: LoadoutLevel
}

extension HarnessSession {
    /// The workspace's harness defaults.
    var workspaceLoadout: LoadoutFields? {
        guard let board = Store.shared.board(boardID) else { return nil }
        return board.options.loadout(engine.kind, common: board.harness?.defaults)
    }

    /// What each level says, closest first. The older flat fields (model,
    /// effort, permissions, instructions) count as their level's.
    func loadoutLevels() -> [(LoadoutLevel, LoadoutFields)] {
        var session = record?.loadout ?? LoadoutFields()
        session.model = record?.model ?? session.model
        session.effort = record?.effort ?? session.effort
        session.permissionMode = record?.permissionMode ?? session.permissionMode
            ?? permissions.inherited
        var agent = self.agent?.loadout ?? LoadoutFields()
        agent.model = self.agent?.model ?? agent.model
        agent.effort = self.agent?.effort ?? agent.effort
        agent.permissionMode = self.agent?.permissionMode ?? agent.permissionMode
        agent.instructions = self.agent?.instructions ?? agent.instructions
        let engine = self.agent?.engine.rawValue ?? ""
        var pitwall = LoadoutFields()
        pitwall.model = Prefs.shared.chatModels[engine]
        pitwall.effort = Prefs.shared.chatEfforts[engine]
        return [(.session, session), (.agent, agent), (.workspace, workspaceLoadout ?? LoadoutFields()), (.pitwall, pitwall)]
    }

    /// The closest level's value for a field.
    func resolved<T>(_ field: KeyPath<LoadoutFields, T?>) -> Sourced<T>? {
        for (level, f) in loadoutLevels() {
            if let v = f[keyPath: field] { return Sourced(value: v, from: level) }
        }
        return nil
    }

    /// A per-name setting (skill or integration): the closest level that names it.
    func resolved(_ field: KeyPath<LoadoutFields, [String: Bool]?>, name: String) -> Sourced<Bool>? {
        for (level, f) in loadoutLevels() {
            if let v = f[keyPath: field]?[name] { return Sourced(value: v, from: level) }
        }
        return nil
    }

    /// Instructions add up: the workspace's, then the agent's, then this chat's.
    var combinedInstructions: String? {
        var parts = loadoutLevels().reversed().compactMap { $0.1.instructions?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let parent = record?.delegation?.parentID {
            parts.append("Pitwall sends your final answer back to the Harness chat that started you (\(parent)) automatically. To ask it a question, use pitwall send_message with tile_id \(parent).")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Pitwall's own MCP server (the canvas tools): every harness chat gets it,
    /// told which chat it serves so delegated agents report back here,
    /// and which app to talk to: Codex starts MCP servers with almost no
    /// environment, so without the socket a test instance's chats reached the
    /// real app.
    var pitwallIntegration: [String: Any] {
        ["type": "stdio", "command": Sessions.helperPath, "args": ["mcp"],
         "env": [PitwallEnv.chatID: id, PitwallEnv.boardID: boardID, PitwallEnv.appSocket: PitwallPaths.appSocket.path]]
    }

    var onlyChosenSkills: Bool { resolved(\.onlyChosenSkills)?.value ?? false }

    /// The Codex token cap, when this chat has used it up.
    var overTokenCap: Int? {
        guard let cap = resolved(\.tokenCap)?.value, cap > 0, (record?.tokensUsed ?? 0) >= cap else { return nil }
        return cap
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }

    /// Whether a skill loads: its own setting, else on unless only chosen ones load.
    func skillOn(_ name: String) -> Bool {
        resolved(\.skills, name: name)?.value ?? !onlyChosenSkills
    }

    /// Whether an integration loads: its own setting at the closest level, else
    /// its default (off for MCP servers; on for claude.ai connectors, and
    /// Chrome as Claude Code's own setting says).
    func integrationOn(_ name: String, default on: Bool = false) -> Bool {
        resolved(\.integrations, name: name)?.value ?? on
    }

    func integrationOn(_ i: IntegrationInfo) -> Bool { integrationOn(i.name, default: i.defaultOn) }

    /// Installed skills this chat hides from the engine.
    func skillsOff(in catalog: [SkillInfo]) -> [String] {
        catalog.map(\.name).filter { !skillOn($0) }
    }

    /// The integrations this chat loads (besides Pitwall's own, always on).
    func integrationsOn(in catalog: [IntegrationInfo]) -> [IntegrationInfo] {
        catalog.filter { integrationOn($0) }
    }

    /// Changes one level's fields. Skills and integrations take effect after
    /// the current turn (the engine restarts and resumes the conversation).
    func editLoadout(_ level: LoadoutLevel, restart: Bool, note: (key: String, text: String)? = nil,
                     _ change: @escaping (inout LoadoutFields) -> Void) {
        let store = Store.shared
        switch level {
        case .session:
            updateRecord { r in
                var f = r.loadout ?? LoadoutFields()
                change(&f)
                r.loadout = f.isEmpty ? nil : f
            }
        case .agent:
            guard let aid = record?.agentID else { return }
            store.update(boardID) { b in
                guard let i = b.harness?.agents.firstIndex(where: { $0.id == aid }) else { return }
                var f = b.harness!.agents[i].loadout ?? LoadoutFields()
                change(&f)
                b.harness!.agents[i].loadout = f.isEmpty ? nil : f
            }
        case .workspace:
            store.update(boardID) { b in
                var f = b.harness?.defaults ?? LoadoutFields()
                change(&f)
                b.harness?.defaults = f.isEmpty ? nil : f
            }
        case .pitwall:
            return
        }
        objectWillChange.send()
        if let note { noteChange(note.key, note.text, afterTurn: restart) }
        if restart { restartAfterTurn() }
    }
}

// MARK: - Catalogs

/// A skill the engine could load.
struct SkillInfo: Identifiable, Hashable {
    var name: String
    var description: String
    /// Where it's installed: "user", "project", a plugin's name.
    var source: String
    var id: String { name }
}

/// An MCP server Pitwall can give an agent, in Claude Code's config shape
/// (`command`/`args`/`env`, or `type: http` with `url`/`headers`).
struct IntegrationInfo: Identifiable, Equatable {
    enum Kind: Equatable {
        /// An MCP server from a config file; Pitwall passes its definition.
        case server
        /// A plugin's MCP server (Claude Code names it `plugin:<plugin>:<server>`).
        case plugin
        /// A claude.ai connector: Claude Code connects it with the account, so
        /// it can't go in a config file. Claude only.
        case connector
        /// Claude in Chrome (`--chrome`). Claude only.
        case chrome
    }
    var name: String
    /// "~/.claude.json", ".mcp.json", a plugin's name, "Codex config", "claude.ai".
    var source: String
    var spec: [String: JSONValue]
    var kind: Kind = .server
    var defaultOn = false
    var id: String { name }

    /// Claude Code's own name for it, as in `deniedMcpServers`.
    var claudeName: String { kind == .plugin ? "plugin:\(source):\(name)" : name }
    /// Pitwall writes its definition into the chat's MCP config.
    var passesSpec: Bool { kind == .server || kind == .plugin }

    var isRemote: Bool {
        if case .string(let t)? = spec["type"], t == "http" || t == "sse" { return true }
        return spec["url"] != nil
    }

    /// "stdio · npx" or "http · mcp.sentry.dev".
    var summary: String {
        if kind == .connector { return "claude.ai connector" }
        if kind == .chrome { return "Browse and act in your Chrome" }
        if isRemote, case .string(let u)? = spec["url"] { return "http · " + (URL(string: u)?.host ?? u) }
        if case .string(let c)? = spec["command"] { return "stdio · " + (c as NSString).lastPathComponent }
        return "MCP"
    }

    var specObject: [String: Any] {
        (try? JSONEncoder().encode(spec)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}

enum LoadoutCatalog {
    /// Skills Claude Code would load in a folder (project, user, plugins).
    static func claudeSkills(cwd: String?) -> [SkillInfo] {
        SlashCommands.load(repo: cwd).compactMap { c in
            if case .builtIn = c.source { return nil }
            return SkillInfo(name: c.name, description: c.description, source: c.source.label)
        }
    }

    /// Integrations configured on this Mac: Claude Code's user and per-project
    /// servers, the folder's `.mcp.json`, enabled plugins' servers, and Codex's
    /// own. The first definition of a name wins.
    static func integrations(cwd: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [IntegrationInfo] {
        var seen = Set<String>()
        return configuredIntegrations(cwd: cwd, home: home).filter { seen.insert($0.name).inserted }
    }

    /// Settings needs both registrations when the agents share a server name.
    /// Only the chat loadout resolves those to one definition.
    static func configuredIntegrations(cwd: String?, home: URL) -> [IntegrationInfo] {
        var out: [IntegrationInfo] = []
        func add(_ servers: Any?, _ source: String, kind: IntegrationInfo.Kind = .server) {
            guard let servers = servers as? [String: Any] else { return }
            for (name, spec) in servers.sorted(by: { $0.key < $1.key }) {
                guard name != "pitwall", let d = spec as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: d),
                      let v = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { continue }
                out.append(IntegrationInfo(name: name, source: source, spec: v, kind: kind))
            }
        }
        let claudeJSON = home.appendingPathComponent(".claude.json")
        var claudeConfig: [String: Any] = [:]
        if let d = try? Data(contentsOf: claudeJSON), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            claudeConfig = o
            if let cwd, let p = (o["projects"] as? [String: Any])?[cwd] as? [String: Any] { add(p["mcpServers"], "this folder") }
            add(o["mcpServers"], "~/.claude.json")
        }
        if let cwd, let d = try? Data(contentsOf: URL(fileURLWithPath: cwd).appendingPathComponent(".mcp.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            add(o["mcpServers"], ".mcp.json")
        }
        let claudeHome = home.appendingPathComponent(".claude", isDirectory: true)
        var projectDirs: [URL] = []
        if let cwd { projectDirs = [URL(fileURLWithPath: cwd).appendingPathComponent(".claude", isDirectory: true)] }
        for (namespace, root) in SlashCommands.enabledPlugins(claudeHome: claudeHome, projectDirs: projectDirs) {
            func servers(in file: URL) -> Any? {
                guard let d = try? Data(contentsOf: file), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
                // Plugins write either {"mcpServers": {...}} or the servers directly.
                return o["mcpServers"] ?? o
            }
            add(servers(in: root.appendingPathComponent(".mcp.json")), namespace, kind: .plugin)
            // Or in the manifest: the servers, or a file of them.
            if let d = try? Data(contentsOf: root.appendingPathComponent(".claude-plugin/plugin.json")),
               let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                if let path = m["mcpServers"] as? String { add(servers(in: root.appendingPathComponent(path)), namespace, kind: .plugin) }
                else { add(m["mcpServers"], namespace, kind: .plugin) }
            }
        }
        add(codexServers(home: home), "Codex config")
        // What a terminal Claude Code session also gets: Chrome (on if Claude Code
        // has it on by default) and the account's claude.ai connectors (on).
        out.append(IntegrationInfo(name: "Claude in Chrome", source: "Claude Code", spec: [:], kind: .chrome,
                                   defaultOn: claudeConfig["claudeInChromeDefaultEnabled"] as? Bool ?? false))
        for name in (claudeConfig["claudeAiMcpEverConnected"] as? [String] ?? []).sorted() where name != "claude.ai Claude Code Remote" {
            out.append(IntegrationInfo(name: name, source: "claude.ai", spec: [:], kind: .connector, defaultOn: true))
        }
        return out
    }

    /// `[mcp_servers.<name>]` tables in `~/.codex/config.toml`: the keys
    /// Pitwall needs (command, args, url, env), from a small TOML reader.
    static func codexServers(home: URL) -> [String: Any] {
        guard let text = try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8) else { return [:] }
        var out: [String: [String: Any]] = [:]
        var current: String?
        var envFor: String?
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let header = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                current = nil; envFor = nil
                let parts = header.split(separator: ".").map(String.init)
                if parts.count == 2, parts[0] == "mcp_servers" { current = parts[1]; out[parts[1], default: [:]] = [:] }
                if parts.count == 3, parts[0] == "mcp_servers", parts[2] == "env" { envFor = parts[1] }
                continue
            }
            guard let eq = line.firstIndex(of: "="), !line.hasPrefix("#") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            let parsed = (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)) ?? value
            if let n = envFor {
                var env = out[n]?["env"] as? [String: Any] ?? [:]
                env[key] = parsed
                out[n]?["env"] = env
            } else if let n = current {
                out[n]?[key] = parsed
            }
        }
        return out
    }
}

// MARK: - Agent templates

/// A Claude Code subagent definition (`.claude/agents/*.md`, also in
/// plugins), offered as a starting point when adding a harness agent.
struct AgentTemplate: Identifiable, Hashable {
    var name: String
    var description: String
    var model: String?
    var instructions: String
    /// "project", "user", or a plugin's name.
    var source: String
    var id: String { source + "/" + name }

    /// Claude Code names models by alias in these files; "inherit" means none.
    var modelID: String? {
        guard let m = model?.lowercased(), !m.isEmpty, m != "inherit" else { return nil }
        return m
    }

    static func parse(_ text: String, file: URL, source: String) -> AgentTemplate? {
        let meta = SlashCommands.frontmatter(text)
        var body = text
        if text.hasPrefix("---"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
            body = String(text[end.upperBound...])
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = meta["name"].flatMap { $0.isEmpty ? nil : $0 } ?? file.deletingPathExtension().lastPathComponent
        guard !body.isEmpty else { return nil }
        return AgentTemplate(name: name, description: meta["description"] ?? "", model: meta["model"], instructions: body, source: source)
    }

    /// Project agents (the folder and its parents), the user's, then enabled plugins'.
    static func load(cwd: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [AgentTemplate] {
        var out: [AgentTemplate] = []
        func scan(_ dir: URL, _ source: String) {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "md" {
                if let text = try? String(contentsOf: f, encoding: .utf8), let t = parse(text, file: f, source: source) { out.append(t) }
            }
        }
        var projectDirs: [URL] = []
        if let cwd {
            var d = URL(fileURLWithPath: cwd)
            while d.path != "/" && d.path != home.path {
                let c = d.appendingPathComponent(".claude", isDirectory: true)
                projectDirs.append(c)
                scan(c.appendingPathComponent("agents"), "project")
                d = d.deletingLastPathComponent()
            }
        }
        let claudeHome = home.appendingPathComponent(".claude", isDirectory: true)
        scan(claudeHome.appendingPathComponent("agents"), "user")
        for (namespace, root) in SlashCommands.enabledPlugins(claudeHome: claudeHome, projectDirs: projectDirs) {
            scan(root.appendingPathComponent("agents"), namespace)
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.name).inserted }
    }
}
