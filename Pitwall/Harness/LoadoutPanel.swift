import SwiftUI

/// The chat's loadout, beside it: model, permissions, instructions, skills,
/// integrations, limits. Edits go to the level picked at the top (this chat,
/// its agent, or the workspace); a value set elsewhere says where it's from.
struct LoadoutPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    @State private var level: LoadoutLevel = .session
    @State private var open: Set<String> = ["work", "model", "integrations"]
    @State private var skills: [SkillInfo] = []
    @State private var integrations: [IntegrationInfo] = []
    @State private var skillQuery = ""

    private var engine: ChatEngine { session.engine }
    private var isClaude: Bool { engine.kind == .claude }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("work", "Work", value: workSummary) { WorkList(chatID: session.id, model: model) }
                    section("model", "Model & effort", value: modelSummary) { modelSection }
                    section("perms", "Permissions", value: permissionLabel(session.chosenPermissionMode)) { permissionSection }
                    section("instructions", "Instructions", value: instructionsSummary) { instructionsSection }
                    section("integrations", "Integrations", value: "\(session.integrationsOn(in: integrations).count + 1) on") { integrationsSection }
                    section("skills", "Skills", value: skillsSummary) { skillsSection }
                    section("schedules", "Schedules", value: scheduleSummary) { ScheduleList(session: session) }
                    section("away", "Away approvals", value: awaySummary) { awaySection }
                    section("limits", "Limits", value: limitsSummary) { limitsSection }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
        }
        .frame(width: 300)
        .background(Color(ns: Theme.dynamic(light: Theme.hex(0xF4F5F7), dark: Theme.hex(0x16171A))))
        .task(id: session.record?.cwd) { reload() }
        // Codex reports its skills once the engine is up.
        .onChange(of: session.running) { _, _ in reload() }
    }

    private func reload() {
        let cwd = session.record?.cwd
        skills = isClaude ? LoadoutCatalog.claudeSkills(cwd: cwd) : CodexEngine.knownSkills
        integrations = LoadoutCatalog.integrations(cwd: cwd).filter { isClaude || $0.passesSpec }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                AgentAvatar(agent: session.agent, size: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Loadout").font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 6) {
                        Text(session.agent?.name ?? "Agent").lineLimit(1)
                        Divider().frame(height: 11)
                        Text(session.agent?.local == nil ? engine.kind.label : "Ollama").fixedSize()
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.editingAgentID = session.agent?.id } label: {
                    Image(systemName: "person.crop.circle").font(.system(size: 13))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Edit agent…")
            }
            Picker("Edit for", selection: $level) {
                ForEach([LoadoutLevel.session, .agent, .workspace]) { l in Text(l.title).tag(l) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            Text(levelNote).font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 12)
    }

    private var levelNote: String {
        switch level {
        case .session: "Changes apply to this chat only."
        case .agent: "Changes apply to every chat with \(session.agent?.name ?? "this agent")."
        case .workspace: "Defaults for every agent in \(Store.shared.board(session.boardID)?.name ?? "this workspace")."
        case .pitwall: ""
        }
    }

    // MARK: Sections

    private func section<C: View>(_ id: String, _ title: String, value: String, @ViewBuilder _ content: () -> C) -> some View {
        let isOpen = open.contains(id)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(Motion.when(Motion.ease(0.26))) { if isOpen { open.remove(id) } else { open.insert(id) } }
            } label: {
                HStack(spacing: 6) {
                    Chevron(open: isOpen).foregroundStyle(.tertiary).frame(width: 10)
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                    Spacer(minLength: 8)
                    Text(value).font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 150, alignment: .trailing)
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOpen {
                content()
                    .padding(.leading, 16).padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    /// "from Agent" when a value comes from a level other than the one being edited.
    @ViewBuilder private func from(_ l: LoadoutLevel?) -> some View {
        if let l, l != level {
            Text("from " + label(l)).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.05)))
        }
    }

    private func label(_ l: LoadoutLevel) -> String {
        switch l {
        case .session: "this chat"
        case .agent: session.agent?.name ?? "agent"
        case .workspace: Store.shared.board(session.boardID)?.name ?? "workspace"
        case .pitwall: "Settings"
        }
    }

    private var workSummary: String {
        let states = model.store.delegated(by: session.id).map(\.state) + model.harness.children(of: session.id).map(\.state)
        let busy = states.filter { $0 == .working }.count
        if states.isEmpty { return "None" }
        return busy > 0 ? "\(busy) working  \(states.count) linked" : "\(states.count) linked"
    }

    // MARK: Model, effort, permissions

    private var modelSummary: String {
        if let local = session.agent?.local, level != .workspace { return local.displayName }
        let m = engine.models.first { $0.id == session.chosenModel }?.label ?? ChatPane.prettyModel(session.model) ?? "Default"
        let e = session.chosenEffort.map { CodexEngine.effortLabel($0) }
        return [m, e].compactMap { $0 }.joined(separator: "   ")
    }

    private var modelSection: some View {
        let m = session.resolved(\.model)
        let e = session.resolved(\.effort)
        let running = session.agent?.local == nil ? ChatPane.prettyModel(session.model) : nil
        let name = engine.models.first { $0.id == m?.value }?.label ?? m?.value ?? ("Default" + (running.map { "   " + $0 } ?? ""))
        return VStack(alignment: .leading, spacing: 8) {
            if let local = session.agent?.local, level != .workspace {
                HStack(spacing: 6) {
                    PickerIcon.ollama.image(size: 15)
                    Text(local.displayName).lineLimit(1)
                    Text("On this Mac").foregroundStyle(.secondary)
                }
                .font(.system(size: 12))
                Text("Cloud defaults").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                PickerPill {
                    ModelPickerLabel(engine: engine.kind, name: name)
                } content: { close in
                    ModelPicker(engine: engine, model: m?.value, effort: e?.value, resolved: session.model, busy: false,
                                setModel: { v in setField(\.model, v) }, setEffort: { v in setField(\.effort, v) },
                                speed: session.resolved(\.speed)?.value, setSpeed: { v in setField(\.speed, v) }, close: close)
                }
                from(m?.from)
            }
            HStack(spacing: 6) {
                Text("Effort").font(.system(size: 12)).foregroundStyle(.secondary)
                Text(e.map { CodexEngine.effortLabel($0.value) } ?? "Model default").font(.system(size: 12))
                from(e?.from)
            }
            if isClaude {
                Text(session.model ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
            }
        }
    }

    private func permissionLabel(_ id: String?) -> String {
        engine.permissionModes.first { $0.id == id }?.label ?? engine.permissionModes.first?.label ?? "Ask"
    }

    private var permissionSection: some View {
        let p = session.resolved(\.permissionMode)
        return HStack(spacing: 6) {
            PickerPill {
                Image(systemName: "lock.shield").font(.system(size: 10))
                Text(permissionLabel(session.chosenPermissionMode))
            } content: { close in
                PermissionPicker(engine: engine, mode: session.chosenPermissionMode ?? engine.permissionModes[0].id, ceiling: session.permissionCeiling, set: { setField(\.permissionMode, $0) }, close: close)
            }
            from(p?.from)
        }
    }

    /// Model, effort and permissions at the level being edited. This chat's
    /// go through the session, which tells the running engine.
    private func setField(_ field: WritableKeyPath<LoadoutFields, String?>, _ v: String) {
        switch level {
        case .session:
            if field == \LoadoutFields.model { session.setModel(v) }
            else if field == \LoadoutFields.effort { session.setEffort(v) }
            else if field == \LoadoutFields.speed { session.setSpeed(v) }
            else { session.setPermissionMode(v) }
        case .agent:
            guard let id = session.agent?.id else { return }
            model.updateAgent(id) { a in
                if field == \LoadoutFields.speed { var f = a.loadout ?? LoadoutFields(); f.speed = v; a.loadout = f; return }
                if field == \LoadoutFields.model { a.model = v } else if field == \LoadoutFields.effort { a.effort = v } else { a.permissionMode = v }
            }
            session.objectWillChange.send()
        case .workspace:
            if field == \LoadoutFields.speed {
                session.editLoadout(.workspace, restart: false) { $0.speed = v }
                return
            }
            let previous = model.store.board(session.boardID)
            model.store.update(session.boardID) { board in
                var options = board.options
                var f = (engine.kind == .claude ? options.claude : options.codex) ?? LoadoutFields()
                f[keyPath: field] = v
                if engine.kind == .claude { options.claude = f } else { options.codex = f }
                board.workspace = options
            }
            if field == \LoadoutFields.permissionMode, let previous {
                HarnessSessions.shared.permissionsChanged(from: previous)
            }
            session.objectWillChange.send()
        case .pitwall: break
        }
    }

    // MARK: Instructions

    private var instructionsSummary: String {
        let n = session.loadoutLevels().filter { !($0.1.instructions ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        return n == 0 ? "None" : "\(n) level\(n == 1 ? "" : "s")"
    }

    private var instructionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(session.loadoutLevels().reversed().filter { $0.0 != .pitwall && $0.0 != level }, id: \.0) { l, f in
                if let t = f.instructions, !t.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("From " + label(l)).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.tertiary)
                        Text(t).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(6)
                    }
                }
            }
            InstructionsField(text: currentInstructions, placeholder: level == .session ? "Add instructions for this chat…" : "Instructions…") { v in
                setInstructions(v)
            }
            Text(isClaude ? "Added to the system prompt. CLAUDE.md loads as usual." : "Sent as developer instructions. AGENTS.md loads as usual.")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    private var currentInstructions: String {
        session.loadoutLevels().first { $0.0 == level }?.1.instructions ?? ""
    }

    private func setInstructions(_ v: String) {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if level == .agent, let id = session.agent?.id {
            model.updateAgent(id) { $0.instructions = t.isEmpty ? nil : t }
            session.objectWillChange.send()
        } else {
            session.editLoadout(level, restart: false) { $0.instructions = t.isEmpty ? nil : t }
        }
        session.noteChange("instructions", "Instructions updated  from next chat", afterTurn: false)
    }

    // MARK: Skills

    private var skillsSummary: String {
        guard !skills.isEmpty else { return isClaude ? "None installed" : "—" }
        return "\(skills.filter { session.skillOn($0.name) }.count) of \(skills.count)"
    }

    private var skillsSection: some View {
        let only = session.resolved(\.onlyChosenSkills)
        let shown = skills.filter { skillQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(skillQuery) || $0.description.localizedCaseInsensitiveContains(skillQuery) }
        return VStack(alignment: .leading, spacing: 8) {
            if skills.isEmpty {
                Text(isClaude ? "No skills installed for this folder." : "Codex lists its skills once this chat has started.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary)
            } else {
                HStack(spacing: 6) {
                    Picker("", selection: Binding(get: { only?.value ?? false }, set: { v in
                        edit(restart: true, key: "only", note: v ? "Only chosen skills load" : "All installed skills load") { $0.onlyChosenSkills = v }
                    })) {
                        Text("Installed + chosen").tag(false)
                        Text("Only chosen").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                }
                from(only?.from)
                if skills.count > 8 {
                    TextField("Filter skills", text: $skillQuery)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .padding(.horizontal, 8).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                }
                ForEach(shown) { k in
                    toggleRow(title: k.name, detail: k.description, source: k.source,
                              from: session.resolved(\.skills, name: k.name)?.from, isOn: session.skillOn(k.name),
                              set: { v in setSkill(k.name, v) },
                              reset: session.resolved(\.skills, name: k.name)?.from == level ? { setSkill(k.name, nil) } : nil)
                }
            }
        }
    }

    // MARK: Integrations

    private var integrationsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            toggleRow(title: "Pitwall", detail: "The canvas: terminals, files, previews", source: "built in  always on",
                      from: nil, isOn: true, locked: true, set: { _ in })
            ForEach(integrations) { i in
                toggleRow(title: i.name, detail: i.summary, source: i.source,
                          from: session.resolved(\.integrations, name: i.name)?.from, isOn: session.integrationOn(i),
                          set: { v in setIntegration(i.name, v) },
                          reset: session.resolved(\.integrations, name: i.name)?.from == level ? { setIntegration(i.name, nil) } : nil)
            }
            if integrations.isEmpty {
                Text("No MCP servers found in ~/.claude.json, .mcp.json, plugins or Codex's config.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary)
            }
            Text(isClaude
                 ? "Only what's on here loads."
                 : "Only what's on here loads. ChatGPT apps don't load in harness chats.")
                .font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            Button("Check MCP servers…") { model.showSettings(.tools) }
                .buttonStyle(.link).font(.system(size: 12))
        }
    }

    private var scheduleSummary: String {
        let n = Scheduler.shared.schedules(agent: session.agent?.id ?? "").filter(\.enabled).count
        return n == 0 ? "None" : "\(n) on"
    }

    // MARK: Away

    private var awaySummary: String {
        let ready = AwayRelay.shared.readyChannels.map(\.title)
        if ready.isEmpty { return "No channel" }
        return (session.resolved(\.awayRelay)?.value ?? true) ? ready.joined(separator: ", ") : "Off"
    }

    private var awaySection: some View {
        let a = session.resolved(\.awayRelay)
        let ready = AwayRelay.shared.readyChannels
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Send to my phone when I'm away").font(.system(size: 12))
                Spacer()
                Toggle("", isOn: Binding(get: { a?.value ?? true }, set: { v in
                    edit(restart: false, key: "away", note: v ? "Away approvals on" : "Away approvals off") { $0.awayRelay = v }
                })).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            from(a?.from)
            Text(ready.isEmpty
                 ? "No phone channel yet. Connect Telegram or Slack in Settings → Away."
                 : "Approvals and questions go to \(ready.map(\.title).joined(separator: " and ")) when you're away or they've waited \(Int(Prefs.shared.awayUnansweredMinutes)) min.")
                .font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            if ready.isEmpty {
                Button("Open Settings") {
                    model.showSettings(.away)
                }
                .buttonStyle(.action(.secondary))
            }
        }
    }

    // MARK: Limits

    private var limitsSummary: String {
        if !isClaude {
            return session.resolved(\.tokenCap).map { HarnessSession.tokens($0.value) + " cap" } ?? "No cap"
        }
        return session.resolved(\.budgetUSD).map { String(format: "$%.2f cap", $0.value) } ?? "No cap"
    }

    @ViewBuilder private var limitsSection: some View {
        if isClaude { claudeLimits } else { codexLimits }
    }

    private var codexLimits: some View {
        let c = session.resolved(\.tokenCap)
        let used = session.record?.tokensUsed ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Token cap per chat").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("No cap") { edit(restart: false, key: "cap", note: "Token cap removed") { $0.tokenCap = nil } }
                    ForEach([250_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000], id: \.self) { n in
                        Button(HarnessSession.tokens(n)) { edit(restart: false, key: "cap", note: "Token cap \(HarnessSession.tokens(n))") { $0.tokenCap = n } }
                    }
                } label: {
                    Text(c.map { HarnessSession.tokens($0.value) } ?? "No cap").font(.system(size: 12))
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            from(c?.from)
            if let cap = c?.value, cap > 0 {
                ProgressView(value: min(1, Double(used) / Double(cap))).controlSize(.small)
                    .tint(used >= cap ? .red : Color(ns: Theme.blue))
            }
            Text("Used so far: \(HarnessSession.tokens(used)) tokens. Codex has no dollar budget; past the cap Pitwall stops sending new messages (the current turn finishes).")
                .font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var claudeLimits: some View {
        let b = session.resolved(\.budgetUSD)
        let f = session.resolved(\.fallbackModel)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Budget per chat").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                BudgetField(value: b?.value) { v in
                    edit(restart: true, key: "budget", note: v.map { String(format: "Budget $%.2f", $0) } ?? "Budget removed") { $0.budgetUSD = v }
                }
            }
            from(b?.from)
            HStack(spacing: 6) {
                Text("Fallback model").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("None") { edit(restart: true, key: "fallback", note: "No fallback model") { $0.fallbackModel = nil } }
                    ForEach(engine.models.filter { $0.id != session.chosenModel }) { m in
                        Button(m.label) { edit(restart: true, key: "fallback", note: "Fallback \(m.label)") { $0.fallbackModel = m.id } }
                    }
                } label: {
                    Text(engine.models.first { $0.id == f?.value }?.label ?? "None").font(.system(size: 12))
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            from(f?.from)
            Text("Claude Code stops the chat past the budget, and switches to the fallback when the model is overloaded.")
                .font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Helpers

    /// nil clears this level's say, so the level above decides again.
    private func setSkill(_ name: String, _ v: Bool?) {
        edit(restart: true, key: "skill-" + name, note: v.map { "\(name) \($0 ? "on" : "off")" } ?? "\(name) back to default") { f in
            var m = f.skills ?? [:]
            m[name] = v
            f.skills = m.isEmpty ? nil : m
        }
    }

    private func setIntegration(_ name: String, _ v: Bool?) {
        edit(restart: true, key: "mcp-" + name, note: v.map { "\(name) \($0 ? "on" : "off")" } ?? "\(name) back to default") { f in
            var m = f.integrations ?? [:]
            m[name] = v
            f.integrations = m.isEmpty ? nil : m
        }
    }

    private func edit(restart: Bool, key: String, note: String, _ change: @escaping (inout LoadoutFields) -> Void) {
        session.editLoadout(level, restart: restart, note: (key, note), change)
    }

    private func toggleRow(title: String, detail: String, source: String, from l: LoadoutLevel?, isOn: Bool,
                           locked: Bool = false, set: @escaping (Bool) -> Void, reset: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).layoutPriority(1)
                    Text(source).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
                    from(l)
                }
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .help(detail)
            Spacer(minLength: 4)
            if locked {
                Text("On").font(.system(size: 11)).foregroundStyle(.tertiary).padding(.top, 2)
            } else {
                Toggle("", isOn: Binding(get: { isOn }, set: set)).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
        }
        .contextMenu {
            if let reset { Button("Use \(level == .session ? "the agent's" : "the default") setting", action: reset) }
        }
    }
}

/// A multi-line field that saves when you press ⌘⏎ or leave it.
private struct InstructionsField: View {
    let text: String
    let placeholder: String
    let save: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $draft, axis: .vertical)
            .textFieldStyle(.plain).font(.system(size: 12))
            .lineLimit(2...8)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(focused ? 0.18 : 0.08)))
            .focused($focused)
            .onAppear { draft = text }
            .onChange(of: text) { _, v in if !focused { draft = v } }
            .onChange(of: focused) { _, f in if !f, draft != text { save(draft) } }
            .onSubmit { save(draft) }
    }
}

/// Dollars, or empty for no cap.
private struct BudgetField: View {
    let value: Double?
    let save: (Double?) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 2) {
            Text("$").foregroundStyle(.tertiary)
            TextField("none", text: $draft).textFieldStyle(.plain).frame(width: 56).multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { _, f in if !f { commit() } }
        }
        .font(.system(size: 12).monospacedDigit())
        .padding(.horizontal, 7).frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .onAppear { draft = value.map { String(format: "%.2f", $0) } ?? "" }
    }

    private func commit() {
        let t = draft.trimmingCharacters(in: .whitespaces)
        let v = Double(t)
        if (v ?? 0) <= 0 { if value != nil { save(nil) }; draft = ""; return }
        if v != value { save(v) }
    }
}
