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

/// Five bars, filled to the effort level.
struct EffortMeter: View {
    let level: Int
    let of: Int
    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<of, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < level ? Color.primary.opacity(0.75) : Color.primary.opacity(0.18))
                    .frame(width: 2.5, height: 4 + CGFloat(i) * 6 / CGFloat(max(1, of - 1)))
            }
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }
}

/// Model and effort, together: the "how smart, how hard" choice.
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
    @State private var showOlder = false
    @ObservedObject private var codex = CodexModels.shared

    var body: some View {
        let current = engine.models.first { $0.id == model }
            ?? engine.models.first { m in resolved.map { $0.contains(m.id) || m.id == $0 } ?? false }
            ?? engine.models.first { $0.isDefault }
        let efforts = engine.efforts(for: current?.id)
        let effortID = effort ?? current?.defaultEffort
        let main = engine.models.filter { !$0.isOlder }
        let older = engine.models.filter(\.isOlder)
        VStack(alignment: .leading, spacing: 0) {
            section("Model")
            VStack(spacing: 2) {
                ForEach(main) { m in row(m, selected: m.id == current?.id) }
                if !older.isEmpty {
                    Button { withAnimation(.easeOut(duration: 0.15)) { showOlder.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showOlder ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                            Text("More models").font(.system(size: 12))
                            Text("\(older.count)").font(.system(size: 11)).foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showOlder { ForEach(older) { m in row(m, selected: m.id == current?.id) } }
                }
            }
            .padding(.horizontal, 6)
            Divider().padding(.vertical, 8)
            section("Effort")
            VStack(alignment: .leading, spacing: 8) {
                options(efforts, selected: effortID, set: setEffort)
                Text(efforts.first { $0.id == effortID }?.detail ?? "The model's default amount of reasoning.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if busy {
                    Text("Changes apply from your next message.").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 14)
            if let speeds = current?.speeds, let setSpeed {
                Divider().padding(.bottom, 8)
                section("Speed")
                let all = [EngineOption(id: "default", label: "Standard", detail: "Normal speed and usage")] + speeds
                let on = speed ?? "default"
                VStack(alignment: .leading, spacing: 8) {
                    options(all, selected: on, set: setSpeed)
                    Text(all.first { $0.id == on }?.detail ?? "").font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16).padding(.bottom, 14)
            }
        }
        .padding(.top, 12)
        .frame(width: 340)
        .onAppear { if engine.kind == .codex { CodexModels.shared.refresh() } }
    }

    // Reserve room for the widest selected label in every equal-width segment.
    static func fits(_ choices: [EngineOption], width: CGFloat) -> Bool {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let widest = choices.map { ceil(($0.label as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        return CGFloat(choices.count) * (widest + 14) + 2 <= width
    }

    @ViewBuilder private func options(_ choices: [EngineOption], selected: String?, set: @escaping (String) -> Void) -> some View {
        if Self.fits(choices, width: 340 - 32) {
            segmented(choices, selected: selected, set: set)
        } else {
            OptionMenu(choices: choices, selected: selected, set: set)
        }
    }

    private struct OptionMenu: View {
        let choices: [EngineOption]
        let selected: String?
        let set: (String) -> Void
        @State private var open = false

        var body: some View {
            let label = choices.first { $0.id == selected }?.label ?? "Default"
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    if selected == "persistent" {
                        Image(systemName: "infinity").foregroundStyle(Color.persistentEffort)
                    }
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 28)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .popover(isPresented: $open) {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(choices) { choice in
                            let on = choice.id == selected
                            Button {
                                open = false
                                set(choice.id)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                        .opacity(on ? 1 : 0).frame(width: 14)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(choice.label).font(.system(size: 12, weight: .semibold))
                                        if !choice.detail.isEmpty {
                                            Text(choice.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(8).background(HoverFill(selected: on)).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    .padding(6)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: 308, height: min(360, CGFloat(choices.count) * 52 + 12))
            }
        }
    }

    private func segmented(_ options: [EngineOption], selected: String?, set: @escaping (String) -> Void) -> some View {
        HStack(spacing: 2) {
            ForEach(options) { o in
                let on = o.id == selected
                Button { set(o.id) } label: {
                    Text(o.label).font(.system(size: 11, weight: on ? .semibold : .regular))
                        .frame(maxWidth: .infinity).frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(on ? Color(ns: Theme.blue).opacity(0.9) : Color.clear))
                        .foregroundStyle(on ? Color.white : Color.primary.opacity(0.8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    private func section(_ t: String) -> some View {
        Text(t.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
            .padding(.horizontal, 16).padding(.bottom, 6)
    }

    private func row(_ m: ModelOption, selected: Bool) -> some View {
        Button { setModel(m.id); close() } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color(ns: Theme.blue)).opacity(selected ? 1 : 0)
                    .frame(width: 12).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(m.label).font(.system(size: 13, weight: .semibold))
                        if m.isDefault {
                            Text("Default").font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if let p = m.price {
                            (Text(String(repeating: "$", count: p)).foregroundColor(.secondary)
                             + Text(String(repeating: "$", count: 3 - p)).foregroundColor(Color.secondary.opacity(0.35)))
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .help(["", "Cheapest", "Mid-priced", "Most expensive"][p])
                        }
                    }
                    if !m.detail.isEmpty {
                        Text(m.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(HoverFill(selected: selected))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(m.label). \(m.detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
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
    let set: (String) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("PERMISSIONS").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
                .padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(engine.permissionModes) { p in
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
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(ns: Theme.boardColors[(e == .claude ? 1 : 3) % Theme.boardColors.count]))
                            .frame(width: 30, height: 30)
                            .overlay(Image(systemName: e == .claude ? "sparkle" : "chevron.left.forwardslash.chevron.right")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white))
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
