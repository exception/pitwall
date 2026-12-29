import Foundation

/// A small MCP server (stdio, newline-delimited JSON-RPC) exposing the canvas
/// to agents: they can open tiles, read other terminals, and report status.
final class MCPServer {
    struct Tool {
        let name: String
        let description: String
        let schema: [String: Any]
        let handler: ([String: Any]) throws -> String
    }

    /// A harness chat gets the canvas tools that make sense without a tile of
    /// its own, plus start_agent to delegate work to child chats.
    private static let chatTools: Set<String> = [
        "start_agent", "list_tiles", "list_boards", "list_links", "send_message", "read_tile", "open",
        "open_terminal", "watch_command", "wait_for", "follow_pr", "search_terminals", "close_tile", "send_to_phone",
        "aws_sign_in",
    ]

    /// A remote agent's tools, by what it may do (Settings → Macs → Remote agents).
    private static let remoteTools: [String: Set<String>] = [
        "see": ["list_boards", "list_tiles", "read_tile", "search_terminals"],
        "talk": ["list_boards", "list_tiles", "read_tile", "search_terminals", "send_message", "read_messages"],
        "full": ["list_boards", "list_tiles", "read_tile", "search_terminals", "send_message", "read_messages",
                 "start_agent", "open_terminal", "watch_command", "close_tile"],
    ]

    private var visibleTools: [Tool] {
        if Control.remoteID != nil {
            let allowed = Self.remoteTools[Control.remoteLevel] ?? Self.remoteTools["see"]!
            return tools.filter { allowed.contains($0.name) }
        }
        return Control.chatID == nil ? tools.filter { $0.name != "start_agent" } : tools.filter { Self.chatTools.contains($0.name) }
    }

    private static let tileInstructions = "Pitwall is the infinite canvas this agent's terminal lives on. Use set_status to keep the user informed, open to show files or dev servers, open_terminal to start helpers, watch_command to run tests or builds you want the user to see, and follow_pr to track CI on your pull request. To work with another repo, use list_boards and open_portal. To wait on CI, a deploy or a rollout, call wait_for and end your turn: Pitwall wakes you with the result, so never block on gh run watch, sleep or polling loops. If an AWS command fails because the SSO login expired, call aws_sign_in; don't ask the user to run aws sso login."

    private static let remoteInstructions = "Pitwall is a Mac app where the user runs AI coding agents (Claude Code, Codex) as terminal tiles on boards (one per project). You reach it remotely. Use list_boards and list_tiles to see what's going on, read_tile to read a terminal or agent, search_terminals to find output. Depending on what the user allowed: send_message gives an agent on the wall a message (it can reply; read replies with read_messages), and start_agent starts a new agent on a board (pass board; cwd is a path on the user's Mac). Paths are on the Mac, not on your machine."

    private static let chatInstructions = "You are a Pitwall harness agent. Pitwall also has a canvas (the wall) of terminals and agents. To hand off a substantial, separable piece of work, call start_agent: it starts a Claude Code or Codex child chat in this workspace (whichever the user asks for, even if it isn't you: 'have Codex design it' means agent codex; pass model and effort too when named), in its own git worktree by default, and Pitwall sends you its result as a new message when it finishes a turn. Then end your turn instead of polling. When the user writes @Name, like @Astra, @Opus or @Codex, they mean that model: 'ask @Astra to do it' means call start_agent with model \"Astra\", just the name (Pitwall finds the provider), and put everything it needs from this conversation in the task. Never run `codex exec` or `claude -p` in the shell to delegate work: the user can't see or answer those. To continue in a worktree that already exists, pass it as cwd with worktree false. Talk to agents you started with send_message, check their status with list_links. list_links also lists the other harness chats in this workspace (kind \"harness\"); message any of them with send_message and its id. Paired true means the user paired that chat with yours to work together. Harness chats aren't tiles, so list_tiles never shows them. Use open to show the user files or dev servers on the wall, and wait_for for CI, deploys or rollouts (end your turn; the result comes back as a message). If an AWS command fails because the SSO login expired, call aws_sign_in; don't ask the user to run aws sso login."

    private lazy var tools: [Tool] = [
        Tool(name: "start_agent",
             description: Control.remoteID != nil
                ? "Start a Claude Code or Codex agent on a Pitwall board, in a new worktree by default. Returns the tile id for read_tile and send_message."
                : "Delegate a task to a new Claude Code or Codex child chat in this workspace, in a new git worktree by default. Returns a chat id for send_message and list_links. End your turn after starting it. Pitwall sends you its final answer or failure as a new message.",
             schema: ["type": "object", "properties": [
                "task": ["type": "string", "description": "The complete task: what to do, where, and what done looks like. The agent doesn't see this conversation."],
                "agent": ["type": "string", "enum": ["claude", "codex"], "description": "Which agent (default claude). When the user asks for Codex (or Claude) by name, use that one."],
                "model": ["type": "string", "description": "Model for that agent, when the user names one: Claude Code takes fable, opus, sonnet, haiku or a full id; Codex a GPT model id. For an @mention pass the name as written (Astra): Pitwall finds the provider. Leave out for its default."],
                "effort": ["type": "string", "description": "Reasoning effort when the user asks for one: low, medium, high, xhigh or max."],
                "cwd": ["type": "string", "description": "Repository or folder (absolute). Defaults to this chat's folder."],
                "worktree": ["type": "boolean", "description": "Work in its own git worktree and branch (default true). Use false for read-only tasks, or to continue in an existing worktree passed as cwd."],
                "board": ["type": "string", "description": "Board id or name to start it on (remote agents: see list_boards). Its folder is the default cwd."],
             ], "required": ["task"]]) { a in
            var args: [String: String] = ["task": a["task"] as? String ?? "",
                                          "cwd": a["cwd"] as? String ?? "",
                                          "agent": a["agent"] as? String ?? "claude"]
            args["worktree"] = (a["worktree"] as? Bool ?? true) ? "1" : "0"
            if let b = a["board"] as? String, !b.isEmpty { args["board"] = b }
            for k in ["model", "effort"] { if let v = a[k] as? String, !v.isEmpty { args[k] = v } }
            let id = try self.call("agent.new", args: args)
            if Control.remoteID != nil { return "Started wall agent in tile \(id). Check on it with read_tile; it can message you, and you read that with read_messages." }
            if id.hasPrefix("h-") {
                return "Started Harness chat \(id). Pitwall will send its final answer here. End your turn now."
            }
            return "Started wall agent in tile \(id). Pitwall will send its result here."
        },
        Tool(name: "list_tiles",
             description: "List the tiles on the Pitwall canvas board this agent runs in (or another board): id, kind, title, cwd, agent status, branch.",
             schema: ["type": "object", "properties": [
                "board": ["type": "string", "description": "Board id or name (default: your board)."],
             ]]) { a in
            var args: [String: String] = [:]
            if let b = a["board"] as? String, !b.isEmpty { args["board"] = b }
            return try self.call("tile.list", args: args)
        },
        Tool(name: "list_boards",
             description: "List the user's Pitwall boards (each is usually one project folder or repo): id, name, root folder, whether it's the board you're on (\"yours\"), and how many agents it has. Use with open_portal to work with another repo.",
             schema: ["type": "object", "properties": [:]]) { _ in
            try self.call("board.list")
        },
        Tool(name: "open_portal",
             description: "Open a portal to another board: start a new agent there (in a fresh git worktree of that board's repo) on a task, or connect to an agent already on that board (tile_id from list_tiles with board; a task, if given, is sent to it as a message). Then talk to it with send_message; it appears in list_links with relation \"portal\". Use this when the work needs changes in another repo. The user's view doesn't change.",
             schema: ["type": "object", "properties": [
                "board": ["type": "string", "description": "Board id or name (see list_boards)."],
                "task": ["type": "string", "description": "What the agent on the other side should do. Required to start a new agent."],
                "tile_id": ["type": "string", "description": "Connect to this existing agent on that board instead of starting one."],
                "worktree": ["type": "boolean", "description": "Start the new agent in its own git worktree (default true)."],
             ], "required": ["board"]]) { a in
            var args: [String: String] = ["board": a["board"] as? String ?? ""]
            if let t = a["task"] as? String { args["task"] = t }
            if let t = a["tile_id"] as? String { args["to"] = t }
            if let w = a["worktree"] as? Bool, !w { args["worktree"] = "0" }
            return try self.call("portal.open", args: args)
        },
        Tool(name: "close_portal",
             description: "Close a portal you no longer need. The other agent keeps running.",
             schema: ["type": "object", "properties": [
                "tile_id": ["type": "string", "description": "The agent on the other side."],
             ], "required": ["tile_id"]]) { a in
            try self.call("portal.close", args: ["to": a["tile_id"] as? String ?? ""])
        },
        Tool(name: "open_terminal",
             description: "Open a new terminal tile next to this one. Optionally run a command in it (for example a dev server, a test watcher, or another agent).",
             schema: ["type": "object", "properties": [
                "cwd": ["type": "string", "description": "Working directory (absolute). Defaults to this tile's directory."],
                "command": ["type": "string", "description": "Shell command to run in the new tile."],
                "title": ["type": "string", "description": "Tile title."],
             ]]) { a in
            var args: [String: String] = [:]
            for k in ["cwd", "command", "title"] { if let v = a[k] as? String { args[k] = v } }
            if args["cwd"] == nil { args["cwd"] = FileManager.default.currentDirectoryPath }
            return try self.call("tile.new", args: args)
        },
        Tool(name: "watch_command",
             description: "Run a command (tests, a build, a deploy) in a watch tile linked to you. The tile turns red when the command fails, and the user can send the failure back to you.",
             schema: ["type": "object", "properties": [
                "command": ["type": "string", "description": "Shell command to run and watch."],
                "cwd": ["type": "string", "description": "Working directory (absolute). Defaults to this tile's directory."],
             ], "required": ["command"]]) { a in
            var args: [String: String] = ["cwd": a["cwd"] as? String ?? FileManager.default.currentDirectoryPath]
            args["command"] = a["command"] as? String ?? ""
            return try self.call("tile.watch", args: args)
        },
        Tool(name: "wait_for",
             description: "Wait for something slow without blocking: a GitHub Actions run, a pull request's CI checks, or any command that exits when the thing is done (a deploy, a rollout). Pitwall watches it in a tile linked to you and, when it finishes, sends you the result (success or failure, with the last output) as a new message. Call this, then END YOUR TURN. Prefer it over `gh run watch`, `gh pr checks --watch`, `kubectl rollout status`, sleep or polling loops.",
             schema: ["type": "object", "properties": [
                "run": ["type": "string", "description": "GitHub Actions run id or URL."],
                "pr": ["type": "string", "description": "Pull request number or URL: waits for its checks."],
                "command": ["type": "string", "description": "Any shell command that blocks until done; exit 0 means success."],
                "then": ["type": "string", "description": "What you plan to do once it's done (sent back to you with the result)."],
                "cwd": ["type": "string", "description": "Working directory (absolute). Defaults to this tile's directory."],
             ]]) { a in
            var args: [String: String] = ["cwd": a["cwd"] as? String ?? FileManager.default.currentDirectoryPath]
            for k in ["run", "pr", "command", "then"] {
                if let v = a[k] as? String { args[k] = v } else if let n = a[k] as? Int { args[k] = String(n) }
            }
            return try self.call("tile.wait", args: args)
        },
        Tool(name: "search_terminals",
             description: "Search the output history of every terminal and agent on the user's canvas (all boards). Useful to find an error another tile printed, a URL, or what a command output earlier. Wrap in /slashes/ for a regex.",
             schema: ["type": "object", "properties": [
                "query": ["type": "string", "description": "Text (case-insensitive) or /regex/."],
             ], "required": ["query"]]) { a in
            try self.call("search", args: ["query": a["query"] as? String ?? "", "limit": "40"])
        },
        Tool(name: "follow_pr",
             description: "Show a GitHub pull request as a tile linked to you, with live CI checks and review comments. Defaults to the PR for the current branch. Failures can be sent back to you.",
             schema: ["type": "object", "properties": [
                "pr": ["type": "string", "description": "PR number or URL. Omit for the current branch's PR."],
                "cwd": ["type": "string", "description": "Repository directory (absolute). Defaults to this tile's directory."],
             ]]) { a in
            var args: [String: String] = ["cwd": a["cwd"] as? String ?? FileManager.default.currentDirectoryPath]
            if let r = a["pr"] as? String { args["ref"] = r }
            args["explain"] = "1"
            return try self.call("tile.pr", args: args)
        },
        Tool(name: "open",
             description: "Open a file (markdown, code, image), a folder, or a URL (e.g. a localhost dev server) as a tile on the canvas.",
             schema: ["type": "object", "properties": [
                "target": ["type": "string", "description": "Absolute file path, or http(s) URL."],
             ], "required": ["target"]]) { a in
            try self.call("tile.open", args: ["target": a["target"] as? String ?? ""])
        },
        Tool(name: "read_tile",
             description: "Read the recent output of another terminal tile (e.g. to check a dev server's logs or another agent's progress).",
             schema: ["type": "object", "properties": [
                "tile_id": ["type": "string"],
                "bytes": ["type": "integer", "description": "How many trailing bytes to read (default 16000)."],
             ], "required": ["tile_id"]]) { a in
            try self.call("tile.read", tile: a["tile_id"] as? String,
                          args: ["bytes": String(a["bytes"] as? Int ?? 16000), "plain": "1"])
        },
        Tool(name: "set_status",
             description: "Report this agent's status on its tile so the user sees it at a glance. state: working | waiting | done | error | idle.",
             schema: ["type": "object", "properties": [
                "state": ["type": "string", "enum": ["working", "waiting", "done", "error", "idle"]],
                "message": ["type": "string", "description": "Short summary shown on the tile."],
             ], "required": ["state"]]) { a in
            try self.call("agent.status", args: ["state": a["state"] as? String ?? "idle",
                                                 "message": a["message"] as? String ?? ""])
        },
        Tool(name: "list_links",
             description: "List the tiles this agent is connected to on the canvas (its parent, the agents it spawned, and tiles the user linked by hand), and agents on other boards connected through a portal (relation \"portal\"). For Harness, lists delegated chats (relation \"started\"), the chat that started you (\"started you\"), other chats in your workspace (\"paired\" or \"workspace\"), and tiles you started. Linked agents, and chats of one workspace, can message each other.",
             schema: ["type": "object", "properties": [:]]) { _ in
            try self.call("link.list")
        },
        Tool(name: "send_message",
             description: "Send a message to a Harness chat or a connected tile's agent. If it is idle it receives the message as a new prompt; if it is busy it receives it as soon as it finishes its current turn. Use list_links to find chat or tile ids.",
             schema: ["type": "object", "properties": [
                "tile_id": ["type": "string", "description": "A linked or portal-connected tile id, or the id (h-…) of a harness chat in your workspace. Returns delivered, or queued if it isn't running."],
                "text": ["type": "string"],
             ], "required": ["tile_id", "text"]]) { a in
            try self.call("link.send", tile: a["tile_id"] as? String, args: ["text": a["text"] as? String ?? ""])
        },
        Tool(name: "read_messages",
             description: "Read (and clear) messages other linked agents have sent to this agent.",
             schema: ["type": "object", "properties": [:]]) { _ in
            try self.call("link.inbox")
        },
        Tool(name: "send_to_phone",
             description: "Send the user a message on their phone (Telegram), optionally with files: screenshots and images arrive as photos, other files as documents, and HTML files (reports, prototypes) can also be opened rendered from the message. It's highlighted in Pitwall too. Use it when the user asks you to send them something, or for a result worth their attention while away (a finished deliverable, a screenshot to review), not for routine progress. At most 10 an hour.",
             schema: ["type": "object", "properties": [
                "text": ["type": "string", "description": "The message. Markdown **bold** and ``` code blocks render."],
                "title": ["type": "string", "description": "A short headline, shown bold above the message."],
                "files": ["type": "array", "items": ["type": "string"], "description": "Files to attach (absolute paths, or relative to your working directory). Up to 10, 50 MB each."],
             ], "required": ["text"]]) { a in
            var args: [String: String] = ["text": a["text"] as? String ?? "", "cwd": FileManager.default.currentDirectoryPath]
            if let t = a["title"] as? String { args["title"] = t }
            if let f = a["files"] as? [String] { args["files"] = f.joined(separator: "\n") }
            else if let f = a["files"] as? String { args["files"] = f }
            return try self.call("phone.send", args: args)
        },
        Tool(name: "aws_sign_in",
             description: "Get the user to sign this Mac in to AWS SSO, here or from their phone. Use it when an AWS command fails because the SSO session or token expired, instead of running `aws sso login` or telling the user to run it. Pitwall shows them a sign-in button, and sends the link to their phone if they're away; call this, then END YOUR TURN: you get a message when they've signed in, or if it failed or expired.",
             schema: ["type": "object", "properties": [
                "session": ["type": "string", "description": "The SSO session or profile name from ~/.aws/config. Can be left out if there's only one session."],
             ]]) { a in
            let r = try Control.send("sso.start", args: ["name": a["session"] as? String ?? "", "wake": "1"])
            if !r.ok { throw NSError(domain: "pitwall", code: 1, userInfo: [NSLocalizedDescriptionKey: r.error ?? "failed"]) }
            var id = ""
            if case .object(let o)? = r.result { id = o["id"]?.stringValue ?? "" }
            return "Asked the user to sign in to AWS (\(id)). End your turn; Pitwall messages you when it's done."
        },
        Tool(name: "close_tile",
             description: "Close a tile on the canvas.",
             schema: ["type": "object", "properties": ["tile_id": ["type": "string"]], "required": ["tile_id"]]) { a in
            try self.call("tile.close", tile: a["tile_id"] as? String)
        },
    ]

    private func call(_ cmd: String, tile: String? = nil, args: [String: String] = [:]) throws -> String {
        let res = try Control.send(cmd, tile: tile, args: args)
        if !res.ok { throw NSError(domain: "pitwall", code: 1, userInfo: [NSLocalizedDescriptionKey: res.error ?? "failed"]) }
        guard let r = res.result else { return "ok" }
        if let s = r.stringValue { return s }
        return String(decoding: (try? Wire.encoder.encode(r)) ?? Data(), as: UTF8.self)
    }

    func run() -> Never {
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = msg["id"]
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil else { continue } // notification
            switch method {
            case "initialize":
                respond(id, result: [
                    "protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                    "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "pitwall", "version": "0.1.0"],
                    "instructions": Control.remoteID != nil ? Self.remoteInstructions : Control.chatID == nil ? Self.tileInstructions : Self.chatInstructions,
                ])
            case "ping":
                respond(id, result: [:])
            case "tools/list":
                respond(id, result: ["tools": visibleTools.map {
                    ["name": $0.name, "description": $0.description, "inputSchema": $0.schema]
                }])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                guard let tool = visibleTools.first(where: { $0.name == name }) else {
                    respond(id, error: (-32602, "unknown tool \(name)")); continue
                }
                do {
                    let text = try tool.handler(args)
                    respond(id, result: ["content": [["type": "text", "text": text]]])
                } catch {
                    respond(id, result: ["content": [["type": "text", "text": "\(error.localizedDescription)"]], "isError": true])
                }
            default:
                respond(id, error: (-32601, "method not found"))
            }
        }
        exit(0)
    }

    private func respond(_ id: Any?, result: [String: Any]? = nil, error: (Int, String)? = nil) {
        var obj: [String: Any] = ["jsonrpc": "2.0", "id": id ?? NSNull()]
        if let result { obj["result"] = result }
        if let error { obj["error"] = ["code": error.0, "message": error.1] }
        if let d = try? JSONSerialization.data(withJSONObject: obj) {
            FileHandle.standardOutput.write(d)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }
}
