import Foundation

/// Claude Code as a harness engine: `claude -p` in stream-json mode, with
/// permission prompts answered by the host over stdio (see the spike report).
final class ClaudeEngine: ChatEngine {
    let kind = EngineKind.claude
    private var requestSeq = 0
    /// Usage of the latest model call, for context %.
    private var lastPromptTokens: Int?
    private var contextWindow: Int?
    /// Output tokens of the turn before the model call now streaming.
    /// Subagent task ids to the tool calls that started them.
    private var taskTools: [String: String] = [:]
    /// Between a message (or a task's report waking it) and its result.
    private(set) var turnRunning = false
    /// Interrupts this app sent that Claude hasn't acknowledged yet.
    private var interrupts: Set<String> = []
    /// Counts what the main agent does, so an acknowledged interrupt can tell
    /// whether a turn answered it.
    private var mainEvents = 0
    /// How long an interrupt's acknowledgement waits for the interrupted turn's
    /// result. Claude sends that result right after acknowledging; between
    /// turns (only a background task was going) nothing follows the ack.
    static var interruptGrace: TimeInterval = 2
    private var tokenBase = 0
    /// Characters streamed in the current model call, for a live estimate.
    private var streamedChars = 0

    let models = [
        ModelOption(id: "fable", label: "Fable", detail: "Newest and most capable, for the hardest problems"),
        ModelOption(id: "opus", label: "Opus", detail: "Most capable, for complex and long-running work", price: 3),
        ModelOption(id: "sonnet", label: "Sonnet", detail: "Smart and fast, for everyday coding", price: 2),
        ModelOption(id: "haiku", label: "Haiku", detail: "Fastest and cheapest, for quick tasks", price: 1),
    ]
    let efforts = [
        EngineOption(id: "low", label: "Low", detail: "Quick answers with light reasoning"),
        EngineOption(id: "medium", label: "Medium", detail: "Balances speed and depth"),
        EngineOption(id: "high", label: "High", detail: "Thinks harder before acting"),
        EngineOption(id: "xhigh", label: "Extra high", detail: "Deeper reasoning for hard problems"),
        EngineOption(id: "max", label: "Max", detail: "As much reasoning as it takes; slowest"),
    ]
    let permissionModes = [
        EngineOption(id: "default", label: "Ask", detail: "Asks before editing files or running commands"),
        EngineOption(id: "acceptEdits", label: "Accept edits", detail: "Edits files on its own; asks before commands"),
        EngineOption(id: "auto", label: "Auto", detail: "Works on its own; a safety check stops risky actions and asks you"),
        EngineOption(id: "plan", label: "Plan", detail: "Reads and plans; changes nothing"),
    ]

    func launch(_ s: HarnessSession, resume: Bool) -> ChatLink.Start {
        let r = s.record
        let a = s.agent
        var argv = [HarnessSessions.binary("claude"), "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                    "--include-partial-messages", "--verbose",
                    // Host-answered permission prompts; the second flag is hidden but required.
                    "--permission-prompts", "host", "--permission-prompt-tool", "stdio"]
        if resume, let sid = r?.engineSessionID {
            argv += ["--resume", sid]
        } else if let f = r?.forkedFrom {
            // A copy of the source conversation under a new id (picked up from init).
            argv += ["--resume", f.engineSessionID, "--fork-session"]
            if let cut = f.cut { argv += ["--resume-session-at", cut] }
        } else {
            let sid = UUID().uuidString.lowercased()
            s.updateRecord { $0.engineSessionID = sid }
            argv += ["--session-id", sid]
        }
        if let local = a?.local { argv += ["--model", local.model] }
        else if let m = s.chosenModel { argv += ["--model", m] }
        if let e = s.chosenEffort { argv += ["--effort", e] }
        if let p = s.chosenPermissionMode, p != "default" { argv += ["--permission-mode", p] }
        if let i = s.combinedInstructions { argv += ["--append-system-prompt", i] }
        argv += Self.loadoutFlags(s, skills: LoadoutCatalog.claudeSkills(cwd: r?.cwd),
                                  integrations: LoadoutCatalog.integrations(cwd: r?.cwd))
        var env = a?.env ?? [:]
        // Wait for MCP servers (claude.ai connectors connect in the background
        // otherwise, and miss the first message).
        env["MCP_CONNECTION_NONBLOCKING"] = "false"
        if let local = a?.local { env.merge(Ollama.claudeEnv(local)) { $1 } }
        return ChatLink.Start(argv: argv, cwd: r?.cwd, env: env)
    }

    func handshake(_ s: HarnessSession) -> [Data] { [] }

    func adopt(_ older: ChatEngine) {
        guard let older = older as? ClaudeEngine else { return }
        taskTools.merge(older.taskTools) { mine, _ in mine }
    }

    /// Skills, integrations, budget and fallback as launch flags. Integrations
    /// are strict: Pitwall's own plus the chosen ones, nothing else.
    static func loadoutFlags(_ s: HarnessSession, skills: [SkillInfo], integrations: [IntegrationInfo]) -> [String] {
        var argv: [String] = []
        var settings: [String: Any] = [:]
        let off = s.skillsOff(in: skills)
        if !off.isEmpty { settings["skillOverrides"] = Dictionary(uniqueKeysWithValues: off.map { ($0, "off") }) }
        let on = s.integrationsOn(in: integrations)
        let onNames = Set(on.map(\.name))
        var servers: [String: Any] = ["pitwall": s.pitwallIntegration]
        for i in on where i.passesSpec { servers[i.name] = i.specObject }
        // Chrome is a flag, and works in strict mode.
        argv.append(on.contains { $0.kind == .chrome } ? "--chrome" : "--no-chrome")
        // Strict mode also drops claude.ai connectors, which can't be written into
        // a config file. With any connector on, everything else that's off is
        // denied by name instead.
        let connectors = on.contains { $0.kind == .connector }
        if connectors {
            let denied = integrations.filter { !onNames.contains($0.name) && $0.kind != .chrome && $0.source != "Codex config" }
            if !denied.isEmpty { settings["deniedMcpServers"] = denied.map { ["serverName": $0.claudeName] } }
        }
        // An agent started from the shell can't be watched or answered: the
        // helper turns those away and points at start_agent.
        settings["hooks"] = ["PreToolUse": [["matcher": "Bash", "hooks": [
            ["type": "command", "command": "\(shellQuote(Sessions.helperPath)) guard", "timeout": 5],
        ]]]]
        if !settings.isEmpty, let d = try? JSONSerialization.data(withJSONObject: settings, options: .sortedKeys) {
            argv += ["--settings", String(decoding: d, as: UTF8.self)]
        }
        let file = PitwallPaths.support.appendingPathComponent("chat-mcp", isDirectory: true).appendingPathComponent(s.id + ".json")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: file, options: .atomic)
            argv += ["--mcp-config", file.path] + (connectors ? [] : ["--strict-mcp-config"])
        }
        if let b = s.resolved(\.budgetUSD)?.value, b > 0 { argv += ["--max-budget-usd", String(format: "%.2f", b)] }
        if let f = s.resolved(\.fallbackModel)?.value, f != s.chosenModel { argv += ["--fallback-model", f] }
        return argv
    }

    // MARK: Reading

    func ingest(tag: Character, json o: [String: Any], session s: HarnessSession) {
        let type = o["type"] as? String
        // The engine started or stopped: no turn runs in a fresh (or dead) process.
        if tag == "m" {
            if o["start"] != nil { s.workflow.processStarted() }
            turnRunning = false
            s.endRunningTasks()
            return
        }
        if tag == "i" { return ingestSent(o, type: type, s) }
        // A subagent's traffic carries the id of the call that started it; its
        // steps nest under that call. Its live typing isn't shown.
        if let parent = o["parent_tool_use_id"] as? String, !parent.isEmpty, type != "control_request" {
            if type == "assistant" { return ingestSubagent(o, parent: parent, s) }
            if type != "user" { return }
        }
        switch type {
        case "rate_limit_event":
            if s.workflow.live, let windows = o["rate_limit_info"] as? [String: Any] { s.quota = QuotaWindow.parse(windows, claude: true) }
        case "system":
            switch o["subtype"] as? String {
            case "task_started":
                guard let tid = o["tool_use_id"] as? String else { break }
                if let task = o["task_id"] as? String { taskTools[task] = tid }
                var sub = Subagent(kind: o["subagent_type"] as? String ?? "agent", description: o["description"] as? String ?? "")
                sub.taskID = o["task_id"] as? String
                sub.shell = o["task_type"] as? String == "local_bash"
                sub.background = o["is_backgrounded"] as? Bool ?? false
                // When it really started, also when this is a replay of the log.
                if let at = Self.written(o) { sub.startedAt = at }
                s.update(tid) { i in if case .tool(var t) = i.kind { t.sub = sub; t.status = .running; i.kind = .tool(t) } }
            case "task_progress":
                guard let tid = o["tool_use_id"] as? String ?? (o["task_id"] as? String).flatMap({ taskTools[$0] }) else { break }
                let doing = o["description"] as? String
                let tokens = (o["usage"] as? [String: Any])?["total_tokens"] as? Int
                s.update(tid) { i in
                    guard case .tool(var t) = i.kind, t.sub != nil else { return }
                    if let doing { t.sub?.doing = doing }
                    if let tokens { t.sub?.tokens = tokens }
                    i.kind = .tool(t)
                }
            case "task_updated", "task_notification":
                let patch = o["patch"] as? [String: Any] ?? o
                // A slow command Claude Code moved to the background partway.
                if patch["is_backgrounded"] as? Bool == true,
                   let tid = o["tool_use_id"] as? String ?? (o["task_id"] as? String).flatMap({ taskTools[$0] }) {
                    s.update(tid) { i in if case .tool(var t) = i.kind, t.sub != nil { t.sub?.background = true; i.kind = .tool(t) } }
                }
                guard let raw = patch["status"] as? String,
                      let tid = o["tool_use_id"] as? String ?? (o["task_id"] as? String).flatMap({ taskTools[$0] }) else { break }
                let status: Subagent.Status = switch raw {
                case "completed": .completed
                case "failed", "error": .failed
                case "killed", "stopped", "cancelled": .stopped
                default: .running
                }
                guard status != .running else { break }
                s.update(tid) { i in
                    guard case .tool(var t) = i.kind, t.sub != nil else { return }
                    if t.sub?.status == .running { t.sub?.endedAt = Self.written(o) ?? Date() }
                    if let f = o["output_file"] as? String, !f.isEmpty { t.sub?.outputFile = f }
                    t.sub?.status = status
                    t.sub?.doing = nil
                    t.status = status == .completed ? .done : .failed
                    i.kind = .tool(t)
                }
                // Its report wakes the main agent for another turn; one the
                // user stopped doesn't (no result follows).
                if o["subtype"] as? String == "task_notification", status != .stopped {
                    turnRunning = true
                    s.beginTurn()
                    if s.state != .waiting { s.setState(.working) }
                }
                // Stopped between turns: nothing is left to wait for.
                if status == .stopped, !turnRunning, s.state == .working, !s.runningSubagents { s.setState(.idle) }
            default: break
            }
            if o["subtype"] as? String == "init" {
                if let m = o["model"] as? String { s.model = m }
                if let sid = o["session_id"] as? String, s.record?.engineSessionID != sid {
                    s.updateRecord { $0.engineSessionID = sid }
                }
            }
        case "stream_event":
            guard let ev = o["event"] as? [String: Any] else { return }
            switch ev["type"] as? String {
            case "message_start":
                mainEvents += 1
                // Claude began a turn of its own accord (a report woke it).
                if !turnRunning {
                    turnRunning = true
                    s.beginTurn()
                    if s.state != .waiting { s.setState(.working) }
                }
                tokenBase = s.turnTokens
                streamedChars = 0
            case "message_delta":
                if let n = (ev["usage"] as? [String: Any])?["output_tokens"] as? Int { s.turnTokens = tokenBase + n }
            case "content_block_start":
                let block = ev["content_block"] as? [String: Any]
                s.liveThinking = block?["type"] as? String == "thinking"
                s.liveText = ""
            case "content_block_delta":
                let d = ev["delta"] as? [String: Any]
                let t = d?["text"] as? String ?? d?["thinking"] as? String ?? (d?["partial_json"] as? String)
                if let t {
                    // Usage only comes at the end of a call; ~4 characters a token until then.
                    streamedChars += t.count
                    s.stream(d?["partial_json"] == nil ? t : nil, tokens: tokenBase + streamedChars / 4)
                }
            default: break
            }
            if s.state != .waiting { s.setState(.working) }
        case "assistant":
            mainEvents += 1
            guard let msg = o["message"] as? [String: Any], let blocks = msg["content"] as? [[String: Any]] else { return }
            let uuid = o["uuid"] as? String ?? UUID().uuidString
            if let m = msg["model"] as? String { s.model = m }
            if let u = msg["usage"] as? [String: Any] {
                lastPromptTokens = (u["input_tokens"] as? Int ?? 0) + (u["cache_read_input_tokens"] as? Int ?? 0)
                    + (u["cache_creation_input_tokens"] as? Int ?? 0)
                updateContext(s)
            }
            for (n, b) in blocks.enumerated() {
                let id = "\(uuid)-\(n)"
                switch b["type"] as? String {
                case "text":
                    let text = b["text"] as? String ?? ""
                    if !text.isEmpty { s.append(ChatItem(id: id, kind: .assistant(text))) }
                    s.liveText = ""
                case "thinking":
                    let text = b["thinking"] as? String ?? ""
                    if !text.isEmpty { s.append(ChatItem(id: id, kind: .thinking(text))) }
                    s.liveText = ""
                case "tool_use":
                    let tid = b["id"] as? String ?? id
                    let name = b["name"] as? String ?? "Tool"
                    let input = b["input"] as? [String: Any] ?? [:]
                    s.append(ChatItem(id: tid, kind: .tool(ToolCall(name: name, summary: Self.summary(name, input),
                                                                    detail: input["description"] as? String,
                                                                    readPath: name == "Read" ? input["file_path"] as? String : nil,
                                                                    diffs: FileDiff.claude(tool: name, input: input),
                                                                    prompt: input["subagent_type"] != nil || name == "Agent" || name == "Task" ? input["prompt"] as? String : nil))))
                    s.liveText = ""
                default: break
                }
            }
            if s.state != .waiting { s.setState(.working) }
        case "user":
            // Tool results.
            guard let msg = o["message"] as? [String: Any], let blocks = msg["content"] as? [[String: Any]] else { return }
            // An edit's result carries the real patch, with line numbers.
            let patch = (o["tool_use_result"] as? [String: Any] ?? o["toolUseResult"] as? [String: Any]).flatMap(FileDiff.claudeResult)
            for b in blocks where b["type"] as? String == "tool_result" {
                guard let tid = b["tool_use_id"] as? String else { continue }
                let isError = b["is_error"] as? Bool ?? false
                let text = Self.text(of: b["content"])
                s.update(tid) { item in
                    guard case .tool(var t) = item.kind else { return }
                    t.result = text
                    if t.sub?.shell == true, let f = Self.outputFile(in: text) {
                        t.sub?.outputFile = f
                        t.sub?.background = true
                    }
                    if let patch, blocks.count == 1 { t.diffs = patch }
                    // A failed edit changed nothing.
                    if isError { t.diffs = nil }
                    // A background subagent's call returns at once; it's done when the subagent is.
                    if t.sub?.status == .running && !isError { item.kind = .tool(t); return }
                    t.status = isError ? (text.contains("denied") || text.contains("said no") || text.contains("rejected") ? .denied : .failed) : .done
                    item.kind = .tool(t)
                }
            }
        case "control_response":
            // Claude acknowledged an interrupt. If no turn was running (a
            // background task kept the chat looking busy), no result follows
            // and the chat would wait for one forever, queueing every message.
            guard let r = o["response"] as? [String: Any], let rid = r["request_id"] as? String,
                  interrupts.remove(rid) != nil else { return }
            let mark = mainEvents
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.interruptGrace) { [weak self, weak s] in
                guard let self, let s, self.mainEvents == mark, self.turnRunning || s.state == .working else { return }
                self.turnRunning = false
                s.liveText = ""
                s.setState(.idle)
                self.flushQueue(s)
            }
        case "control_request":
            mainEvents += 1
            guard let rid = o["request_id"] as? String, let req = o["request"] as? [String: Any],
                  req["subtype"] as? String == "can_use_tool" else { return }
            let tool = req["tool_name"] as? String ?? "Tool"
            let input = req["input"] as? [String: Any] ?? [:]
            let sugg = req["permission_suggestions"] as? [[String: Any]] ?? []
            let raw = (try? JSONSerialization.data(withJSONObject: req)).flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) } ?? [:]
            var ask = PermissionAsk(requestID: rid, toolUseID: req["tool_use_id"] as? String, tool: tool, summary: Self.summary(tool, input),
                                    detail: req["description"] as? String ?? input["description"] as? String,
                                    raw: raw, canAlways: sugg.contains { $0["type"] as? String == "addRules" })
            if tool == "AskUserQuestion", let qs = input["questions"] as? [[String: Any]] {
                ask.questions = qs.compactMap { q in
                    guard let text = q["question"] as? String else { return nil }
                    let opts = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> EngineOption? in
                        guard let l = o["label"] as? String else { return nil }
                        return EngineOption(id: l, label: l, detail: o["description"] as? String ?? "")
                    }
                    return AskQuestion(id: text, header: q["header"] as? String ?? "", text: text, options: opts,
                                       multiSelect: q["multiSelect"] as? Bool ?? false)
                }
                ask.summary = ask.questions?.first?.text ?? "A question"
                ask.canAlways = false
            }
            s.append(ChatItem(id: "ask-" + rid, kind: .ask(ask)))
            s.setState(.waiting)
        case "result":
            mainEvents += 1
            turnRunning = false
            let interrupted = (o["subtype"] as? String) == "error_during_execution"
            // A local model costs nothing; Claude Code's estimate for it is a guess.
            if s.agent?.local == nil, let cost = o["total_cost_usd"] as? Double {
                s.workflow.cost(cost)
                s.costUSD = cost
                s.updateRecord { $0.costUSD = cost }
            }
            if let mu = o["modelUsage"] as? [String: Any] {
                for case let v as [String: Any] in mu.values { if let w = v["contextWindow"] as? Int { contextWindow = w } }
                updateContext(s)
            }
            let secs = (o["duration_ms"] as? Double).map { $0 / 1000 }
            let out = (o["usage"] as? [String: Any])?["output_tokens"] as? Int
            s.append(ChatItem(id: "end-" + (o["uuid"] as? String ?? UUID().uuidString),
                              kind: .turnEnd(TurnSummary(seconds: secs, costUSD: nil, interrupted: interrupted, outputTokens: out))))
            s.liveText = ""
            // Still working while a subagent it started runs on.
            let failed = interrupted || o["is_error"] as? Bool == true
            s.setState(interrupted ? .idle : failed ? .error : s.runningSubagents ? .working : .done)
            s.reportDelegatedTurn(o["result"] as? String ?? (failed ? "The turn stopped." : s.currentAnswer), failed: failed)
            if let text = o["result"] as? String, !text.isEmpty {
                s.updateRecord { $0.preview = String(text.prefix(140)) }
            }
            flushQueue(s)
        default: break
        }
    }

    /// What this app (or another window) sent, as the log recorded it.
    /// A subagent's message: its tool calls and its words, under the parent call.
    private func ingestSubagent(_ o: [String: Any], parent: String, _ s: HarnessSession) {
        guard let msg = o["message"] as? [String: Any], let blocks = msg["content"] as? [[String: Any]] else { return }
        let uuid = o["uuid"] as? String ?? UUID().uuidString
        for (n, b) in blocks.enumerated() {
            switch b["type"] as? String {
            case "text":
                let text = b["text"] as? String ?? ""
                if !text.isEmpty { s.append(ChatItem(id: "\(uuid)-\(n)", kind: .assistant(text), parent: parent)) }
            case "tool_use":
                let tid = b["id"] as? String ?? "\(uuid)-\(n)"
                let name = b["name"] as? String ?? "Tool"
                let input = b["input"] as? [String: Any] ?? [:]
                s.append(ChatItem(id: tid, kind: .tool(ToolCall(name: name, summary: Self.summary(name, input),
                                                                detail: input["description"] as? String,
                                                                readPath: name == "Read" ? input["file_path"] as? String : nil,
                                                                diffs: FileDiff.claude(tool: name, input: input))), parent: parent))
            default: break
            }
        }
    }

    private func ingestSent(_ o: [String: Any], type: String?, _ s: HarnessSession) {
        switch type {
        case "control_request":
            if (o["request"] as? [String: Any])?["subtype"] as? String == "interrupt", let rid = o["request_id"] as? String {
                interrupts.insert(rid)
            }
        case "user":
            guard let msg = o["message"] as? [String: Any] else { return }
            let text = Self.text(of: msg["content"])
            s.append(ChatItem(id: "u-\(s.lines)-\(s.items.count)-\(text.hashValue)", kind: .user(text)))
            mainEvents += 1
            turnRunning = true
            s.beginTurn()
            s.setState(.working)
        case "control_response":
            guard let r = o["response"] as? [String: Any], let rid = r["request_id"] as? String,
                  let inner = r["response"] as? [String: Any], let behavior = inner["behavior"] as? String else { return }
            var toolID: String?
            let picked = (inner["updatedInput"] as? [String: Any])?["answers"] as? [String: String]
            s.update("ask-" + rid) { item in
                guard case .ask(var a) = item.kind else { return }
                a.answer = behavior == "deny" ? .deny : (inner["updatedPermissions"] != nil ? .allowAlways : .allow)
                if let picked { a.answers = picked.mapValues { $0.components(separatedBy: ", ") } }
                item.kind = .ask(a)
                toolID = a.toolUseID
            }
            if let tid = toolID {
                // The tool's clock starts when it's allowed to run.
                s.update(tid) { t in if case .tool(var c) = t.kind { c.startedAt = Date(); t.kind = .tool(c) } }
            }
            let open = s.items.contains { if case .ask(let a) = $0.kind { return a.answer == nil }; return false }
            if !open { s.setState(.working) }
        default: break
        }
    }

    private func updateContext(_ s: HarnessSession) {
        guard let used = lastPromptTokens else { return }
        let window = contextWindow ?? 200_000
        let pct = min(100, Int((Double(used) / Double(window) * 100).rounded()))
        if s.contextPct != pct {
            s.contextPct = pct
            s.updateRecord { $0.contextPct = pct }
        }
    }

    // MARK: Writing

    private func line(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    private func control(_ request: [String: Any]) -> Data {
        requestSeq += 1
        return line(["type": "control_request", "request_id": "pw-\(UUID().uuidString.prefix(8))-\(requestSeq)", "request": request])
    }

    func message(_ text: String, session s: HarnessSession) -> [Data] {
        // Claude reads a message sent mid-turn only after the turn; hold it in
        // the queue so it shows as waiting rather than as sent.
        if s.running, turnRunning {
            s.queued.append(text)
            return []
        }
        return [userLine(text)]
    }

    private func userLine(_ text: String) -> Data {
        // Attached images go as image blocks; the text keeps the list of paths.
        let images = Attachments.split(text).files.filter(Attachments.isImage).compactMap(Attachments.claudeImageBlock)
        let content: Any = images.isEmpty ? text : images + [["type": "text", "text": text]]
        return line(["type": "user", "message": ["role": "user", "content": content], "parent_tool_use_id": NSNull(), "session_id": ""])
    }

    /// The turn ended: what was queued goes as one message. (The queue lives
    /// only in memory, so replaying the log never resends it.)
    private func flushQueue(_ s: HarnessSession) {
        guard !s.queued.isEmpty else { return }
        let text = Attachments.combine(s.queued)
        s.queued.removeAll()
        s.deliver([userLine(text)])
    }

    /// Stop: the running turn; between turns (Claude's interrupt then does
    /// nothing), the subagents and background commands still going.
    func interrupt(_ s: HarnessSession) -> [Data] {
        let tasks = s.runningTaskIDs
        if turnRunning || tasks.isEmpty { return [control(["subtype": "interrupt"])] }
        return tasks.map { control(["subtype": "stop_task", "task_id": $0]) }
    }

    func stop(_ sub: Subagent, session s: HarnessSession) -> [Data] {
        sub.taskID.map { [control(["subtype": "stop_task", "task_id": $0])] } ?? []
    }

    func answer(_ ask: PermissionAsk, _ answer: PermissionAsk.Answer, session s: HarnessSession) -> [Data] {
        let raw = (try? JSONEncoder().encode(ask.raw)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var response: [String: Any]
        switch answer {
        case .deny, .expired:
            response = ["behavior": "deny", "message": "The user said no in Pitwall."]
        case .allow, .allowAlways:
            response = ["behavior": "allow", "updatedInput": raw["input"] ?? [:]]
            if answer == .allowAlways, let sugg = raw["permission_suggestions"] as? [[String: Any]] {
                // Only the rule, and only for this session: echoing every
                // suggestion also switches modes and writes project settings.
                let rules = sugg.filter { $0["type"] as? String == "addRules" }.map { r -> [String: Any] in
                    var r = r
                    r["destination"] = "session"
                    return r
                }
                if !rules.isEmpty { response["updatedPermissions"] = rules }
            }
        }
        return [line(["type": "control_response",
                      "response": ["subtype": "success", "request_id": ask.requestID, "response": response]])]
    }

    /// AskUserQuestion takes its answers in the tool's input, keyed by question text;
    /// several picks are joined with ", ".
    func answerQuestions(_ ask: PermissionAsk, _ answers: [String: [String]], session s: HarnessSession) -> [Data] {
        let raw = (try? JSONEncoder().encode(ask.raw)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var input = raw["input"] as? [String: Any] ?? [:]
        input["answers"] = answers.mapValues { $0.joined(separator: ", ") }
        return [line(["type": "control_response",
                      "response": ["subtype": "success", "request_id": ask.requestID,
                                   "response": ["behavior": "allow", "updatedInput": input]]])]
    }

    func setModel(_ model: String, session s: HarnessSession) -> [Data] {
        [control(["subtype": "set_model", "model": model])]
    }

    func setEffort(_ effort: String, session s: HarnessSession) -> [Data] {
        // There's no set_effort; flag settings take effect on the next turn.
        [control(["subtype": "apply_flag_settings", "settings": ["effortLevel": effort]])]
    }

    func setPermissionMode(_ mode: String, session s: HarnessSession) -> [Data] {
        [control(["subtype": "set_permission_mode", "mode": mode])]
    }

    // MARK: Helpers

    private static let isoDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// When Claude Code wrote this line.
    static func written(_ o: [String: Any]) -> Date? { (o["written_at"] as? String).flatMap(isoDate.date) }

    /// The file a background command's result says its output goes to.
    static func outputFile(in result: String) -> String? {
        guard let r = result.range(of: #"(?<=Output is being written to: )/.+?\.output"#, options: .regularExpression) else { return nil }
        return String(result[r])
    }

    static func text(of content: Any?) -> String {
        if let s = content as? String { return s }
        if let parts = content as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    static func summary(_ tool: String, _ input: [String: Any]) -> String {
        if let c = input["command"] as? String { return c }
        if let f = input["file_path"] as? String ?? input["notebook_path"] as? String { return (f as NSString).lastPathComponent }
        if let p = input["pattern"] as? String { return p }
        if let u = input["url"] as? String { return u }
        if let q = input["query"] as? String { return q }
        if let d = input["description"] as? String { return d }
        if tool.hasPrefix("mcp__") { return tool.split(separator: "__").dropFirst().joined(separator: " › ") }
        return ""
    }
}
