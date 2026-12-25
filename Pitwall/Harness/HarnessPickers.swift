import SwiftUI

// The composer's loadout pickers and the "Add agent" chooser: popovers that
// say what each choice means, instead of bare menus of names.

/// A pill in the composer that opens a popover.
struct PickerPill<Label: View, Content: View>: View {
    @ViewBuilder var label: () -> Label
    @ViewBuilder var content: (_ close: @escaping () -> Void) -> Content
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                label()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 9).frame(height: 24)
            .background(Capsule().fill(Color.primary.opacity(open ? 0.12 : 0.06)))
            .foregroundStyle(.secondary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .top) {
            content { open = false }
        }
    }
}

/// Keep the selected provider, model and reasoning level readable at a glance.
struct ModelPickerLabel: View {
    let engine: EngineKind
    let name: String
    var effort: EngineOption?

    var body: some View {
        HStack(spacing: 5) {
            PickerIcon.engine(engine).image(size: 14)
            Text(name).fontWeight(.medium).foregroundStyle(Color.primary).lineLimit(1)
            if let effort {
                Text(effort.label)
                    .foregroundStyle(effort.id == "persistent" ? Color.persistentEffort : Color.secondary)
                    .fixedSize()
            }
        }
    }
}

/// Model and effort, together: the "how smart, how hard" choice.
/// Models on the left (search, favourites, ⌘1–9), reasoning on the right,
/// speed along the bottom.
struct ModelPicker: View {
    let engine: ChatEngine
    let model: String?
    let effort: String?
    /// The model the engine says it's running, when none was picked.
    let resolved: String?
    let busy: Bool
    let setModel: (String) -> Void
    let setEffort: (String) -> Void
    /// Fast/standard, where the model offers a faster tier (nil = not here).
    var speed: String? = nil
    var setSpeed: ((String) -> Void)? = nil
    let close: () -> Void
    @State private var query = ""
    @State private var showOlder = false
    // Keep the open picker on the values being edited, even if a session
    // override masks the agent or workspace default we just changed.
    @State private var pickedModel: String?
    @State private var pickedEffort: String?
    @State private var pickedSpeed: String?
    /// Keyboard highlight in the model list (↑/↓, ⏎).
    @State private var cursor: String?
    @State private var hovered: String?
    @FocusState private var searching: Bool
    @AppStorage("favoriteModels", store: UserDefaults.pitwall) private var favoritesRaw = ""
    @ObservedObject private var codex = CodexModels.shared

    static let width: CGFloat = 560

    private var favorites: [String] { favoritesRaw.split(separator: ",").map(String.init) }

    private func toggleFavorite(_ id: String) {
        var f = favorites
        if let i = f.firstIndex(of: id) { f.remove(at: i) } else { f.append(id) }
        favoritesRaw = f.joined(separator: ",")
    }

    private var current: ModelOption? {
        engine.models.first { $0.id == (pickedModel ?? model) }
            ?? engine.models.first { m in resolved.map { $0.contains(m.id) || m.id == $0 } ?? false }
            ?? engine.models.first { $0.isDefault }
    }

    /// Favourites first, then the rest in the engine's order; older ones only when asked or searched.
    private var visible: [ModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let all = engine.models.filter { m in
            q.isEmpty || m.label.localizedCaseInsensitiveContains(q) || m.id.localizedCaseInsensitiveContains(q)
                || m.detail.localizedCaseInsensitiveContains(q)
        }
        let fav = favorites
        let pinned = all.filter { fav.contains($0.id) }.sorted { (fav.firstIndex(of: $0.id) ?? 0) < (fav.firstIndex(of: $1.id) ?? 0) }
        let rest = all.filter { !fav.contains($0.id) && (!$0.isOlder || showOlder || !q.isEmpty) }
        return pinned + rest
    }

    var body: some View {
        let current = current
        let list = visible
        // Reserve the tallest reasoning list so clicking a model doesn't move the rows.
        let maxEfforts = engine.models.map { ($0.efforts ?? engine.efforts).count }.max() ?? engine.efforts.count
        let olderHidden = query.isEmpty && !showOlder ? engine.models.filter { $0.isOlder && !favorites.contains($0.id) }.count : 0
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                modelColumn(list, current: current, olderHidden: olderHidden)
                    .frame(maxWidth: .infinity)
                Divider()
                reasoningColumn(current)
                    .frame(width: 206)
            }
            .frame(height: height(list.count + (olderHidden > 0 ? 1 : 0), efforts: maxEfforts))
            Divider()
            footer(current)
        }
        .frame(width: Self.width)
        .onAppear {
            if engine.kind == .codex { CodexModels.shared.refresh() }
            cursor = current?.id
            searching = true
        }
    }

    /// Tall enough for both columns without scrolling, up to a point.
    private func height(_ rows: Int, efforts: Int) -> CGFloat {
        let models = 44 + CGFloat(max(rows, 1)) * 33 + 16
        let reasoning = 44 + CGFloat(efforts) * 31 + 16 + 44
        return min(380, max(220, models, reasoning))
    }

    // MARK: Models

    private func modelColumn(_ list: [ModelOption], current: ModelOption?, olderHidden: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.tertiary)
                TextField("Search \(engine.kind == .claude ? "Claude" : "Codex") models…", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .focused($searching)
                    .onChange(of: query) { _, _ in cursor = visible.first?.id }
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
                        let ids = visible.map(\.id)
                        guard !ids.isEmpty else { return .ignored }
                        let i = cursor.flatMap { ids.firstIndex(of: $0) } ?? -1
                        let next = press.key == .downArrow ? min(ids.count - 1, i + 1) : max(0, i - 1)
                        cursor = ids[next]
                        return .handled
                    }
                    .onKeyPress(.return) {
                        guard let id = cursor ?? visible.first?.id else { return .ignored }
                        pick(id)
                        return .handled
                    }
                    .onKeyPress(.escape) { close(); return .handled }
                    .accessibilityLabel("Search models")
            }
            .padding(.horizontal, 12).frame(height: 38)
            .overlay(alignment: .bottom) {
                Rectangle().fill(searching ? Color(ns: Theme.blue).opacity(0.8) : Color.primary.opacity(0.08))
                    .frame(height: searching ? 1.5 : 1)
            }
            .padding(.horizontal, 8).padding(.top, 6)
            ScrollViewReader { proxy in
                FitOrScroll {
                    VStack(spacing: 1) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, m in
                            modelRow(m, index: i, selected: m.id == current?.id).id(m.id)
                        }
                        if list.isEmpty {
                            Text("No models match “\(query)”").font(.system(size: 12)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                        if olderHidden > 0 {
                            Button { withAnimation(Motion.when(.easeOut(duration: 0.15))) { showOlder = true } } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                    Text("More models").font(.system(size: 12))
                                    Text("\(olderHidden)").font(.system(size: 11)).foregroundStyle(.tertiary)
                                    Spacer()
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: cursor) { _, id in
                    guard let id else { return }
                    withAnimation(Motion.when(.easeOut(duration: 0.12))) { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func modelRow(_ m: ModelOption, index: Int, selected: Bool) -> some View {
        let fav = favorites.contains(m.id)
        let lit = cursor == m.id || hovered == m.id
        return HStack(spacing: 8) {
            Button { pick(m.id) } label: {
                HStack(spacing: 8) {
                    PickerIcon.engine(engine.kind).image(size: 15)
                    Text(m.label).font(.system(size: 13, weight: selected ? .semibold : .regular)).lineLimit(1)
                    if selected {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(ns: Theme.blue))
                    }
                    if m.isDefault {
                        Text("Default").font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let p = m.price {
                        (Text(String(repeating: "$", count: p)).foregroundColor(.secondary)
                         + Text(String(repeating: "$", count: max(0, 3 - p))).foregroundColor(Color.secondary.opacity(0.35)))
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .help(["", "Cheapest", "Mid-priced", "Most expensive"][min(3, max(0, p))])
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(NumberKey(index: index))
            Button { toggleFavorite(m.id) } label: {
                Image(systemName: fav ? "star.fill" : "star").font(.system(size: 11))
                    .foregroundStyle(fav ? Color(ns: Theme.amber) : Color.secondary)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(fav || lit ? 1 : 0)
            .help(fav ? "Remove from favourites" : "Add to favourites (shown first)")
            .accessibilityLabel(fav ? "Unfavourite \(m.label)" : "Favourite \(m.label)")
            Text(index < 9 ? "⌘\(index + 1)" : "").font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 26, height: 18)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(index < 9 ? 0.06 : 0)))
        }
        .padding(.leading, 10).padding(.trailing, 6).frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(lit ? 0.08 : selected ? 0.05 : 0)))
        .onHover { hovered = $0 ? m.id : (hovered == m.id ? nil : hovered) }
        .help(m.detail)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(m.label). \(m.detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// ⌘1–⌘9 pick the first nine rows.
    private struct NumberKey: ViewModifier {
        let index: Int
        func body(content: Content) -> some View {
            if index < 9 {
                content.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            } else {
                content
            }
        }
    }

    private func pick(_ id: String) {
        cursor = id
        pickedModel = id
        setModel(id)
    }

    // MARK: Reasoning

    private func reasoningColumn(_ current: ModelOption?) -> some View {
        let efforts = engine.efforts(for: current?.id)
        let effortID = pickedEffort ?? effort ?? current?.defaultEffort
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Reasoning").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                Text(current?.label ?? "").font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
            }
            .padding(.horizontal, 14).frame(height: 38)
            .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
            .padding(.horizontal, 4).padding(.top, 6)
            FitOrScroll {
                VStack(spacing: 1) {
                    ForEach(efforts) { e in
                        let on = e.id == effortID
                        Button {
                            pickedEffort = e.id
                            setEffort(e.id)
                        } label: {
                            HStack(spacing: 6) {
                                if e.id == "persistent" {
                                    Image(systemName: "infinity").font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Color.persistentEffort)
                                }
                                Text(e.label).font(.system(size: 13, weight: on ? .semibold : .regular))
                                    .foregroundStyle(e.id == "persistent" && on ? Color.persistentEffort : Color.primary)
                                Spacer(minLength: 4)
                                if e.id == current?.defaultEffort && !on {
                                    Text("Default").font(.system(size: 11)).foregroundStyle(.tertiary)
                                }
                                if on {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(Color(ns: Theme.blue))
                                }
                            }
                            .padding(.horizontal, 10).frame(height: 30)
                            .background(HoverFill(selected: on))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(e.detail)
                        .accessibilityLabel("\(e.label). \(e.detail)")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(8)
            }
            Spacer(minLength: 0)
            Text(efforts.first { $0.id == effortID }?.detail ?? "The model's default amount of reasoning.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.bottom, 10)
        }
    }

    // MARK: Footer

    private func footer(_ current: ModelOption?) -> some View {
        HStack(spacing: 10) {
            if let speeds = current?.speeds, let setSpeed {
                let all = [EngineOption(id: "default", label: "Standard", detail: "Normal speed and usage")] + speeds
                let on = pickedSpeed ?? speed ?? "default"
                HStack(spacing: 2) {
                    ForEach(all) { o in
                        let sel = o.id == on
                        Button {
                            pickedSpeed = o.id
                            setSpeed(o.id)
                        } label: {
                            HStack(spacing: 4) {
                                if o.id != "default" { Image(systemName: "bolt.fill").font(.system(size: 10)) }
                                Text(o.label).font(.system(size: 12, weight: sel ? .semibold : .regular))
                            }
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(sel ? Color.primary.opacity(0.12) : .clear))
                            .foregroundStyle(sel ? Color.primary : Color.secondary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(o.detail)
                        .accessibilityAddTraits(sel ? .isSelected : [])
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                .fixedSize(horizontal: true, vertical: false)
            }
            let shown = engine.models.first { $0.id == (hovered ?? cursor) } ?? current
            Text(shown?.detail ?? "Using \(engine.kind.label)'s default model. Pick one to keep it.").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if busy {
                Text("Applies from your next message").font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize()
            }
            Button("Done", action: close).controlSize(.small)
        }
        .padding(.horizontal, 12).frame(minHeight: 44)
    }
}

/// Content as is when it fits, in a scroll view when it doesn't (and so
/// offscreen renders, which can't draw scroll views, show it when it fits).
struct FitOrScroll<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ViewThatFits(in: .vertical) {
            content().fixedSize(horizontal: false, vertical: true)
            ScrollView { content() }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Rows highlight under the pointer, like a menu.
struct HoverFill: View {
    var selected = false
    @State private var hover = false
    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(hover ? 0.08 : selected ? 0.04 : 0))
            .onHover { hover = $0 }
    }
}

/// What the agent may do without asking.
struct PermissionPicker: View {
    let engine: ChatEngine
    let mode: String
    var ceiling: AgentAccess? = nil
    let set: (String) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("PERMISSIONS").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
                .padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(engine.permissionModes.filter { AgentAccess.bounded($0.id, by: ceiling, for: engine.kind) == $0.id }) { p in
                let on = p.id == mode
                Button { set(p.id); close() } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(p.id)).font(.system(size: 12)).frame(width: 16).padding(.top, 1)
                            .foregroundStyle(on ? Color(ns: Theme.blue) : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.label).font(.system(size: 13, weight: .semibold))
                            Text(p.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Color(ns: Theme.blue)) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(HoverFill(selected: on))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(8).padding(.top, 4)
        .frame(width: 300)
    }

    private func icon(_ id: String) -> String {
        switch id {
        case "default", "untrusted": return "hand.raised"
        case "acceptEdits", "on-request": return "bolt.shield"
        case "plan", "read-only": return "eye"
        case "auto", "auto_review": return "sparkles"
        default: return "lock.shield"
        }
    }
}

/// Choosing an engine for a new agent.
struct AddAgentPicker: View {
    let add: (EngineKind) -> Void
    /// Where to look for `.claude/agents` (the workspace folder).
    var templateFolder: String?
    @State private var templates: [AgentTemplate] = []
    var addTemplate: (AgentTemplate) -> Void = { _ in }
    let close: () -> Void
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("NEW AGENT").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
                .padding(.horizontal, 6).padding(.bottom, 2)
            ForEach(EngineKind.allCases) { e in
                Button { add(e); close() } label: {
                    HStack(alignment: .top, spacing: 12) {
                        PickerIcon.engine(e).image(size: 24)
                            .frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.label).font(.system(size: 13, weight: .semibold))
                            Text(e.blurb).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(HoverFill())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(e.label). \(e.blurb)")
            }
            Text("You can change its name, model and instructions later.")
                .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.horizontal, 6).padding(.top, 2)
            if !templates.isEmpty {
                Divider().padding(.vertical, 4)
                Text("FROM YOUR CLAUDE AGENTS").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                if templates.count > 6 {
                    TextField("Filter", text: $query).textFieldStyle(.plain).font(.system(size: 12))
                        .padding(.horizontal, 8).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(templates.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.description.localizedCaseInsensitiveContains(query) }) { t in
                            Button { addTemplate(t); close() } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(t.name).font(.system(size: 12.5, weight: .medium))
                                        Text(t.source).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                                    }
                                    if !t.description.isEmpty {
                                        Text(t.description).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(HoverFill())
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 300)
        .task { templates = AgentTemplate.load(cwd: templateFolder) }
    }
}

extension EngineKind {
    var blurb: String {
        switch self {
        case .claude: return "Anthropic's coding agent: Opus, Sonnet and Haiku. Uses your Claude login."
        case .codex: return "OpenAI's coding agent: the GPT models. Uses your ChatGPT login."
        }
    }
}
