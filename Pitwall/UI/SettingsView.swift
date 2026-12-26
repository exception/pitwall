import SwiftUI
import AppKit

struct SettingsView: View {
    enum Section: String, CaseIterable, Identifiable {
        case workspace, workflows, appearance, canvas, terminal, notifications, agents, tools, insights, data, away, macs
        var id: String { rawValue }

        var group: String {
            switch self {
            case .appearance, .canvas, .terminal, .notifications: "General"
            case .agents, .tools, .insights, .data: "Pitwall"
            case .workspace, .workflows: "Workspace"
            case .away, .macs: "Connections"
            }
        }

        var title: String {
            switch self {
            case .workflows: "Workflows"
            case .workspace: "Workspace settings"
            case .appearance: "Appearance"
            case .canvas: "Canvas & motion"
            case .agents: "Agents & models"
            case .tools: "MCP & tools"
            case .notifications: "Notifications"
            case .away: "Away"
            case .macs: "Macs"
            case .terminal: "Terminal"
            case .insights: "Workflow insights"
            case .data: "Local data"
            }
        }

        var symbol: String {
            switch self {
            case .workflows: "point.3.connected.trianglepath.dotted"
            case .workspace: "folder.badge.gearshape"
            case .appearance: "paintpalette"
            case .canvas: "square.grid.2x2"
            case .agents: "cpu"
            case .tools: "puzzlepiece.extension"
            case .notifications: "bell"
            case .away: "antenna.radiowaves.left.and.right"
            case .macs: "laptopcomputer"
            case .terminal: "terminal"
            case .insights: "waveform.path.ecg"
            case .data: "lock"
            }
        }

        func matches(_ search: String) -> Bool {
            let keywords = switch self {
            case .workflows: "pipeline graph template automation team recipe"
            case .workspace: "project name folder branch worktree provider model permissions effort scripts commands defaults instructions limits budget"
            case .appearance: "theme light dark system sidebar header dither workspace rail navigation"
            case .canvas: "grid wires snap zoom animations tiles cards"
            case .terminal: "shell font size ghostty compatibility"
            case .notifications: "sound dock toast alerts badge"
            case .agents: "worktree effort reasoning claude codex prompts chat spend subagent portal"
            case .tools: "servers integrations connectors claude codex login sign in authentication status health"
            case .insights: "review suggestions schedule activity ollama"
            case .data: "privacy tracking telemetry retention recording clear history metrics"
            case .away: "phone telegram slack approvals"
            case .macs: "remote mesh connect pairing"
            }
            return search.isEmpty || "\(title) \(group) \(keywords)".localizedCaseInsensitiveContains(search)
        }
    }

    @ObservedObject var model: AppModel
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var availability = AgentAvailability.shared
    @AppStorage("sidebarHeader", store: UserDefaults.pitwall) private var header: HeaderArt = .summit
    @AppStorage("workspaceRail", store: UserDefaults.pitwall) private var rail = true
    @State private var query = ""
    @FocusState private var searching: Bool
    private var section: Section { model.settingsSection ?? .appearance }
    private var matches: [Section] { Section.allCases.filter { $0.matches(query.trimmingCharacters(in: .whitespaces)) } }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider().opacity(0.6)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("Settings")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    Text(section.group)
                    Spacer()
                    Button { model.panel = nil } label: {
                        Image(systemName: "xmark").frame(width: 26, height: 26).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Close settings  Esc").accessibilityLabel("Close settings")
                }
                .foregroundStyle(.secondary).font(.system(size: 12))
                .padding(.horizontal, 22).frame(height: 48)
                Divider().opacity(0.6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(section.title).font(.system(size: 25, weight: .bold)).tracking(-0.6)
                        content
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, 26).padding(.vertical, 32)
                    .frame(maxWidth: .infinity)
                }
                .id(section)
            }
            .background(Color(ns: Theme.canvas))
        }
        .padding(.top, model.topShift)
        .background(Color(ns: Theme.sidebarFill))
        .ignoresSafeArea()
        .onChange(of: model.settingsSearchToken) { searching = true }
    }

    private func select(_ item: Section) {
        searching = false
        if item == .insights { model.showInsights() }
        else { model.showSettings(item) }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarHeader(model: model, settings: true)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                TextField("Search settings", text: $query)
                    .textFieldStyle(.plain).focused($searching).foregroundStyle(.primary)
                    .onSubmit { if let first = matches.first { select(first) } }
                if query.isEmpty { Text("⌘F").font(.caption) }
                else {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .padding(.horizontal, 10).frame(height: 32)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12).padding(.top, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(["General", "Workspace", "Pitwall", "Connections"], id: \.self) { group in
                        let results = matches.filter { $0.group == group }
                        if !results.isEmpty {
                            Text(group).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.top, 19).padding(.bottom, 5)
                            ForEach(results) { item in
                                Button { select(item) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: item.symbol).frame(width: 16).foregroundStyle(.secondary)
                                        Text(item.title).fontWeight(section == item ? .semibold : .regular)
                                        Spacer()
                                        if item == .insights {
                                            Image(systemName: "sidebar.right").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 10).frame(height: 33)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(section == item ? 0.09 : 0)))
                                    .background(HoverFill()).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    if matches.isEmpty { Text("No matching settings").foregroundStyle(.secondary).padding() }
                }
                .padding(.horizontal, 10)
            }
            Button { model.panel = nil } label: {
                HStack {
                    Label("Back to workspace", systemImage: "arrow.left")
                    Spacer()
                    Text("Esc").font(.caption)
                }
                .padding(18).foregroundStyle(.secondary).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .frame(width: 234)
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .workflows: TeamEditor(model: model).id(model.boardID)
        case .workspace: WorkspaceSettings(model: model, board: model.store.board(model.editingBoardID ?? model.boardID) ?? model.board).id((model.editingBoardID ?? model.boardID) + String(model.workspaceTab))
        case .appearance: appearance
        case .canvas: canvas
        case .agents: agents
        case .tools: ToolsSettings(board: model.board).id(model.boardID)
        case .notifications: notifications
        case .away: AwaySettings(prefs: prefs)
        case .macs: MacsSettings()
        case .terminal: terminal
        case .data: LocalDataSettings(model: model)
        case .insights: EmptyView()
        }
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Theme").fontWeight(.semibold)
                HStack(spacing: 14) {
                    ThemeCard(title: "Match System", mode: "system", selected: prefs.appearance == "system") { prefs.appearance = "system" }
                    ThemeCard(title: "Light", mode: "light", selected: prefs.appearance == "light") { prefs.appearance = "light" }
                    ThemeCard(title: "Dark", mode: "dark", selected: prefs.appearance == "dark") { prefs.appearance = "dark" }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Sidebar header").fontWeight(.semibold)
                HStack(spacing: 12) {
                    ForEach(HeaderArt.allCases, id: \.self) { art in
                        Button { header = art } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                art.preview.frame(height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                    .overlay(RoundedRectangle(cornerRadius: 9)
                                        .strokeBorder(header == art ? Color.accentColor : .primary.opacity(0.12),
                                                      lineWidth: header == art ? 2 : 1))
                                HStack(spacing: 6) {
                                    Text(art.rawValue)
                                    if header == art { Image(systemName: "checkmark.circle").foregroundStyle(Color.accentColor) }
                                }.font(.system(size: 12, weight: header == art ? .semibold : .regular))
                            }
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(header == art ? .isSelected : [])
                    }
                }
            }
            VStack(alignment: .leading, spacing: 15) {
                Text("Navigation").fontWeight(.semibold)
                Row("Workspace rail", "Keep workspace shortcuts visible in Harness and Code.") {
                    Toggle("Workspace rail", isOn: $rail).labelsHidden().toggleStyle(.switch)
                }
                Divider()
                Row("Animations", "Animate mode changes, tile navigation and alerts.") {
                    Toggle("Animations", isOn: $prefs.animations).labelsHidden().toggleStyle(.switch)
                }
            }
        }
    }

    // MARK: Canvas

    private var canvas: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        Row("Animations", "Flying between tiles, toasts and glows.") { Toggle("", isOn: $prefs.animations).labelsHidden().toggleStyle(.switch) }
                        Row("Live wires", "Current flows along links when agents talk.") { Toggle("", isOn: $prefs.liveWires).labelsHidden().toggleStyle(.switch).disabled(!prefs.animations) }
                    }
                    WirePreview(on: prefs.wiresOn)
                }
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    Label("Reduce Motion is on in System Settings, so animations stay off.", systemImage: "figure.walk.motion")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Card {
                Row("Dot grid", "Subtle dots for spatial orientation.") { Toggle("", isOn: $prefs.showGrid).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Snap to grid", "Tiles align to an 11-point grid as you drag.") { Toggle("", isOn: $prefs.snapToGrid).labelsHidden().toggleStyle(.switch) }
            }
            Card {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Status cards").font(.system(size: 13, weight: .semibold))
                        Text("When you zoom out past this point, agents become readable cards.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        HStack {
                            Slider(value: $prefs.cardZoom, in: 0.2...0.8, step: 0.05)
                            Text("\(Int(prefs.cardZoom * 100))%").font(.system(size: 12).monospacedDigit()).frame(width: 40)
                        }
                    }
                    CardThresholdPreview(threshold: prefs.cardZoom)
                }
            }
            Card {
                Row("Dev Mode", "A corner HUD with frame rate, memory, CPU and canvas/agent counters. ⌥⌘D") { Toggle("", isOn: $prefs.devMode).labelsHidden().toggleStyle(.switch) }
            }
        }
    }

    // MARK: Agents

    private var agents: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card {
                Text("Default agent").font(.system(size: 13, weight: .semibold))
                HStack(spacing: 12) {
                    ForEach(AgentKind.allCases.filter { availability.isInstalled($0) || prefs.defaultAgent == $0.rawValue }) { a in
                        AgentChoice(kind: a, selected: prefs.defaultAgent == a.rawValue) { prefs.defaultAgent = a.rawValue }
                    }
                }
            }
            Card {
                Text("Chats").font(.system(size: 13, weight: .semibold))
                Text("What new Harness chats start on. An agent's own defaults, and each chat's picker, win over these.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach(EngineKind.allCases) { e in
                    Divider()
                    ChatDefaultRow(engine: e, prefs: prefs)
                }
            }
            Card {
                Row("New worktree by default", "Each new agent works on its own branch in .worktrees/.") { Toggle("", isOn: $prefs.worktreeByDefault).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Detect blocking prompts", "Read an agent's screen for questions like folder trust, even without hooks.") { Toggle("", isOn: $prefs.detectPrompts).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Image gallery", "Collect images agents mention into a gallery on the tile.") { Toggle("", isOn: $prefs.imageGallery).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Sub-agent tiles", "Show Claude's sub-agents as small linked tiles.") { Toggle("", isOn: $prefs.showSubagents).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Agents can open portals", "Let agents start or reach an agent in another workspace (another repo) with open_portal. You can always open one from a tile's menu.") { Toggle("", isOn: $prefs.agentPortals).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Show spend", "What each agent has cost so far, on its tile and in the workspace's total.") { Toggle("", isOn: $prefs.showCost).labelsHidden().toggleStyle(.switch) }
            }
        }
    }

    // MARK: Notifications

    private var notifications: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card {
                Row("Toasts", "A card in the corner when an agent needs you.", symbol: "rectangle.portrait.on.rectangle.portrait") { Toggle("", isOn: $prefs.toasts).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("System notifications", "When Pitwall is in the background.", symbol: "bell") { Toggle("", isOn: $prefs.systemNotifications).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Dock badge", "Number of agents waiting on you.", symbol: "app.badge") { Toggle("", isOn: $prefs.dockBadge).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row("Sound", "A soft chime when an agent needs you.", symbol: "speaker.wave.2") { Toggle("", isOn: $prefs.sound).labelsHidden().toggleStyle(.switch) }
            }
        }
    }

    // MARK: Terminal

    private var monoFamilies: [String] {
        NSFontManager.shared.availableFontFamilies.filter { fam in
            guard let f = NSFont(name: fam, size: 12) ?? NSFontManager.shared.font(withFamily: fam, traits: [], weight: 5, size: 12) else { return false }
            return f.isFixedPitch || fam.localizedCaseInsensitiveContains("mono") || fam.localizedCaseInsensitiveContains("code")
        }
    }

    private var terminal: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card {
                Row("Font") {
                    Picker("", selection: $prefs.fontFamily) {
                        Text("Default (JetBrains Mono)").tag("")
                        Divider()
                        ForEach(monoFamilies, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 240)
                }
                Divider()
                Row("Size") {
                    Stepper("\(Int(prefs.fontSize)) pt", value: $prefs.fontSize, in: 9...24, step: 1)
                }
                TerminalPreview(family: prefs.fontFamily, size: prefs.fontSize)
            }
            Card {
                Row("Compatibility mode", "Report the terminal as xterm-256color. Use this if some programs (macOS top, older servers over ssh) say “Error opening terminal”.") {
                    Toggle("", isOn: $prefs.compatTerm).labelsHidden().toggleStyle(.switch)
                }
            }
            Card {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Advanced").font(.system(size: 13, weight: .semibold))
                        Text("Everything else uses Ghostty's config format.").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open terminal.ghostty") { NSWorkspace.shared.open(PitwallPaths.terminalConfig) }
                    Button("Reload") { GhosttyRuntime.shared.reloadConfig() }
                }
            }
        }
    }
}

// MARK: - Building blocks

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

struct Row<Control: View>: View {
    let title: String
    var subtitle: String?
    var symbol: String?
    @ViewBuilder var control: Control

    init(_ title: String, _ subtitle: String? = nil, symbol: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title; self.subtitle = subtitle; self.symbol = symbol; self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let subtitle { Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 16)
            control
        }
    }
}

private struct ThemeCard: View {
    let title: String
    let mode: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    if mode == "system" {
                        mini(dark: false)
                        mini(dark: true).mask {
                            HStack(spacing: 0) { Color.clear; Color.black }
                        }
                    } else {
                        mini(dark: mode == "dark")
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 2.5 : 1))
                Text(title).font(.system(size: 12, weight: selected ? .semibold : .regular))
            }
        }
        .buttonStyle(.plain)
    }

    /// The two halves of Match System share exactly the same layout.
    private func mini(dark: Bool) -> some View {
        let canvas = Color(ns: dark ? Theme.hex(0x101115) : Theme.hex(0xF5F6F8))
        let sidebar = Color(ns: dark ? Theme.hex(0x1D1F25) : Theme.hex(0xE5E7EC))
        let line = Color(ns: dark ? Theme.hex(0x50535D) : Theme.hex(0xBEC1CA))
        return GeometryReader { geo in
            HStack(spacing: 0) {
                VStack(spacing: 6) {
                    ForEach(0..<3) { _ in
                        Capsule().fill(line).frame(height: 4)
                    }
                    Spacer()
                }
                .padding(.horizontal, 9).padding(.top, 23)
                .frame(width: geo.size.width * 0.27)
                .background(sidebar)
                VStack(alignment: .leading, spacing: 7) {
                    Capsule().fill(line).frame(width: geo.size.width * 0.48, height: 5)
                    Capsule().fill(line).frame(width: geo.size.width * 0.39, height: 4)
                    Spacer()
                    RoundedRectangle(cornerRadius: 5).fill(sidebar).frame(height: 20)
                        .overlay(alignment: .trailing) {
                            Circle().fill(Color(ns: Theme.blue)).frame(width: 8, height: 8).padding(.trailing, 7)
                        }
                }
                .padding(.horizontal, 11).padding(.top, 23).padding(.bottom, 12)
                .background(canvas)
            }
        }
    }
}

private struct AgentChoice: View {
    let kind: AgentKind
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                PickerIcon.agent(kind).image(size: 18)
                    .font(.system(size: 16, weight: .medium))
                Text(kind.title).font(.system(size: 12, weight: .semibold))
                Text(kind == .claude ? "Live status, sub-agents, canvas tools" : (kind == .codex ? "OpenAI Codex CLI" : "Any command"))
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(selected ? 0.08 : 0.03)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Two tiles joined by a link; current flows along it when live wires are on.
private struct WirePreview: View {
    let on: Bool
    var body: some View {
        TimelineView(.animation(paused: !on)) { ctx in
            Canvas { g, size in
                let a = CGRect(x: 6, y: 18, width: 58, height: 44)
                let b = CGRect(x: size.width - 64, y: size.height - 62, width: 58, height: 44)
                var p = Path()
                p.move(to: CGPoint(x: a.maxX, y: a.midY))
                p.addCurve(to: CGPoint(x: b.minX, y: b.midY), control1: CGPoint(x: a.maxX + 40, y: a.midY), control2: CGPoint(x: b.minX - 40, y: b.midY))
                g.stroke(p, with: .color(.secondary.opacity(0.5)), lineWidth: 1.5)
                if on {
                    let phase = CGFloat(ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)) * -24
                    g.stroke(p, with: .color(Color(ns: Theme.amber)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [1.5, 22], dashPhase: phase))
                    g.stroke(p, with: .color(Color(ns: Theme.amber).opacity(0.35)), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [10, 14], dashPhase: phase / 2))
                }
                for r in [a, b] {
                    g.fill(Path(roundedRect: r, cornerRadius: 7), with: .color(Color(nsColor: .controlBackgroundColor)))
                    g.stroke(Path(roundedRect: r, cornerRadius: 7), with: .color(.primary.opacity(0.12)))
                }
            }
        }
        .frame(width: 200, height: 110)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
    }
}

/// Shows a tile at 30%, 50% and 70% zoom: live content above the threshold,
/// a status card below it.
private struct CardThresholdPreview: View {
    let threshold: Double
    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            ForEach([0.3, 0.5, 0.7], id: \.self) { z in
                VStack(spacing: 4) {
                    Group {
                        if z < threshold {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 3) { Circle().fill(Color(ns: Theme.green)).frame(width: 5, height: 5); RoundedRectangle(cornerRadius: 1).fill(.primary.opacity(0.6)).frame(width: 22, height: 3) }
                                RoundedRectangle(cornerRadius: 1).fill(.primary.opacity(0.3)).frame(width: 30, height: 2)
                                RoundedRectangle(cornerRadius: 1).fill(.primary.opacity(0.3)).frame(width: 20, height: 2)
                            }
                            .padding(6)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(0..<5) { i in RoundedRectangle(cornerRadius: 0.5).fill(.primary.opacity(0.25)).frame(width: CGFloat([34, 26, 30, 18, 28][i]), height: 1.5) }
                            }
                            .padding(6)
                        }
                    }
                    .frame(width: 50 * (0.6 + z), height: 36 * (0.6 + z), alignment: .topLeading)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                    Text("\(Int(z * 100))%").font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 200, height: 96, alignment: .bottom)
    }
}

private struct TerminalPreview: View {
    let family: String
    let size: Double
    var font: Font {
        family.isEmpty ? .system(size: size, design: .monospaced) : .custom(family, size: size)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("you@mac pitwall % git status").font(font)
            Text("On branch main  nothing to commit").font(font).foregroundStyle(.secondary)
            (Text("● ").foregroundColor(Color(ns: Theme.green)) + Text("Update(slack.rs) ⎿ 18 additions")).font(font)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(ns: Theme.terminalBG)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// One engine's default model and effort for new chats.
private struct ChatDefaultRow: View {
    let engine: EngineKind
    @ObservedObject var prefs: Prefs

    var body: some View {
        let e = HarnessSessions.engine(engine)
        let key = engine.rawValue
        let model = prefs.chatModels[key]
        let current = e.models.first { $0.id == model }
        let efforts = e.efforts(for: model)
        let effort = prefs.chatEfforts[key]
        HStack {
            Text(engine.label).font(.system(size: 13))
            Spacer()
            PickerPill {
                ModelPickerLabel(engine: engine, name: current?.label ?? model ?? "Engine default",
                                 effort: efforts.first { $0.id == effort })
            } content: { close in
                VStack(alignment: .leading, spacing: 0) {
                    ModelPicker(engine: e, model: model, effort: effort, resolved: nil, busy: false,
                                setModel: { prefs.chatModels[key] = $0 }, setEffort: { prefs.chatEfforts[key] = $0 }, close: close)
                    Divider()
                    Button("Use the engine's default") {
                        prefs.chatModels[key] = nil
                        prefs.chatEfforts[key] = nil
                        close()
                    }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.blue))
                    .disabled(model == nil && effort == nil)
                    .padding(12)
                }
            }
        }
    }
}
