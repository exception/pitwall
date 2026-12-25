import SwiftUI

enum WorkspaceIssue: LocalizedError {
    case invalidBranch
    var errorDescription: String? { "Choose a valid branch or leave the base empty to use HEAD." }
}

/// Stored with a single board. Absent values inherit, including on pre-0.3 boards.
struct WorkspaceOptions: Equatable, Codable {
    var monogram: String?
    var provider: EngineKind?
    var claude: LoadoutFields?
    var codex: LoadoutFields?
    var codeWorktree: Bool?
    var chatWorktree: Bool?
    var prefix: String?
    var base: String?
    var setup: String?
    var test: String?
    var run: String?
    var smartSections: Bool?

    static func validRef(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_./-]*\z"#, options: .regularExpression) != nil &&
            !s.contains("..") && !s.contains("//") && !s.contains("/.") && !s.hasSuffix(".") &&
            !s.hasSuffix("/") && !s.split(separator: "/").contains { $0.hasSuffix(".lock") }
    }

    func loadout(_ kind: EngineKind, common: LoadoutFields?) -> LoadoutFields {
        var value = common ?? LoadoutFields()
        let overrides = kind == .claude ? claude : codex
        value.model = overrides?.model ?? value.model
        value.effort = overrides?.effort ?? value.effort
        value.permissionMode = overrides?.permissionMode ?? value.permissionMode
        return value
    }
}

struct WorkspaceSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var prefs = Prefs.shared
    let board: Board
    @State private var name: String
    @State private var path: String
    @State private var color: Int
    @State private var options: WorkspaceOptions
    @State private var instructions: String
    @State private var dollars: String
    @State private var tokens: String
    @State private var resetting = false
    @State private var saved = false
    @State private var resetLegacy = false
    @State private var saveFailed = false
    @State private var tab: Int

    init(model: AppModel, board: Board) {
        self.model = model
        self.board = board
        _tab = State(initialValue: model.workspaceTab)
        _name = State(initialValue: board.name)
        _path = State(initialValue: board.root ?? "")
        _color = State(initialValue: board.colorIndex)
        _options = State(initialValue: board.options)
        let defaults = board.harness?.defaults
        _instructions = State(initialValue: defaults?.instructions ?? "")
        _dollars = State(initialValue: defaults?.budgetUSD.map { String($0) } ?? "")
        _tokens = State(initialValue: defaults?.tokenCap.map { String($0) } ?? "")
    }

    private var invalid: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a workspace name." }
        if !path.isEmpty && path != board.root && (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            return "Select an existing folder."
        }
        if path.isEmpty && (options.chatWorktree == true || options.codeWorktree == true) { return "Choose a project folder for new worktrees." }
        if let prefix = options.prefix, (prefix.lowercased() != prefix || !WorkspaceOptions.validRef(prefix + "chat")) { return "Use a lowercase Git branch prefix." }
        if let base = options.base, !WorkspaceOptions.validRef(base) { return WorkspaceIssue.invalidBranch.errorDescription }
        if !dollars.isEmpty && !(Double(dollars).map { $0.isFinite && $0 > 0 } ?? false) { return "Enter a positive USD amount." }
        if !tokens.isEmpty && (Int(tokens) ?? 0) <= 0 { return "Enter a positive token count." }
        return nil
    }

    private func save() {
        guard invalid == nil, let original = model.store.board(board.id) else { return }
        model.store.update(board.id) { b in
            b.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            b.root = path.isEmpty ? nil : path
            b.colorIndex = color
            b.workspace = options == WorkspaceOptions() ? nil : options
            var h = b.harness ?? HarnessData()
            var common = h.defaults ?? LoadoutFields()
            if resetLegacy { common.model = nil; common.effort = nil; common.permissionMode = nil }
            common.instructions = instructions.isEmpty ? nil : instructions
            common.budgetUSD = Double(dollars)
            common.tokenCap = Int(tokens)
            h.defaults = common.isEmpty ? nil : common
            b.harness = h
        }
        if let current = model.store.board(board.id) {
            HarnessSessions.shared.permissionsChanged(from: original)
            for record in current.harness?.sessions ?? [] {
                guard let chat = HarnessSessions.shared.existing(record.id) else { continue }
                let engine = chat.engine.kind
                let previous = original.options.loadout(engine, common: original.harness?.defaults)
                let next = current.options.loadout(engine, common: current.harness?.defaults)
                if previous != next {
                    chat.objectWillChange.send()
                    if previous.budgetUSD != next.budgetUSD {
                        chat.restartAfterTurn()
                    }
                    if previous.tokenCap != next.tokenCap { chat.deliverReports() }
                }
            }
        }
        for window in Windows.shared.all where window.model.boardID == board.id { window.model.applyWorkspaceDefaults() }
        saveFailed = !model.store.checkpoint(board.id)
        saved = !saveFailed
        resetLegacy = false
    }

    var body: some View {
        Card {
            HStack(spacing: 14) {
                Text(options.monogram ?? String(name.prefix(2)).uppercased())
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white).frame(width: 47, height: 47)
                    .background(Color(ns: Theme.boardColors[color % Theme.boardColors.count]), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.headline).lineLimit(1)
                    Text(path.isEmpty ? "Scratch workspace" : (path as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).font(.callout)
                }
                Spacer()
                Button("Reset overrides…") { resetting = true }
                Button(saved ? "Saved" : "Save changes", action: save).disabled(invalid != nil || saved)
                    .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
            }
            if let invalid { Text(invalid).foregroundStyle(.red).font(.callout) }
            if saveFailed { Text("Changes applied in memory. Couldn’t write the workspace to disk. Try saving again.").foregroundStyle(.red) }
        }
        .onChange(of: options) { saved = false }
        .onChange(of: [name, path, String(color), instructions, dollars, tokens]) { saved = false }
        .confirmationDialog("Reset this workspace’s provider defaults, limits, instructions, commands and worktree options? Save to apply.", isPresented: $resetting) {
            Button("Reset overrides", role: .destructive) {
                options = WorkspaceOptions(monogram: options.monogram)
                instructions = ""; dollars = ""; tokens = ""
                resetLegacy = true
                saved = false
            }
        }
        Picker("Category", selection: $tab) {
            Text("General").tag(0)
            Text("Agents").tag(1)
            Text("Git & commands").tag(2)
        }.pickerStyle(.segmented).labelsHidden()
        switch tab {
        case 0: identity
        case 1: agents
        default: git
        }
    }

    private func field(_ key: WritableKeyPath<WorkspaceOptions, String?>) -> Binding<String> {
        Binding(get: { options[keyPath: key] ?? "" }, set: { options[keyPath: key] = $0.isEmpty ? nil : $0 })
    }

    private var identity: some View {
        Card {
            Row("Name") { TextField("Workspace", text: $name).frame(width: 240) }
            Divider()
            Row("Monogram", "Up to two characters") {
                TextField("Auto", text: field(\.monogram)).frame(width: 62)
                    .onChange(of: options.monogram) { _, value in options.monogram = value.map { String($0.prefix(2)) } }
            }
            Divider()
            Row("Color") {
                HStack {
                    ForEach(Theme.boardColors.indices, id: \.self) { i in
                        Button { color = i } label: {
                            Circle().fill(Color(ns: Theme.boardColors[i])).frame(width: 23, height: 23)
                                .overlay { if i == color { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
                        }.buttonStyle(.plain).accessibilityLabel("Color \(i + 1)")
                    }
                }
            }
            Divider()
            Row("Project folder", "Used for new sessions. Existing chats and tiles keep their folders.") {
                Button("Choose…") { model.chooseFile(directories: true) { path = $0.path } }
                if !path.isEmpty { Button("Clear") { path = "" } }
            }
            Divider()
            Row("Group chats by status", "Show working and review sections in Harness.") {
                Toggle("", isOn: Binding(get: { options.smartSections ?? true }, set: { options.smartSections = $0 })).toggleStyle(.switch).labelsHidden()
            }
        }
    }

    private var agents: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card {
                Row("Preferred provider", "For new chats and Code dispatches") {
                    Picker("", selection: $options.provider) {
                        Text("Use app defaults").tag(nil as EngineKind?)
                        ForEach(EngineKind.allCases) { Text($0.label).tag(Optional($0)) }
                    }.labelsHidden().frame(width: 190)
                }
                Divider()
                provider(.claude, fields: $options.claude)
                Divider()
                provider(.codex, fields: $options.codex)
                Text("Model and effort apply to both modes. Harness chat and agent overrides take priority. Permissions and limits apply in Harness.").font(.callout).foregroundStyle(.secondary)
            }
            Card {
                Text("Shared Harness instructions").fontWeight(.medium)
                TextField("Project conventions, test commands, files to leave alone…", text: $instructions, axis: .vertical).lineLimit(4...10)
                Divider()
                Row("Claude budget", "USD per chat") { TextField("No limit", text: $dollars).frame(width: 110) }
                Row("Codex token cap", "Per chat") { TextField("No limit", text: $tokens).frame(width: 110) }
            }
        }
    }

    private func provider(_ kind: EngineKind, fields: Binding<LoadoutFields?>) -> some View {
        let engine = HarnessSessions.engineCatalog(kind)
        let key = kind.rawValue
        let settings = options.loadout(kind, common: resetLegacy ? nil : board.harness?.defaults)
        let model = settings.model ?? prefs.chatModels[key]
        let effort = settings.effort ?? prefs.chatEfforts[key]
        func set(_ path: WritableKeyPath<LoadoutFields, String?>, _ value: String?) {
            var f = fields.wrappedValue ?? .init()
            f[keyPath: path] = value
            fields.wrappedValue = f.isEmpty ? nil : f
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                PickerIcon.engine(kind).image(size: 16)
                Text(kind.label).fontWeight(.medium)
                Spacer()
                Text(fields.wrappedValue == nil ? "Inherited" : "Custom").font(.caption).foregroundStyle(.secondary)
                Button("Reset") { fields.wrappedValue = nil }.disabled(fields.wrappedValue == nil)
            }
            HStack {
                PickerPill {
                    ModelPickerLabel(engine: kind, name: engine.models.first { $0.id == model }?.label ?? model ?? "Default",
                                     effort: engine.efforts(for: model).first { $0.id == effort })
                } content: { close in
                    ModelPicker(engine: engine, model: model, effort: effort, resolved: nil, busy: false, setModel: {
                        set(\.model, $0)
                        if !engine.efforts(for: $0).contains(where: { $0.id == effort }) { set(\.effort, nil) }
                    }, setEffort: { set(\.effort, $0) }, close: close)
                }
                Spacer()
                Picker("Permissions", selection: Binding(get: { fields.wrappedValue?.permissionMode }, set: { set(\.permissionMode, $0) })) {
                    Text("Inherit").tag(nil as String?)
                    ForEach(engine.permissionModes) { Text($0.label).tag(Optional($0.id)) }
                }.frame(maxWidth: 255)
            }
        }
    }

    private var git: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card {
                Row("New Harness chats", "Start in a separate worktree by default.") {
                    Toggle("", isOn: Binding(get: { options.chatWorktree ?? false }, set: { options.chatWorktree = $0 })).toggleStyle(.switch).labelsHidden()
                }
                Row("Code dispatches") {
                    Picker("", selection: $options.codeWorktree) {
                        Text("Inherit (\(prefs.worktreeByDefault ? "New worktree" : "Current folder"))").tag(nil as Bool?)
                        Text("Current folder").tag(Optional(false))
                        Text("New worktree").tag(Optional(true))
                    }.labelsHidden().frame(width: 205)
                }
                Divider()
                Row("Branch prefix") { TextField("pw/", text: field(\.prefix)).frame(width: 205) }
                Row("Base branch", "For new agent worktrees") { TextField("HEAD", text: field(\.base)).frame(width: 205) }
            }
            Card {
                Text("Project commands").fontWeight(.medium)
                Text("Run from the chat’s actions menu in its working folder. Commands never run when you open a workspace.").font(.callout).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                    GridRow { Text("Setup"); TextField("Setup command", text: field(\.setup)) }
                    GridRow { Text("Test"); TextField("Test command", text: field(\.test)) }
                    GridRow { Text("Start"); TextField("Start command", text: field(\.run)) }
                }
            }
        }
    }
}
