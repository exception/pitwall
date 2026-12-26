import Foundation

/// A registration belongs to one CLI. The same endpoint can have different
/// credentials (and therefore different health) in each.
struct MCPServer: Identifiable, Equatable {
    struct ID: Hashable {
        let agent: EngineKind
        let name: String
    }

    enum Status: Equatable {
        case unchecked, unavailable, connected, signIn, failed, disabled, approval, untrusted, invalid

        var needsAttention: Bool {
            switch self {
            case .signIn, .failed, .approval, .untrusted, .invalid: true
            case .unchecked, .unavailable, .connected, .disabled: false
            }
        }
    }

    let id: ID
    let source: String
    var file: URL?
    var address: String?
    var remote = false
    var status: Status = .unchecked
    var tools: [String] = []

    /// Don't retain arguments, environment, headers, URL paths or query strings.
    static func origin(_ raw: String) -> String? {
        guard let url = URLComponents(string: raw), let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        return scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    }

    init(id: ID, source: String) {
        self.id = id
        self.source = source
    }

    init?(_ info: IntegrationInfo, home: URL, cwd: String?) {
        guard info.kind != .chrome, !info.name.isEmpty else { return nil }
        let agent: EngineKind = info.source == "Codex config" ? .codex : .claude
        self.init(id: ID(agent: agent, name: info.claudeName), source: info.source)
        if info.kind == .server {
            switch info.source {
            case "Codex config": file = home.appendingPathComponent(".codex/config.toml")
            case "~/.claude.json", "this folder": file = home.appendingPathComponent(".claude.json")
            case ".mcp.json": file = cwd.map { URL(fileURLWithPath: $0).appendingPathComponent(".mcp.json") }
            default: break
            }
        }
        if info.kind == .connector {
            remote = true
        } else if info.isRemote {
            remote = true
            address = info.spec["url"]?.stringValue.flatMap(Self.origin)
            if address == nil { status = .invalid }
        } else if let command = info.spec["command"]?.stringValue, !command.isEmpty {
            address = (command as NSString).lastPathComponent
        } else {
            status = .invalid
        }
        if info.spec["enabled"] == .bool(false) { status = .disabled }
    }
}

struct MCPInventory {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var binaries: [EngineKind: String] = [:]

    /// Reading the catalog must never execute a project's .mcp.json commands.
    @concurrent func discover(cwd: String?) async -> [MCPServer] {
        var seen = Set<MCPServer.ID>()
        return LoadoutCatalog.configuredIntegrations(cwd: cwd, home: home)
            .compactMap { MCPServer($0, home: home, cwd: cwd) }.filter { seen.insert($0.id).inserted }
    }

    struct Report {
        let agent: EngineKind
        var servers: [MCPServer]
        var issue: String?
    }

    func check(_ agent: EngineKind, configured: [MCPServer], cwd: String?) -> Report {
        let entries = configured.filter { $0.id.agent == agent }
        var report = Report(agent: agent, servers: entries)
        var servers = Dictionary(uniqueKeysWithValues: entries.map { ($0.id.name, $0) })
        let directory = cwd ?? home.path
        do {
            switch agent {
            case .claude:
                let probe = try AgentProbe(.claude, arguments: ["mcp", "list"], cwd: directory,
                                           timeout: .seconds(45), binary: binaries[agent])
                var recognized = false
                try probe.finish { line in
                    guard let (name, status) = Self.claudeStatus(line), name != "pitwall" else { return }
                    recognized = true
                    var server = servers[name] ?? MCPServer(id: .init(agent: agent, name: name), source: "Claude Code")
                    server.status = status
                    servers[name] = server
                }
                if !recognized && !entries.isEmpty { report.issue = "Claude Code didn’t report any server statuses." }
            case .codex:
                // Ask for a fresh tool catalog, not just 'codex mcp list' which
                // reports saved credentials even when a server fails to start.
                let probe = try AgentProbe(.codex, arguments: CodexEngine.serverArguments + ["-c", "features.apps=false"],
                                           cwd: directory, timeout: .seconds(45), usesStdin: true, binary: binaries[agent])
                let rows = try probe.codexList("mcpServerStatus/list", params: ["detail": "toolsAndAuthOnly", "limit": 100])
                for row in rows {
                    guard let name = row["name"] as? String, !name.isEmpty, name != "pitwall" else { continue }
                    var server = servers[name] ?? MCPServer(id: .init(agent: agent, name: name),
                                                           source: row["pluginId"] as? String ?? "Codex")
                    if let address = (row["httpOrigin"] as? String).flatMap(MCPServer.origin) {
                        server.remote = true
                        server.address = address
                    }
                    let status = Self.codexStatus(row)
                    if status != .unchecked, server.status != .disabled { server.status = status }
                    if server.status == .connected, let tools = row["tools"] as? [String: Any] {
                        server.tools = tools.keys.sorted()
                    }
                    servers[name] = server
                }
            }
            report.servers = servers.values.map { entry in
                var entry = entry
                if entry.status == .unchecked { entry.status = .unavailable }
                return entry
            }
        } catch AgentProbe.Failure.launch {
            report.issue = "Couldn’t start \(agent.label). Check the installation and selected folder."
        } catch AgentProbe.Failure.timeout {
            report.issue = "\(agent.label) didn’t respond within 45 seconds. Try checking again."
        } catch {
            report.issue = "Couldn’t check \(agent.label). Run \(agent.rawValue) mcp list in Terminal for details."
        }
        return report
    }

    @concurrent func signIn(_ id: MCPServer.ID, cwd: String?) async throws {
        // Let the CLI open the browser and store its own credentials.
        try AgentProbe(id.agent, arguments: ["mcp", "login", "--", id.name],
                       cwd: cwd ?? home.path,
                       timeout: .seconds(180), binary: binaries[id.agent]).finish()
    }

    /// Claude's human-readable list has one line per server. Split on ": "
    /// (plugin names contain colons) and discard the command and error details.
    static func claudeStatus(_ line: String) -> (String, MCPServer.Status)? {
        guard let sep = line.range(of: ": "),
              let end = line.range(of: " - ", options: .backwards, range: sep.upperBound..<line.endIndex) else { return nil }
        let name = line[..<sep.lowerBound].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let state = line[end.upperBound...].drop(while: { !$0.isLetter }).lowercased()
        if state.hasPrefix("connected") { return (name, .connected) }
        if state.hasPrefix("needs auth") || state.hasPrefix("authentication required") || state.hasPrefix("needs login") {
            return (name, .signIn)
        }
        if state.hasPrefix("failed") || state.hasPrefix("disconnected") { return (name, .failed) }
        if state.hasPrefix("pending approval") { return (name, .approval) }
        if state.hasPrefix("disabled") { return (name, .disabled) }
        if state.hasPrefix("not checked") { return (name, state.contains("trust") ? .untrusted : .unchecked) }
        return nil
    }

    static func codexStatus(_ row: [String: Any]) -> MCPServer.Status {
        let runtime = row["runtimeStatus"] as? String
        if runtime == "disabled" { return .disabled }
        let error = row["toolsError"] as? String
        if runtime == "authenticationRequired" || row["authStatus"] as? String == "notLoggedIn"
            || error?.localizedCaseInsensitiveContains("auth required") == true
            || error?.localizedCaseInsensitiveContains("authentication required") == true { return .signIn }
        if runtime == "failed" || error != nil { return .failed }
        if let runtime, runtime != "connected" { return .unchecked }
        if runtime == "connected" || row["serverInfo"] is [String: Any] ||
            (row["tools"] as? [String: Any])?.isEmpty == false { return .connected }
        // Older versions omit connection state. A token alone proves nothing.
        return .unchecked
    }
}
