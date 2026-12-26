import SwiftUI

struct ToolsSettings: View {
    let board: Board
    let inventory: MCPInventory
    @State private var folder: String?
    @State private var agent: EngineKind?
    @State private var reports: [EngineKind: MCPInventory.Report] = [:]
    @State private var activity: Activity? = .discover
    @State private var signingIn: MCPServer.ID?
    @State private var loginError: String?

    private enum Activity: Equatable {
        case discover, check, login(MCPServer.ID)
    }

    init(board: Board, inventory: MCPInventory = MCPInventory()) {
        self.inventory = inventory
        self.board = board
        _folder = State(initialValue: Self.chatFolder(board) ?? board.root)
    }

    private static func chatFolder(_ board: Board) -> String? {
        guard board.currentMode == .harness, let id = board.harness?.selectedSessionID else { return nil }
        return board.harness?.session(id)?.cwd
    }

    private var agents: [EngineKind] { agent.map { [$0] } ?? EngineKind.allCases }

    var body: some View {
        let results = agents.compactMap { reports[$0] }
        let servers = results.flatMap(\.servers).sorted {
            if $0.id.name == $1.id.name { return $0.id.agent.rawValue < $1.id.agent.rawValue }
            return $0.id.name.localizedStandardCompare($1.id.name) == .orderedAscending
        }
        let attention = servers.filter { $0.status.needsAttention }
        let others = servers.filter { !$0.status.needsAttention }
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 9) {
                controls
                Text("Checking servers can run local commands and connect to remote services.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let signingIn {
                    Text("Complete sign-in for \(signingIn.name) in your browser.")
                        .font(.system(size: 12))
                }
                if let loginError { warning(loginError) }
                ForEach(results, id: \.agent) { result in
                    if let issue = result.issue { warning(issue) }
                }
            }

            if !attention.isEmpty { group("Needs attention", servers: attention) }
            if !others.isEmpty {
                group("MCP servers", servers: others)
            } else if servers.isEmpty, activity == nil, results.allSatisfy({ $0.issue == nil }) {
                Card {
                    Row("No MCP servers found", "Add a server in \(agent?.label ?? "Claude Code or Codex"), then check again.",
                        symbol: "puzzlepiece.extension") { EmptyView() }
                }
            }
            if !servers.isEmpty {
                Text("Choose servers for a chat in Loadout → Integrations. Pitwall’s canvas tools are always on.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: activity) {
            guard let activity else { return }
            await run(activity)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Picker("Folder", selection: $folder) {
                Text("Home folder").tag(nil as String?)
                if let root = board.root { Text(board.name).tag(Optional(root)) }
                if let chat = Self.chatFolder(board), chat != board.root {
                    Text("Chat folder").tag(Optional(chat))
                }
            }
            .labelsHidden().frame(maxWidth: 155, alignment: .leading)
            .help(folder ?? inventory.home.path)
            .disabled(activity != nil)
            .onChange(of: folder) { reports = [:]; activity = .discover }
            Picker("Agent", selection: $agent) {
                Text("All agents").tag(nil as EngineKind?)
                ForEach(EngineKind.allCases) { Text($0.label).tag(Optional($0)) }
            }
            .fixedSize().labelsHidden().disabled(activity != nil)
            .onChange(of: agent) { loginError = nil }
            Spacer(minLength: 0)
            if activity != nil {
                ProgressView().controlSize(.small)
                if activity != .discover {
                    Button("Cancel") { activity = nil; signingIn = nil }
                }
            } else {
                Button { activity = .check } label: {
                    Label("Check servers", systemImage: "arrow.clockwise")
                }
                .fixedSize()
            }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .foregroundStyle(Color(ns: Theme.amberText)).font(.system(size: 12))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func group(_ title: String, servers: [MCPServer]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text("\(servers.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            Card {
                ForEach(servers) { server in
                    if server.id != servers.first?.id { Divider() }
                    MCPServerRow(server: server, busy: activity != nil, signingIn: signingIn == server.id) {
                        activity = .login(server.id)
                    }
                }
            }
        }
    }

    private func run(_ action: Activity) async {
        let cwd = folder
        loginError = nil
        var selected = agents
        if case .login(let id) = action {
            signingIn = id
            do {
                try await inventory.signIn(id, cwd: cwd)
            } catch {
                guard !Task.isCancelled else { return }
                loginError = "Sign-in didn’t finish. Try again or use \(id.agent.rawValue) mcp login in Terminal."
                signingIn = nil
                activity = nil
                return
            }
            guard !Task.isCancelled else { return }
            signingIn = nil
            selected = [id.agent]
        }

        let configured = await inventory.discover(cwd: cwd)
        guard !Task.isCancelled else { return }
        if action == .discover {
            for engine in EngineKind.allCases {
                reports[engine] = .init(agent: engine, servers: configured.filter { $0.id.agent == engine })
            }
        } else {
            await withTaskGroup(of: MCPInventory.Report.self) { group in
                for engine in selected {
                    group.addTask { [inventory] in inventory.check(engine, configured: configured, cwd: cwd) }
                }
                for await result in group where !Task.isCancelled { reports[result.agent] = result }
            }
        }
        if !Task.isCancelled { activity = nil }
    }
}

private struct MCPServerRow: View {
    let server: MCPServer
    let busy: Bool
    let signingIn: Bool
    let login: () -> Void
    @State private var showTools = false
    @State private var showHelp = false

    private var name: String { server.id.name }
    private var agent: EngineKind { server.id.agent }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: server.remote ? "globe" : "terminal")
                .font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).font(.system(size: 13, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).help(name)
                if let address = server.address {
                    Text(verbatim: address.hasPrefix("https://") ? String(address.dropFirst(8)) : address)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(address)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                PickerIcon.engine(agent).image(size: 14)
                VStack(alignment: .leading, spacing: 3) {
                    Text(agent.label).font(.system(size: 12))
                    if agent.label != server.source {
                        Text(verbatim: server.source).font(.system(size: 11))
                            .foregroundStyle(.secondary).lineLimit(1).help(server.source)
                    }
                }
            }
            .frame(width: 108, alignment: .leading)
            status.frame(width: 128, alignment: .trailing)
        }
        .frame(minHeight: 33)
        .contentShape(Rectangle())
        .contextMenu { revealConfig }
    }

    @ViewBuilder private var revealConfig: some View {
        if let file = server.file {
            Button("Show \(file.lastPathComponent) in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch server.status {
        case .signIn:
            Button { login() } label: {
                Label(signingIn ? "Signing in…" : "Sign in", systemImage: "key")
            }
            .disabled(busy).accessibilityLabel("Sign in to \(name) with \(agent.label)")
        case .connected:
            if server.tools.isEmpty {
                label("Connected", "checkmark.circle", Theme.green)
            } else {
                Button { showTools = true } label: {
                    HStack(spacing: 5) {
                        label(server.tools.count == 1 ? "1 tool" : "\(server.tools.count) tools", "checkmark.circle", Theme.green)
                        Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help("Connected. Show tools from \(name)")
                .accessibilityLabel("Connected to \(name). Show \(server.tools.count) tools")
                .popover(isPresented: $showTools) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: name).font(.headline)
                            ForEach(server.tools, id: \.self) { tool in
                                Text(verbatim: tool).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: 310, height: min(320, 60 + CGFloat(server.tools.count) * 24))
                }
            }
        case .unchecked: label("Not checked", "minus", Theme.text2)
        case .unavailable: tip("No status", "\(agent.label) didn’t report a connection for this server in the selected folder.")
        case .disabled: label("Disabled", "pause.circle", Theme.text2)
        case .failed:
            tip("Failed to connect", server.remote
                ? "Check the server address and your network connection, then check again."
                : "Check that the command is installed and available in your login shell, then check again.")
        case .invalid: tip("Invalid config", "Check that the server has a valid URL or a command to run.")
        case .approval: tip("Needs approval", "Open Claude Code in this folder to review the project server.")
        case .untrusted: tip("Folder untrusted", "Review this folder in Claude Code before checking again.")
        }
    }

    private func tip(_ title: String, _ explanation: String) -> some View {
        Button { showHelp = true } label: {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "info.circle")
            }
            .font(.system(size: 12))
            .foregroundStyle(Color(ns: server.status.needsAttention ? Theme.amberText : Theme.text2))
        }
        .buttonStyle(.plain)
        .help(explanation)
        .popover(isPresented: $showHelp) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: name).font(.headline)
                Text(explanation).fixedSize(horizontal: false, vertical: true)
                revealConfig
            }
            .frame(width: 240, alignment: .leading).padding(16)
        }
    }

    private func label(_ text: String, _ symbol: String, _ color: NSColor) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 12)).foregroundStyle(Color(ns: color))
    }
}
