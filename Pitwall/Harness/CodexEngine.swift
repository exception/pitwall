import Foundation

/// Codex as a harness engine: `codex app-server` speaking JSON-RPC over stdio
/// (see the spike report). One app-server per chat, one thread in it.
///
/// Everything sent and received is in the daemon's log, so this rebuilds its
/// state (thread, turn, pending requests) by replaying it on reconnect.
final class CodexEngine: ChatEngine {
    let kind = EngineKind.codex

    /// Codex's own list (fetched at launch and cached; see `CodexModels`),
    /// with a couple of models to show before it has ever answered.
    var models: [ModelOption] { CodexModels.shared.list ?? Self.fallbackModels }
    static let fallbackModels = [
        ModelOption(id: "gpt-6.2-sol", label: "GPT-6.2-Sol", detail: "Fast, go-to model for coding and everyday work.", isDefault: true),
        ModelOption(id: "gpt-6-luna", label: "GPT-6-Luna", detail: "Fast and affordable model for easier tasks."),
    ]
    /// For pickers outside a chat (Settings).
    static var knownModels: [ModelOption]? { CodexModels.shared.list }
    let efforts = [
        EngineOption(id: "low", label: "Low", detail: "Fast responses with lighter reasoning"),
        EngineOption(id: "medium", label: "Medium", detail: "Balances speed and reasoning depth"),
        EngineOption(id: "high", label: "High", detail: "Greater reasoning depth for complex problems"),
        EngineOption(id: "xhigh", label: "Extra high", detail: "Extra high reasoning depth"),
        EngineOption(id: "max", label: "Max", detail: "Maximum reasoning depth for the hardest problems"),
    ]
    /// Approval policy, named for what the user feels.
    let permissionModes = [
        EngineOption(id: "untrusted", label: "Ask", detail: "Asks before anything that isn't known to be safe"),
        EngineOption(id: "on-request", label: "Auto in sandbox", detail: "Works freely inside a sandbox; asks to step outside it"),
        EngineOption(id: "auto_review", label: "Approve for me", detail: "Codex reviews requests and can approve or deny them on your behalf."),
        EngineOption(id: "read-only", label: "Read only", detail: "Reads files; asks before any change"),
    ]

    private var threadID: String?
    private var turnID: String?
    /// Our requests waiting for a reply, by id: the method.
    private var pending: [Int: String] = [:]
    /// Messages typed before there was a thread, or while a turn runs.
    /// A question the agent asked with request_user_input; the next message answers it.
    private var question: (id: Any, ids: [String])?
    /// Resuming failed; the next message starts a new thread first.
    private var needsThread = false
    /// Ids that can't collide with an earlier run of this chat.
    private var nextID = Int(Date().timeIntervalSince1970 * 1000) % 1_000_000_000_000
    private var outputAtTurnStart = 0
    private var totalOutput = 0
    private var streamedChars = 0

    // Subagents: threads of their own on this same connection.
    /// Their threads, to the item in this chat that stands for each.
    private var children: [String: String] = [:]
    /// The turn each is in, while it works.
    private var childTurns: [String: String] = [:]

    /// The running turn asks about nearly everything. Codex fixes that when a
    /// turn starts, so it can only be loosened by going on in a new one.
    private var strictTurn = false
    /// The user switched this strict turn to an auto mode: at its next approval,
    /// stop it and carry on under the new mode. Never replayed.
    private var loosening = false
    var permissionsApplyNow: Bool { loosening }

    // MARK: Launch

    /// These plugins deliver notifications to Warp. Its Claude hook can return
    /// terminalSequence, which is not valid Codex hook output. Only override
    /// them in Pitwall processes, leaving all other integrations and hooks alone.
    static let launchOptions = [
        "-c", "plugins.warp@claude-code-warp.enabled=false",
        "-c", "plugins.warp@codex-warp.enabled=false",
    ]
    static var terminalCommand: String { (["codex"] + launchOptions).map(shellQuote).joined(separator: " ") }
    static var serverArguments: [String] { ["app-server"] + launchOptions }

    func launch(_ s: HarnessSession, resume: Bool) -> ChatLink.Start {
        // A fresh process knows no turn; replayed state is history.
        turnID = nil
        pending = [:]
        return ChatLink.Start(argv: [HarnessSessions.binary("codex")] + Self.serverArguments, cwd: s.record?.cwd, env: s.agent?.env ?? [:])
    }

    func handshake(_ s: HarnessSession) -> [Data] {
        let r = s.record
        let a = s.agent
        var out = [request("initialize", ["clientInfo": ["name": "pitwall", "title": "Pitwall", "version": Self.appVersion],
                                         "capabilities": ["experimentalApi": true]]),
                   line(["method": "initialized", "params": [String: Any]()])]
        var params = Self.policy(s.chosenPermissionMode)
        if let cwd = r?.cwd { params["cwd"] = cwd }
        params.merge(modelParams(s)) { $1 }
        if let i = s.combinedInstructions { params["developerInstructions"] = i }
        params["config"] = Self.threadConfig(s, skills: Self.knownSkills, integrations: LoadoutCatalog.integrations(cwd: r?.cwd))
        _ = a
        if let tid = r?.engineSessionID {
            threadID = tid
            params["threadId"] = tid
            params["excludeTurns"] = true
            out.append(request("thread/resume", params))
        } else if let f = r?.forkedFrom {
            params["threadId"] = f.engineSessionID
            if let cut = f.cut { params["lastTurnId"] = cut }
            params["excludeTurns"] = true
            out.append(request("thread/fork", params))
        } else {
            out.append(request("thread/start", params))
        }
        out.append(request("model/list", [:]))
        out.append(request("skills/list", ["cwds": [r?.cwd].compactMap { $0 }]))
        return out
    }

    /// The model, or a local one through Codex's built-in Ollama provider.
    private func modelParams(_ s: HarnessSession) -> [String: Any] {
        if let local = s.agent?.local { return ["model": local.model, "modelProvider": local.provider] }
        if let m = s.chosenModel { return ["model": m] }
        return [:]
    }

    /// Codex has no "ask about everything" mode; untrusted is the closest.
    static func policy(_ mode: String?) -> [String: Any] {
        let onRequest = ["on-request", "read-only", "auto_review"].contains(mode ?? "")
        return ["approvalPolicy": onRequest ? "on-request" : "untrusted",
                "approvalsReviewer": mode == "auto_review" ? "auto_review" : "user",
                "sandbox": mode == "read-only" ? "read-only" : "workspace-write"]
    }

    static func turnPolicy(_ mode: String?) -> [String: Any] {
        var p = policy(mode)
        let sandbox: [String: Any] = p["sandbox"] as? String == "read-only"
            ? ["type": "readOnly"] : ["type": "workspaceWrite", "networkAccess": false]
        p["sandbox"] = nil
        p["sandboxPolicy"] = sandbox
        return p
    }

    // MARK: Reading

    func carry(_ json: [String: Any]) {
        let usage = (json["params"] as? [String: Any])?["tokenUsage"] as? [String: Any]
        if let out = (usage?["total"] as? [String: Any])?["outputTokens"] as? Int { totalOutput = out }
    }

    func adopt(_ older: ChatEngine) {
        guard let older = older as? CodexEngine else { return }
        children.merge(older.children) { mine, _ in mine }
    }

    func ingest(tag: Character, json o: [String: Any], session s: HarnessSession) {
        if tag == "i" { return ingestSent(o, s) }
        if tag == "m" {
            // A process started or stopped: no subagent runs on in it.
            childTurns = [:]
            loosening = false
            s.endRunningTasks()
            return
        }
        let method = o["method"] as? String
        let params = o["params"] as? [String: Any] ?? [:]
        // A reply to one of our requests.
        if method == nil, let id = o["id"] as? Int {
            return reply(id: id, result: o["result"] as? [String: Any], error: o["error"] as? [String: Any], s)
        }
        // A request from the server: approvals and questions.
        if let method, o["id"] != nil {
            return serverRequest(method, id: o["id"]!, params: params, s)
        }
        // Every thread of this server reports here. A subagent's traffic goes
        // under its own item: its turn ending isn't this chat's turn ending.
        if let method, let t = params["threadId"] as? String, let mine = threadID, t != mine {
            return ingestChild(method, params, thread: t, s)
        }
        switch method {
        case "thread/started":
            if let t = params["thread"] as? [String: Any], let id = t["id"] as? String,
               t["parentThreadId"] as? String == nil, children[id] == nil { gotThread(id, s) }
        case "turn/started":
            let turn = params["turn"] as? [String: Any]
            turnID = turn?["id"] as? String
            outputAtTurnStart = totalOutput
            s.beginTurn()
            // Reconnecting to a long-running turn should preserve its actual elapsed time.
            if let timestamp = turn?["startedAt"] as? TimeInterval, timestamp > 0 {
                s.turnStartedAt = min(Date(), Date(timeIntervalSince1970: timestamp))
            }
            if s.state != .waiting { s.setState(.working) }
        case "turn/completed":
            let t = params["turn"] as? [String: Any] ?? [:]
            turnID = nil
            let status = t["status"] as? String
            let carryOn = loosening && status == "interrupted"
            loosening = false
            if carryOn, let tid = threadID {
                s.liveText = ""
                s.skipDelegatedReport()
                let label = permissionModes.first { $0.id == s.chosenPermissionMode }?.label ?? "auto"
                s.deliver([turnStart("Permissions are now “\(label)”. Carry on where you left off, starting with the step that was waiting.", thread: tid, s)])
                return
            }
            if status == "failed", let err = (t["error"] as? [String: Any])?["message"] as? String {
                s.append(ChatItem(id: "err-" + (t["id"] as? String ?? UUID().uuidString), kind: .notice(err, isError: true)))
            }
            let secs = (t["durationMs"] as? Double).map { $0 / 1000 }
            s.append(ChatItem(id: "end-" + (t["id"] as? String ?? UUID().uuidString),
                              kind: .turnEnd(TurnSummary(seconds: secs, costUSD: nil, interrupted: status == "interrupted",
                                                         outputTokens: totalOutput - outputAtTurnStart))))
            s.liveText = ""
            s.setState(status == "failed" ? .error : status == "interrupted" ? .idle : .done)
            let failed = status == "failed" || status == "interrupted"
            let answer = failed ? (t["error"] as? [String: Any])?["message"] as? String : s.currentAnswer
            s.reportDelegatedTurn(answer, failed: failed)
            if let answer { s.updateRecord { $0.preview = String(answer.prefix(140)) } }
            flushQueue(s)
        case "item/started":
            itemStarted(params["item"] as? [String: Any] ?? [:], s)
        case "item/completed":
            itemCompleted(params["item"] as? [String: Any] ?? [:], s)
        case "item/agentMessage/delta":
            if let d = params["delta"] as? String { streamed(d, thinking: false, s) }
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            if let d = params["delta"] as? String { streamed(d, thinking: true, s) }
        case "account/rateLimits/updated":
            if s.workflow.live, let windows = params["rateLimits"] as? [String: Any] { s.quota = QuotaWindow.parse(windows) }
        case "thread/tokenUsage/updated":
            guard let u = params["tokenUsage"] as? [String: Any] else { return }
            if let total = u["total"] as? [String: Any], let out = total["outputTokens"] as? Int {
                totalOutput = out
                s.turnTokens = max(0, out - outputAtTurnStart)
                // Use the reported total for the cap and per-task usage.
                if let all = total["totalTokens"] as? Int, s.record?.tokensUsed != all {
                    s.updateRecord { $0.tokensUsed = all }
                }
            }
            if let last = u["last"] as? [String: Any], let window = u["modelContextWindow"] as? Int, window > 0 {
                let used = last["inputTokens"] as? Int ?? 0
                let pct = min(100, Int((Double(used) / Double(window) * 100).rounded()))
                if s.contextPct != pct { s.contextPct = pct; s.updateRecord { $0.contextPct = pct } }
            }
        case "serverRequest/resolved":
            // Answered here, or by the server giving up on it.
            if let rid = params["requestId"] { resolveAsk(Self.key(rid), answer: nil, s) }
        case "thread/settings/updated":
            if let m = (params["threadSettings"] as? [String: Any])?["model"] as? String { s.model = m }
        case "error":
            if let e = (params["error"] as? [String: Any])?["message"] as? String ?? params["message"] as? String {
                s.append(ChatItem(id: "err-\(s.lines)-\(s.items.count)", kind: .notice(e, isError: true)))
            }
        case "warning":
            break // Feature warnings; nothing the user can act on.
        default:
            break
        }
    }

    /// The start of a message that may turn out to be a directive.
    private var heldBack = ""

    private func streamed(_ d: String, thinking: Bool, _ s: HarnessSession) {
        if s.liveThinking != thinking { s.liveThinking = thinking; s.liveText = "" }
        streamedChars += d.count
        // Don't flash a directive while it streams in.
        var show: String? = d
        if !thinking, !heldBack.isEmpty || (s.liveText.isEmpty && d.hasPrefix(":")) {
            heldBack += d
            let mark = "::browser-complete{"
            if mark.hasPrefix(heldBack) || heldBack.hasPrefix(mark) && !heldBack.contains("\n") { show = nil }
            else { show = Self.splitDirectives(heldBack).text; heldBack = "" }
        }
        s.stream(show, tokens: totalOutput - outputAtTurnStart + streamedChars / 4)
        if s.state != .waiting { s.setState(.working) }
    }

    private func gotThread(_ id: String, _ s: HarnessSession) {
        threadID = id
        if s.record?.engineSessionID != id { s.updateRecord { $0.engineSessionID = id } }
        flushQueue(s)
    }

    private func reply(id: Int, result: [String: Any]?, error: [String: Any]?, _ s: HarnessSession) {
        let method = pending.removeValue(forKey: id)
        if let error {
            let msg = error["message"] as? String ?? "Codex said no."
            if method == "thread/resume" {
                // The thread is gone (or never saved). The next message starts a new one;
                // sending from here would send again on every replay of the log.
                s.append(ChatItem(id: "err-\(id)", kind: .notice("Couldn't resume the Codex thread (\(msg)). Your next message starts a new one.", isError: true)))
                s.updateRecord { $0.engineSessionID = nil }
                threadID = nil
                needsThread = true
            } else if method != "model/list" && method != "skills/list" {
                s.append(ChatItem(id: "err-\(id)", kind: .notice(msg, isError: true)))
                if method == "turn/start" || method == "turn/steer" || method == "thread/start" {
                    s.setState(.error)
                    if method != "turn/steer" { s.reportDelegatedTurn(msg, failed: true) }
                }
            }
            return
        }
        switch method {
        case "thread/start", "thread/resume", "thread/fork":
            if let t = result?["thread"] as? [String: Any], let tid = t["id"] as? String { gotThread(tid, s) }
            if let m = result?["model"] as? String { s.model = m }
        case "model/list":
            // The list itself comes from `CodexModels` (this reply may be a
            // replay from long ago); only seed it if it never answered.
            let data = result?["data"] as? [[String: Any]] ?? []
            if CodexModels.shared.list == nil { CodexModels.shared.adopt(data) }
            if s.model == nil, let d = (CodexModels.shared.list ?? []).first(where: \.isDefault)?.id
                ?? data.first(where: { $0["isDefault"] as? Bool == true })?["id"] as? String { s.model = d }
        case "skills/list":
            var seen = Set<String>()
            let list = (result?["data"] as? [[String: Any]] ?? []).flatMap { $0["skills"] as? [[String: Any]] ?? [] }
                .compactMap { k -> SkillInfo? in
                    guard let name = k["name"] as? String, seen.insert(name).inserted else { return nil }
                    return SkillInfo(name: name, description: k["shortDescription"] as? String ?? k["description"] as? String ?? "",
                                     source: k["scope"] as? String ?? "codex")
                }
            if !list.isEmpty, !s.isHistory { Self.knownSkills = list }
        default: break
        }
    }

    // MARK: Items

    private func itemStarted(_ item: [String: Any], _ s: HarnessSession) {
        guard let id = item["id"] as? String else { return }
        if subagentItem(item, s) { return }
        switch item["type"] as? String {
        case "agentMessage":
            s.liveThinking = false; s.liveText = ""; streamedChars = 0; heldBack = ""
        case "reasoning":
            s.liveThinking = true; s.liveText = ""
        default:
            if let call = Self.toolCall(item) { s.append(ChatItem(id: id, kind: .tool(call))) }
        }
        if s.state != .waiting { s.setState(.working) }
    }

    private func itemCompleted(_ item: [String: Any], _ s: HarnessSession) {
        guard let id = item["id"] as? String else { return }
        if subagentItem(item, s) { return }
        switch item["type"] as? String {
        case "userMessage":
            break // Shown from what we sent.
        case "agentMessage":
            appendMessage(item["text"] as? String ?? "", id: id, s)
            s.liveText = ""
            heldBack = ""
        case "reasoning":
            let summary = (item["summary"] as? [Any] ?? []).compactMap { $0 as? String ?? ($0 as? [String: Any])?["text"] as? String }
            if !summary.isEmpty { s.append(ChatItem(id: id, kind: .thinking(summary.joined(separator: "\n\n")))) }
            s.liveText = ""
        case "contextCompaction":
            s.append(ChatItem(id: id, kind: .notice("Codex compacted the conversation to save context.", isError: false)))
        case "plan":
            if let t = item["text"] as? String, !t.isEmpty { s.append(ChatItem(id: id, kind: .assistant(t))) }
        default:
            guard let call = Self.finishedCall(item, was: s.item(id)) else { return }
            s.append(ChatItem(id: id, kind: .tool(call)))
        }
    }

    private static func finishedCall(_ item: [String: Any], was old: ChatItem?) -> ToolCall? {
        guard var call = toolCall(item) else { return nil }
        call.status = switch item["status"] as? String {
        case "failed": .failed
        case "declined": .denied
        default: .done
        }
        if let exit = item["exitCode"] as? Int, exit != 0 { call.status = .failed }
        call.result = result(item)
        if case .tool(let old)? = old?.kind { call.startedAt = old.startedAt }
        return call
    }

    // MARK: Subagents

    /// Items about other agents: a new one becomes a subagent of this chat, the
    /// rest is bookkeeping. False for anything else.
    private func subagentItem(_ item: [String: Any], _ s: HarnessSession) -> Bool {
        guard let id = item["id"] as? String else { return false }
        let started = (item["startedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        switch item["type"] as? String {
        case "subAgentActivity":
            guard let thread = item["agentThreadId"] as? String, thread != threadID else { return true }
            switch item["kind"] as? String {
            case "started": addChild(thread, item: id, name: item["agentPath"] as? String, prompt: nil, model: item["model"] as? String, at: started, s)
            case "completed": endChild(thread, .completed, s)
            case "interrupted": endChild(thread, .stopped, s)
            default: break
            }
            return true
        case "collabAgentToolCall":
            guard item["tool"] as? String == "spawnAgent" else { return item["tool"] as? String != "wait" }
            // The new thread's id comes once it exists.
            for thread in item["receiverThreadIds"] as? [String] ?? [] {
                addChild(thread, item: id, name: nil, prompt: item["prompt"] as? String, model: item["model"] as? String, at: started, s)
            }
            return true
        default:
            return false
        }
    }

    private func addChild(_ thread: String, item: String, name path: String?, prompt: String?, model: String?, at: Date?, _ s: HarnessSession) {
        guard children[thread] == nil else { return }
        // One call can start several agents.
        let id = s.item(item) == nil ? item : item + "-" + thread
        children[thread] = id
        let name = path?.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") }
            ?? prompt.map { ClaudeIntegration.name(fromTask: $0) } ?? "Subagent"
        var sub = Subagent(kind: model ?? "agent", description: name.prefix(1).uppercased() + name.dropFirst())
        sub.background = true
        sub.threadID = thread
        sub.taskID = path
        if let at { sub.startedAt = at }
        s.append(ChatItem(id: id, kind: .tool(ToolCall(name: "Agent", summary: sub.description, startedAt: sub.startedAt, sub: sub, prompt: prompt))))
    }

    private func updateChild(_ thread: String, _ s: HarnessSession, _ change: (inout ToolCall) -> Void) {
        guard let id = children[thread] else { return }
        s.update(id) { i in
            guard case .tool(var t) = i.kind, t.sub != nil else { return }
            change(&t)
            i.kind = .tool(t)
        }
    }

    private func endChild(_ thread: String, _ status: Subagent.Status, _ s: HarnessSession) {
        updateChild(thread, s) { t in
            guard t.sub?.status == .running else { return }
            t.sub?.status = status
            t.sub?.endedAt = Date()
            t.sub?.doing = nil
            t.status = status == .completed ? .done : .failed
        }
    }

    /// What a subagent's thread reports. Threads that aren't one of this
    /// chat's agents (Codex's own reviewer) aren't shown.
    private func ingestChild(_ method: String, _ p: [String: Any], thread: String, _ s: HarnessSession) {
        guard let parent = children[thread] else { return }
        switch method {
        case "turn/started":
            let turn = p["turn"] as? [String: Any]
            childTurns[thread] = turn?["id"] as? String
            updateChild(thread, s) { t in
                // Woken for another turn: it's working again.
                if t.sub?.status != .running { t.sub?.startedAt = (turn?["startedAt"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? Date() }
                t.sub?.status = .running
                t.sub?.endedAt = nil
                t.status = .running
            }
        case "turn/completed":
            childTurns[thread] = nil
            let turn = p["turn"] as? [String: Any] ?? [:]
            let status = turn["status"] as? String
            if status == "failed", let e = (turn["error"] as? [String: Any])?["message"] as? String {
                s.append(ChatItem(id: "err-" + (turn["id"] as? String ?? UUID().uuidString), kind: .notice(e, isError: true), parent: parent))
            }
            let end: Subagent.Status = status == "failed" ? .failed : status == "interrupted" ? .stopped : .completed
            endChild(thread, end, s)
            if let at = turn["completedAt"] as? TimeInterval { updateChild(thread, s) { $0.sub?.endedAt = Date(timeIntervalSince1970: at) } }
        case "item/started":
            guard let item = p["item"] as? [String: Any], let id = item["id"] as? String, !subagentItem(item, s),
                  let call = Self.toolCall(item) else { return }
            s.append(ChatItem(id: id, kind: .tool(call), parent: parent))
            let doing = Activity.verb(forTool: call.name) + (call.summary.isEmpty ? "" : " " + call.summary)
            updateChild(thread, s) { $0.sub?.doing = String(doing.prefix(120)) }
        case "item/completed":
            guard let item = p["item"] as? [String: Any], let id = item["id"] as? String, !subagentItem(item, s) else { return }
            if item["type"] as? String == "agentMessage" {
                appendMessage(item["text"] as? String ?? "", id: id, parent: parent, s)
            } else if let call = Self.finishedCall(item, was: s.item(id)) {
                s.append(ChatItem(id: id, kind: .tool(call), parent: parent))
            }
        case "thread/tokenUsage/updated":
            if let n = ((p["tokenUsage"] as? [String: Any])?["total"] as? [String: Any])?["totalTokens"] as? Int {
                updateChild(thread, s) { $0.sub?.tokens = n }
            }
        case "serverRequest/resolved":
            if let rid = p["requestId"] { resolveAsk(Self.key(rid), answer: nil, s) }
        case "error":
            if let e = (p["error"] as? [String: Any])?["message"] as? String, p["willRetry"] as? Bool != true {
                s.append(ChatItem(id: "err-\(s.lines)-\(s.items.count)", kind: .notice(e, isError: true), parent: parent))
            }
        default:
            break
        }
    }

    func stop(_ sub: Subagent, session s: HarnessSession) -> [Data] {
        guard let thread = sub.threadID, let turn = childTurns[thread] else { return [] }
        let out = [request("turn/interrupt", ["threadId": thread, "turnId": turn])]
        // The agent that started it would go on waiting for it.
        let word = "I stopped your subagent “\(sub.description)”\(sub.taskID.map { " (\($0))" } ?? ""). Don’t wait for it."
        return out + (steer(word, session: s) ?? [])
    }

    /// A Codex item as a tool row, named so the activity bar finds a verb.
    static func toolCall(_ item: [String: Any]) -> ToolCall? {
        switch item["type"] as? String {
        case "commandExecution":
            let actions = item["commandActions"] as? [[String: Any]] ?? []
            let cmd = actions.compactMap { $0["command"] as? String }.joined(separator: " && ")
            return ToolCall(name: "Shell", summary: cmd.isEmpty ? unwrapShell(item["command"] as? String ?? "") : cmd)
        case "fileChange":
            let changes = item["changes"] as? [[String: Any]] ?? []
            let names = changes.compactMap { ($0["path"] as? String).map { ($0 as NSString).lastPathComponent } }
            return ToolCall(name: "Edit", summary: names.joined(separator: ", "), diffs: FileDiff.codex(changes))
        case "mcpToolCall":
            let server = item["server"] as? String ?? "mcp"
            let tool = item["tool"] as? String ?? "tool"
            return ToolCall(name: "mcp__\(server)__\(tool)", summary: "\(server) › \(tool)")
        case "dynamicToolCall":
            return ToolCall(name: item["tool"] as? String ?? "Tool", summary: item["namespace"] as? String ?? "", namespace: item["namespace"] as? String)
        case "webSearch":
            return ToolCall(name: "WebSearch", summary: item["query"] as? String ?? "")
        case "collabAgentToolCall":
            return ToolCall(name: "Wait", summary: "for its agents")
        case "sleep":
            let ms = item["durationMs"] as? Int ?? 0
            return ToolCall(name: "Wait", summary: "\(ms / 1000)s")
        case "imageView":
            let path = item["path"] as? String
            return ToolCall(name: "Read", summary: path.map { ($0 as NSString).lastPathComponent } ?? "image", readPath: path)
        case "imageGeneration":
            return ToolCall(name: "Image", summary: "")
        default:
            return nil
        }
    }

    static func result(_ item: [String: Any]) -> String? {
        switch item["type"] as? String {
        case "commandExecution":
            let out = item["aggregatedOutput"] as? String ?? ""
            let code = item["exitCode"] as? Int
            return out.isEmpty ? code.map { "exit \($0)" } : out
        case "fileChange":
            let changes = item["changes"] as? [[String: Any]] ?? []
            return changes.map { c in "\(c["path"] as? String ?? "")\n\(c["diff"] as? String ?? "")" }.joined(separator: "\n")
        case "mcpToolCall":
            if let e = item["error"] as? [String: Any] { return e["message"] as? String }
            if let r = item["result"] { return (try? JSONSerialization.data(withJSONObject: r, options: [.prettyPrinted])).map { String(decoding: $0, as: UTF8.self) } }
            return nil
        default:
            return nil
        }
    }

    /// `/bin/zsh -lc 'touch x'` → `touch x`.
    static func unwrapShell(_ c: String) -> String {
        for p in ["/bin/zsh -lc ", "/bin/bash -lc ", "bash -lc ", "zsh -lc "] where c.hasPrefix(p) {
            var rest = String(c.dropFirst(p.count))
            if rest.hasPrefix("'"), rest.hasSuffix("'"), rest.count >= 2 { rest = String(rest.dropFirst().dropLast()) }
            return rest
        }
        return c
    }

    // MARK: Approvals and questions

    private func serverRequest(_ method: String, id: Any, params p: [String: Any], _ s: HarnessSession) {
        let key = Self.key(id)
        let itemID = p["itemId"] as? String
        var raw: [String: JSONValue] = ["method": .string(method)]
        if let d = try? JSONSerialization.data(withJSONObject: ["id": id, "params": p]),
           let v = try? JSONDecoder().decode([String: JSONValue].self, from: d) { raw.merge(v) { $1 } }
        switch method {
        case "item/commandExecution/requestApproval", "execCommandApproval":
            let actions = p["commandActions"] as? [[String: Any]] ?? []
            let cmd = actions.compactMap { $0["command"] as? String }.joined(separator: " && ")
            let summary = cmd.isEmpty ? Self.unwrapShell(p["command"] as? String ?? "") : cmd
            let decisions = p["availableDecisions"] as? [Any]
            let always = decisions == nil || decisions!.contains { ($0 as? String) == "acceptForSession" }
            ask(ChatItem(id: "ask-" + key, kind: .ask(PermissionAsk(requestID: key, toolUseID: itemID, tool: "Shell", summary: summary,
                                                                    detail: p["reason"] as? String, raw: raw, canAlways: always))), s)
        case "item/fileChange/requestApproval", "applyPatchApproval":
            var summary = "Change files"
            if let iid = itemID, case .tool(let t)? = s.item(iid)?.kind { summary = t.summary }
            ask(ChatItem(id: "ask-" + key, kind: .ask(PermissionAsk(requestID: key, toolUseID: itemID, tool: "Edit", summary: summary,
                                                                    detail: p["reason"] as? String, raw: raw, canAlways: true))), s)
        case "item/permissions/requestApproval":
            let perms = p["permissions"] as? [String: Any] ?? [:]
            var wants: [String] = []
            if (perms["network"] as? [String: Any])?["enabled"] as? Bool == true { wants.append("network access") }
            if perms["fileSystem"] is [String: Any] { wants.append("more file access") }
            ask(ChatItem(id: "ask-" + key, kind: .ask(PermissionAsk(requestID: key, toolUseID: nil, tool: "Codex",
                                                                    summary: "Wants " + (wants.isEmpty ? "more permissions" : wants.joined(separator: " and ")),
                                                                    detail: p["reason"] as? String, raw: raw, canAlways: true))), s)
        case "item/tool/requestUserInput":
            let qs = p["questions"] as? [[String: Any]] ?? []
            question = (id, qs.compactMap { $0["id"] as? String })
            // Questions with choices get the question card; a typed message still answers them.
            let cards = qs.compactMap { q -> AskQuestion? in
                guard let qid = q["id"] as? String, q["isSecret"] as? Bool != true,
                      let opts = q["options"] as? [[String: Any]], !opts.isEmpty else { return nil }
                return AskQuestion(id: qid, header: q["header"] as? String ?? "", text: q["question"] as? String ?? "",
                                   options: opts.compactMap { o in
                                       (o["label"] as? String).map { EngineOption(id: $0, label: $0, detail: o["description"] as? String ?? "") }
                                   },
                                   allowsOther: q["isOther"] as? Bool ?? true)
            }
            if !qs.isEmpty, cards.count == qs.count {
                var a = PermissionAsk(requestID: key, toolUseID: nil, tool: "Codex", summary: cards[0].text,
                                      detail: nil, raw: raw, canAlways: false)
                a.questions = cards
                ask(ChatItem(id: "ask-" + key, kind: .ask(a)), s)
                return
            }
            // Plain text (decision 4): show the questions; the next message answers.
            let text = qs.map { q -> String in
                var t = "**\(q["question"] as? String ?? "")**"
                let opts = (q["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
                if !opts.isEmpty { t += "\n" + opts.map { "• " + $0 }.joined(separator: "\n") }
                return t
            }.joined(separator: "\n\n")
            s.append(ChatItem(id: "q-" + key, kind: .assistant(text)))
            s.setState(.waiting)
        case "mcpServer/elicitation/request" where Self.isApproval(p):
            // A tool server asking for a yes or no (Computer Use wanting an app).
            let meta = p["_meta"] as? [String: Any] ?? [:]
            let message = p["message"] as? String ?? "Wants your approval"
            var detail = (meta["tool_params_display"] as? [[String: Any]] ?? []).compactMap { d -> String? in
                guard let v = d["value"].map({ "\($0)" }), !message.contains(v) else { return nil }
                return "\(d["display_name"] as? String ?? d["name"] as? String ?? ""): \(v)"
            }
            if let risk = meta["subtitle"] as? String { detail.append(risk) }
            ask(ChatItem(id: "ask-" + key, kind: .ask(PermissionAsk(requestID: key, toolUseID: nil,
                                                                    tool: meta["connector_name"] as? String ?? p["serverName"] as? String ?? "Codex",
                                                                    summary: message, detail: detail.isEmpty ? nil : detail.joined(separator: "\n"),
                                                                    raw: raw, canAlways: Self.persistence(meta) != nil))), s)
        default:
            // Something Pitwall can't answer. Offering Allow would be a lie: say
            // no right away, which unblocks the turn, and tell the user.
            if s.loaded {
                let what = p["message"] as? String ?? method
                s.append(ChatItem(id: "no-" + key, kind: .notice("Codex asked for something Pitwall can't answer yet, so it was declined: \(what)", isError: true)))
                s.deliver([refusal(method, id: id)])
                return
            }
            // Still reading the log back: it may have been answered already.
            ask(ChatItem(id: "ask-" + key, kind: .ask(PermissionAsk(requestID: key, toolUseID: nil, tool: "Codex",
                                                                    summary: method, detail: "Pitwall can't answer this request yet; deny it to let Codex continue.",
                                                                    raw: raw, canAlways: false))), s)
        }
    }

    /// An elicitation that only wants a yes or no: a form without fields.
    static func isApproval(_ p: [String: Any]) -> Bool {
        guard p["mode"] as? String == "form", let schema = p["requestedSchema"] as? [String: Any] else { return false }
        return (schema["properties"] as? [String: Any] ?? [:]).isEmpty && (schema["required"] as? [Any] ?? []).isEmpty
    }

    /// How long "Always allow" lasts, where offered: the session, as with
    /// Codex's other approvals, else for good.
    static func persistence(_ meta: [String: Any]) -> String? {
        let offered = meta["persist"] as? [String] ?? (meta["persist"] as? String).map { [$0] } ?? []
        return offered.contains("session") ? "session" : offered.contains("always") ? "always" : nil
    }

    private func refusal(_ method: String, id: Any) -> Data {
        method == "mcpServer/elicitation/request" ? line(["id": id, "result": ["action": "decline"]])
            : line(["id": id, "error": ["code": -32601, "message": "Pitwall can't answer \(method)."]])
    }

    private static let directive = try! NSRegularExpression(pattern: #"^[ \t]*::browser-complete\{(?:title="((?:[^"\\]|\\.)*)")?[^\n]*\}[ \t]*$"#, options: .anchorsMatchLines)

    /// Codex writes `::browser-complete{title="…"}` for its own app to draw.
    /// Takes those lines out of a message and returns their titles.
    static func splitDirectives(_ text: String) -> (text: String, titles: [String]) {
        let all = NSRange(text.startIndex..., in: text)
        let hits = directive.matches(in: text, range: all)
        guard !hits.isEmpty else { return (text, []) }
        let titles = hits.compactMap { Range($0.range(at: 1), in: text).map { text[$0].replacingOccurrences(of: "\\\"", with: "\"") } }
        return (directive.stringByReplacingMatches(in: text, range: all, withTemplate: "").trimmingCharacters(in: .whitespacesAndNewlines), titles)
    }

    private func appendMessage(_ text: String, id: String, parent: String? = nil, _ s: HarnessSession) {
        let (words, titles) = Self.splitDirectives(text)
        if !words.isEmpty { s.append(ChatItem(id: id, kind: .assistant(words), parent: parent)) }
        for (n, t) in titles.enumerated() where !t.isEmpty {
            s.append(ChatItem(id: "\(id)-d\(n)", kind: .notice(t, isError: false), parent: parent))
        }
    }

    private func ask(_ item: ChatItem, _ s: HarnessSession) {
        if loosening, case .ask(let a) = item.kind, !a.isQuestion, let out = cutTurn() {
            s.deliver(out)
            return
        }
        s.append(item)
        s.setState(.waiting)
    }

    private func resolveAsk(_ key: String, answer: PermissionAsk.Answer?, _ s: HarnessSession) {
        var toolID: String?
        s.update("ask-" + key) { item in
            guard case .ask(var a) = item.kind else { return }
            if let answer { a.answer = answer } else if a.answer == nil { a.answer = .expired }
            item.kind = .ask(a)
            toolID = a.toolUseID
        }
        if answer != nil, answer != .deny, let tid = toolID {
            s.update(tid) { t in if case .tool(var c) = t.kind { c.startedAt = Date(); t.kind = .tool(c) } }
        }
        let open = s.items.contains { if case .ask(let a) = $0.kind { return a.answer == nil }; return false }
        if !open && s.state == .waiting && question == nil { s.setState(.working) }
    }

    /// What this app sent, as the log recorded it.
    private func ingestSent(_ o: [String: Any], _ s: HarnessSession) {
        if let method = o["method"] as? String {
            let params = o["params"] as? [String: Any] ?? [:]
            if let id = o["id"] as? Int { pending[id] = method }
            switch method {
            case "turn/start", "turn/steer":
                let input = params["input"] as? [[String: Any]] ?? []
                let text = input.compactMap { $0["text"] as? String }.joined(separator: "\n")
                s.append(ChatItem(id: "u-\(o["id"] ?? s.lines)", kind: .user(text)))
                // Also when reading began after the thread did.
                if method == "turn/start", let tid = params["threadId"] as? String { threadID = tid }
                if method == "turn/start" { strictTurn = params["approvalPolicy"] as? String == "untrusted" }
                if method == "turn/start" { s.beginTurn(effort: params["effort"] as? String) }
                s.setState(.working)
            case "thread/resume", "thread/start":
                needsThread = false
                if let tid = params["threadId"] as? String { threadID = tid }
            default: break
            }
            return
        }
        // Our reply to a server request.
        guard let id = o["id"] else { return }
        let key = Self.key(id)
        let replies = ((o["result"] as? [String: Any])?["answers"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? [String: Any])?["answers"] as? [String] }
        if s.item("q-" + key) != nil {
            question = nil
            s.append(ChatItem(id: "qa-" + key, kind: .user(replies.values.flatMap { $0 }.joined(separator: "\n"))))
            s.setState(.working)
            return
        }
        if case .ask(let a)? = s.item("ask-" + key)?.kind, a.isQuestion {
            question = nil
            s.update("ask-" + key) { item in
                guard case .ask(var a) = item.kind else { return }
                a.answers = replies
                item.kind = .ask(a)
            }
            resolveAsk(key, answer: replies.values.contains { !$0.isEmpty } ? .allow : .deny, s)
            return
        }
        let result = o["result"] as? [String: Any]
        let decision = result?["decision"]
        let answer: PermissionAsk.Answer
        if let d = decision as? String {
            answer = d == "accept" ? .allow : d == "acceptForSession" ? .allowAlways : .deny
        } else if decision is [String: Any] {
            answer = .allowAlways
        } else if let action = result?["action"] as? String {
            answer = action != "accept" ? .deny : (result?["_meta"] as? [String: Any])?["persist"] != nil ? .allowAlways : .allow
        } else if let perms = result?["permissions"] as? [String: Any] {
            answer = perms.isEmpty ? .deny : (result?["scope"] as? String == "session" ? .allowAlways : .allow)
        } else {
            answer = .deny
        }
        resolveAsk(key, answer: answer, s)
    }

    // MARK: Writing

    private func line(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    private func request(_ method: String, _ params: [String: Any]) -> Data {
        nextID += 1
        return line(["id": nextID, "method": method, "params": params])
    }

    func message(_ text: String, session s: HarnessSession) -> [Data] {
        if let q = question {
            // The answer to the agent's question.
            let ans = Dictionary(uniqueKeysWithValues: q.ids.map { ($0, ["answers": [text]]) })
            return [line(["id": q.id, "result": ["answers": ans]])]
        }
        // Codex takes one turn at a time: hold it until this one ends (or the thread exists).
        guard let tid = threadID, turnID == nil, s.state != .working, s.state != .waiting else {
            s.queued.append(text)
            if needsThread && s.running { return [threadStart(s)] }
            return []
        }
        return [turnStart(text, thread: tid, s)]
    }

    private func threadStart(_ s: HarnessSession) -> Data {
        var params = Self.policy(s.chosenPermissionMode)
        if let cwd = s.record?.cwd { params["cwd"] = cwd }
        params.merge(modelParams(s)) { $1 }
        if let i = s.combinedInstructions { params["developerInstructions"] = i }
        params["config"] = Self.threadConfig(s, skills: Self.knownSkills, integrations: LoadoutCatalog.integrations(cwd: s.record?.cwd))
        return request("thread/start", params)
    }

    private func turnStart(_ text: String, thread: String, _ s: HarnessSession) -> Data {
        let r = s.record
        let a = s.agent
        var params: [String: Any] = ["threadId": thread, "input": Self.input(text)]
        if a?.local == nil, let m = s.chosenModel { params["model"] = m }
        if let e = s.chosenEffort { params["effort"] = e }
        // Speed is per turn: the chosen tier, or "default" (standard) — only
        // for models that have a faster one.
        if a?.local == nil, models.first(where: { $0.id == (s.chosenModel ?? s.model) })?.speeds != nil {
            params["serviceTierForTurn"] = s.chosenSpeed ?? "default"
        }
        params.merge(Self.turnPolicy(s.chosenPermissionMode)) { $1 }
        _ = (r, a)
        return request("turn/start", params)
    }

    /// A message as Codex input: its text (with the attachment list, so the
    /// agent knows the paths) and each attached image as a local image.
    static func input(_ text: String) -> [[String: Any]] {
        let images = Attachments.split(text).files.filter(Attachments.isImage)
        return [["type": "text", "text": text]] + images.map { ["type": "localImage", "path": $0] }
    }

    private func flushQueue(_ s: HarnessSession) {
        guard let tid = threadID, turnID == nil, !s.queued.isEmpty else { return }
        // Queued messages go together as one turn.
        let text = Attachments.combine(s.queued)
        s.queued.removeAll()
        s.deliver([turnStart(text, thread: tid, s)])
    }

    func steer(_ text: String, session s: HarnessSession) -> [Data]? {
        guard let tid = threadID, let turn = turnID else { return nil }
        return [request("turn/steer", ["threadId": tid, "expectedTurnId": turn, "input": Self.input(text)])]
    }

    var turnRunning: Bool { turnID != nil }

    func interrupt(_ s: HarnessSession) -> [Data] {
        loosening = false
        return cutTurn() ?? []
    }

    private func cutTurn() -> [Data]? {
        guard let tid = threadID, let turn = turnID else { return nil }
        return [request("turn/interrupt", ["threadId": tid, "turnId": turn])]
    }

    func answer(_ ask: PermissionAsk, _ answer: PermissionAsk.Answer, session s: HarnessSession) -> [Data] {
        let idObj: Any
        switch ask.raw["id"] {
        case .number(let d)?: idObj = d == d.rounded() ? Int(d) as Any : d
        case .string(let v)?: idObj = v
        default: return []
        }
        let method = ask.raw["method"].flatMap { if case .string(let m) = $0 { return m }; return nil } ?? ""
        if ask.isQuestion {
            // Skipped: no answers, so Codex carries on without them.
            return [line(["id": idObj, "result": ["answers": [String: Any]()]])]
        }
        if method == "mcpServer/elicitation/request" {
            guard case .object(let p)? = ask.raw["params"], let data = try? JSONEncoder().encode(p),
                  let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Self.isApproval(params), answer == .allow || answer == .allowAlways else { return [refusal(method, id: idObj)] }
            var result: [String: Any] = ["action": "accept", "content": [String: Any]()]
            if answer == .allowAlways, let scope = Self.persistence(params["_meta"] as? [String: Any] ?? [:]) {
                result["_meta"] = ["persist": scope]
            }
            return [line(["id": idObj, "result": result])]
        }
        let known = ["item/commandExecution/requestApproval", "execCommandApproval", "item/fileChange/requestApproval",
                     "applyPatchApproval", "item/permissions/requestApproval"]
        if !known.contains(method) {
            return [refusal(method, id: idObj)]
        }
        let result: [String: Any]
        if method == "item/permissions/requestApproval" {
            let requested = (try? JSONEncoder().encode(ask.raw["params"]))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["permissions"] as? [String: Any] ?? [:]
            switch answer {
            case .allow: result = ["permissions": requested, "scope": "turn"]
            case .allowAlways: result = ["permissions": requested, "scope": "session"]
            case .deny, .expired: result = ["permissions": [String: Any]()]
            }
        } else {
            let d = switch answer { case .allow: "accept"; case .allowAlways: "acceptForSession"; case .deny, .expired: "decline" }
            result = ["decision": d]
        }
        return [line(["id": idObj, "result": result])]
    }

    func answerQuestions(_ ask: PermissionAsk, _ answers: [String: [String]], session s: HarnessSession) -> [Data] {
        guard let q = question else { return [] }
        return [line(["id": q.id, "result": ["answers": answers.mapValues { ["answers": $0] }]])]
    }

    func setModel(_ model: String, session s: HarnessSession) -> [Data] { [] }   // Goes with the next turn.
    func setEffort(_ effort: String, session s: HarnessSession) -> [Data] { [] }

    func setPermissionMode(_ mode: String, session s: HarnessSession) -> [Data] {
        loosening = turnID != nil && strictTurn && EngineKind.codex.autoModes.contains(mode)
        // Nothing is cut short until it would ask; one already asking goes on at once.
        return loosening && s.openAsks.contains { !$0.isQuestion } ? cutTurn() ?? [] : []
    }

    // MARK: Helpers

    /// A JSON-RPC id as a string key, whatever its type.
    static func key(_ id: Any) -> String {
        if let i = id as? Int { return String(i) }
        if let s = id as? String { return s }
        return "\(id)"
    }

    /// Skills Codex reported (skills/list), shared with pickers outside a chat.
    static var knownSkills: [SkillInfo] = []

    /// Per-thread config: strict integrations (Pitwall's own and the chosen ones;
    /// the user's other Codex servers and ChatGPT apps off) and hidden skills.
    /// Never skills/config/write: that edits the user's global config.
    static func threadConfig(_ s: HarnessSession, skills: [SkillInfo], integrations: [IntegrationInfo]) -> [String: Any] {
        var pitwall = s.pitwallIntegration
        pitwall["type"] = nil
        var servers: [String: Any] = ["pitwall": pitwall]
        // claude.ai connectors and Chrome are Claude Code's own.
        for i in integrations where i.passesSpec {
            if s.integrationOn(i) {
                let o = i.specObject
                var c: [String: Any] = [:]
                if let u = o["url"] { c["url"] = u } else {
                    c["command"] = o["command"]
                    if let a = o["args"] { c["args"] = a }
                    if let e = o["env"] { c["env"] = e }
                }
                servers[i.name] = c
            } else if i.source == "Codex config" {
                servers[i.name] = ["enabled": false]
            }
        }
        var config: [String: Any] = ["mcp_servers": servers, "features": ["apps": false]]
        // Starting a writable app-server thread can otherwise persist trust
        // for the entire repository. A worktree created by an agent gets no
        // implicit trust in its local configuration. Keep this thread-scoped.
        if let record = s.record, record.delegation?.branch != nil, let cwd = record.cwd {
            config["projects"] = [cwd: ["trust_level": "untrusted"]]
        }
        let off = s.skillsOff(in: skills)
        if !off.isEmpty { config["skills"] = ["config": off.map { ["name": $0, "enabled": false] }] }
        return config
    }

    /// Models from a `model/list` reply (hidden ones left out).
    static func parseModels(_ data: [[String: Any]]) -> [ModelOption] {
        data.compactMap { m -> ModelOption? in
            guard let id = m["id"] as? String, m["hidden"] as? Bool != true else { return nil }
            let detail = m["description"] as? String ?? ""
            let efforts = (m["supportedReasoningEfforts"] as? [[String: Any]])?.compactMap { e -> EngineOption? in
                guard let id = e["reasoningEffort"] as? String else { return nil }
                return EngineOption(id: id, label: Self.effortLabel(id), detail: (e["description"] as? String) ?? "")
            }
            let tiers = (m["serviceTiers"] as? [[String: Any]])?.compactMap { t -> EngineOption? in
                guard let id = t["id"] as? String else { return nil }
                return EngineOption(id: id, label: t["name"] as? String ?? id.capitalized, detail: t["description"] as? String ?? "")
            }
            return ModelOption(id: id, label: m["displayName"] as? String ?? id, detail: detail,
                               isDefault: m["isDefault"] as? Bool ?? false,
                               isOlder: detail.hasPrefix("Previous") || detail.hasPrefix("Legacy"),
                               efforts: efforts, defaultEffort: m["defaultReasoningEffort"] as? String,
                               speeds: tiers?.isEmpty == false ? tiers : nil)
        }
    }

    static func effortLabel(_ id: String) -> String {
        switch id { case "xhigh": "Extra high"; case "max": "Max"; default: id.capitalized }
    }

    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
}
