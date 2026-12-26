import Foundation
import Testing
@testable import Pitwall

struct MCPInventoryTests {
    private let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    private func script(_ text: String) throws -> String {
        let url = home.appendingPathComponent("fake-agent")
        try ("#!/bin/sh\nset -eu\n" + text).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    @Test func discoveryKeepsPerAgentStatusSeparateFromChatPrecedence() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let repo = home.appendingPathComponent("project")
        for dir in [repo, home.appendingPathComponent(".codex")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try """
        {"mcpServers":{"pitwall":{"command":"ignored"},"shared":{"command":"global"}},
         "projects":{"\(repo.path)":{"mcpServers":{"shared":{"command":"/bin/custom","args":["--secret"]}}}},
         "claudeAiMcpEverConnected":["claude.ai Docs"]}
        """.write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        try """
        {"mcpServers":{"local":{"command":"/usr/bin/touch","args":["\(repo.path)/should-not-run"]},"bad":{}}}
        """.write(to: repo.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
        try """
        [mcp_servers.shared]
        url = "https://user:pass@example.com:8080/secret?q=key#private"
        [mcp_servers.paused]
        command = "npx"
        enabled = false
        """.write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        let all = await MCPInventory(home: home).discover(cwd: repo.path)
        #expect(all.count == 6)
        #expect(all.filter { $0.id.name == "shared" }.map(\.address) == ["custom", "https://example.com:8080"])
        #expect(all.filter { $0.id.name == "shared" }.map(\.id.agent) == [.claude, .codex])
        #expect(all.first { $0.id.name == "bad" }?.status == .invalid)
        #expect(all.first { $0.id.name == "paused" }?.status == .disabled)
        #expect(all.contains { $0.id.name == "claude.ai Docs" })
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("should-not-run").path))
        let global = await MCPInventory(home: home).discover(cwd: nil)
        #expect(!global.contains { $0.id.name == "local" })
        let loadout = LoadoutCatalog.integrations(cwd: repo.path, home: home)
        #expect(loadout.filter { $0.name == "shared" }.map(\.source) == ["this folder"])
    }

    @Test func claudeStatusesDoNotExposeCommandOrErrorDetails() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try script("""
        [ "$1 $2" = "mcp list" ]
        cat <<'OUT'
        Checking MCP server health…
        plugin:docs:api: https://example.org/?token=secret (HTTP) - ⚠ Needs authentication
        claude.ai Docs: https://example.org/ - ✔ Connected
        offline: npx --auth secret - ✘ Failed to connect — private error
        review: /bin/run - ⏸ Pending approval (run claude here)
        cold: command - Not checked (folder not trusted)
        OUT
        """)
        let result = MCPInventory(home: home, binaries: [.claude: binary]).check(.claude, configured: [], cwd: home.path)
        #expect(result.issue == nil)
        let states = Dictionary(uniqueKeysWithValues: result.servers.map { ($0.id.name, $0.status) })
        #expect(states == ["plugin:docs:api": .signIn, "claude.ai Docs": .connected,
                           "offline": .failed, "review": .approval, "cold": .untrusted])
        #expect(!String(describing: result).contains("secret"))
    }

    @Test func codexChecksToolDiscoveryAndPagination() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try script("""
        [ "$1" = "app-server" ]
        read -r init
        read -r initialized
        read -r request
        case "$request" in *mcpServerStatus*list*) ;; *) exit 2 ;; esac
        echo '{"method":"some/notification"}'
        echo '{"id":2,"result":{"data":[{"name":"good","authStatus":"unsupported","tools":{"z":{},"a":{}}},{"name":"stopped","tools":{},"toolsError":null}],"nextCursor":"page2"}}'
        read -r request
        case "$request" in *page2*) ;; *) exit 3 ;; esac
        echo '{"id":3,"result":{"data":[{"name":"login","authStatus":"notLoggedIn","toolsError":"auth required"},{"name":"broken","toolsError":"private token"},{"name":"empty","serverInfo":{},"tools":{}},{"name":"token","authStatus":"oAuth"}]}}'
        """)
        var disabled = MCPServer(id: .init(agent: .codex, name: "stopped"), source: "Codex config")
        disabled.status = .disabled
        let result = MCPInventory(home: home, binaries: [.codex: binary]).check(.codex, configured: [disabled], cwd: home.path)
        #expect(result.issue == nil)
        let states = Dictionary(uniqueKeysWithValues: result.servers.map { ($0.id.name, $0.status) })
        #expect(states == ["good": .connected, "login": .signIn, "broken": .failed, "empty": .connected,
                           "stopped": .disabled, "token": .unavailable])
        #expect(result.servers.first { $0.id.name == "good" }?.tools == ["a", "z"])
        #expect(!String(describing: result).contains("private token"))
    }

    @Test func signInUsesOneArgumentInSelectedFolder() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try script("""
        [ "$#" -eq 4 ] && [ "$1 $2 $3" = "mcp login --" ]
        printf '%s' "$4" > signed-in
        """)
        let name = "claude.ai Docs 'space' $(false)"
        try await MCPInventory(home: home, binaries: [.claude: binary]).signIn(.init(agent: .claude, name: name), cwd: home.path)
        let captured = try String(contentsOf: home.appendingPathComponent("signed-in"), encoding: .utf8)
        #expect(captured == name)
    }

    @Test func failedCheckKeepsCatalogAndNeverRepeatsServerOutput() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try script("echo 'private data'; exit 1")
        let entry = MCPServer(id: .init(agent: .claude, name: "a"), source: "this folder")
        let report = MCPInventory(home: home, binaries: [.claude: binary]).check(.claude, configured: [entry], cwd: home.path)
        #expect(report.servers == [entry])
        #expect(report.issue != nil)
        #expect(report.issue?.contains("private data") == false)
    }

    @Test func timeoutBoundsStalledCommand() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try script("exec sleep 10")
        let probe = try AgentProbe(.claude, arguments: [], cwd: home.path, timeout: .milliseconds(40), binary: binary)
        #expect(throws: AgentProbe.Failure.timeout) { try probe.finish() }
    }

    @Test func sharedProbeStillReadsTheCodexModelList() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = try script("""
        read -r init
        read -r initialized
        read -r request
        case "$request" in *model*list*) ;; *) exit 2 ;; esac
        echo '{"id":1,"result":{}}'
        echo '{"id":2,"result":{"data":[{"id":"example","displayName":"Example"}]}}'
        """)
        let probe = try AgentProbe(.codex, arguments: CodexEngine.serverArguments, cwd: nil,
                                   timeout: .seconds(5), usesStdin: true, binary: binary)
        let data = try probe.codexList("model/list")
        #expect(CodexEngine.parseModels(data).map(\.id) == ["example"])
    }
}
