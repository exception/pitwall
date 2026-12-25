import SwiftUI

extension AppModel {
    func updateAgent(_ id: String, _ change: @escaping (inout HarnessAgent) -> Void) {
        let previous = board
        store.update(boardID) { b in
            guard let i = b.harness?.agents.firstIndex(where: { $0.id == id }) else { return }
            change(&b.harness!.agents[i])
        }
        let old = previous.harness?.agent(id)
        let new = board.harness?.agent(id)
        if old?.permissionMode != new?.permissionMode || old?.loadout?.permissionMode != new?.loadout?.permissionMode {
            HarnessSessions.shared.permissionsChanged(from: previous)
        }
    }
}

/// An agent's identity and loadout: who it is, how it thinks, what it runs on.
/// Changes apply to new chats and the next time a chat's engine starts.
struct AgentPanel: View {
    @ObservedObject var model: AppModel
    let agentID: String
    @State private var name = ""
    @State private var instructions = ""
    @State private var ollama: [Ollama.Model]?
    @State private var checking = false
    @State private var checked = false
    @State private var growing: String?
    @State private var growError: String?

    private var agent: HarnessAgent? { model.harness.agent(agentID) }
    private var engine: ChatEngine { HarnessSessions.engine(agent?.engine ?? .claude) }

    var body: some View {
        if let a = agent {
            VStack(alignment: .leading, spacing: 16) {
                identity(a)
                field("Instructions", hint: "Added to every chat's system prompt.") {
                    TextEditor(text: $instructions)
                        .font(.system(size: 12))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 76)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                        .overlay(alignment: .topLeading) {
                            if instructions.isEmpty {
                                Text("e.g. Keep answers short. Run the tests before saying you're done.")
                                    .font(.system(size: 12)).foregroundStyle(.tertiary).padding(.horizontal, 11).padding(.vertical, 6)
                                    .allowsHitTesting(false)
                            }
                        }
                        .onChange(of: instructions) { _, v in model.updateAgent(agentID) { $0.instructions = v.isEmpty ? nil : v } }
                }
                field("Runs on", hint: nil) { runsOn(a) }
                if a.local == nil {
                    field("Defaults for new chats", hint: nil) { defaults(a) }
                }
                Divider()
                Button(role: .destructive) {
                    model.editingAgentID = nil
                    // Once the popover has gone, or the alert has nowhere to show.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { model.removingAgentID = agentID }
                } label: {
                    Label("Remove \(a.name)…", systemImage: "trash").font(.system(size: 12))
                }
                .buttonStyle(.plain).foregroundStyle(Color(ns: Theme.red))
            }
            .padding(18)
            .frame(width: 380)
            .onAppear {
                name = a.name
                instructions = a.instructions ?? ""
            }
            // Look for Ollama whenever the agent goes local, however it got there.
            .task(id: a.local != nil) { if a.local != nil { refreshOllama() } }
        }
    }

    // MARK: Sections

    static let icons = ["sparkle", "brain.head.profile", "hammer", "wrench.and.screwdriver", "ladybug", "magnifyingglass",
                        "doc.text", "paintbrush", "flask", "shield", "bolt", "terminal",
                        "cube", "leaf", "flame", "star", "globe", "book"]

    private func identity(_ a: HarnessAgent) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                AgentAvatar(agent: a, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    TextField("Name", text: $name)
                        .textFieldStyle(.plain).font(.system(size: 16, weight: .semibold))
                        .padding(.horizontal, 8).frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                        .onSubmit(saveName)
                        .onChange(of: name) { _, _ in saveName() }
                        .accessibilityLabel("Agent name")
                    Text(a.local != nil ? "\(a.engine.label) on this Mac" : a.engine.label)
                        .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.leading, 8)
                }
            }
            field("Look", hint: nil) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 7) {
                        ForEach(1..<Theme.boardColors.count, id: \.self) { i in
                            Button { model.updateAgent(agentID) { $0.colorIndex = i } } label: {
                                Circle().fill(Color(ns: Theme.boardColors[i])).frame(width: 18, height: 18)
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(a.colorIndex == i ? 0.9 : 0), lineWidth: 2).padding(-3))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Color \(i)")
                            .accessibilityAddTraits(a.colorIndex == i ? .isSelected : [])
                        }
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 10), alignment: .leading, spacing: 6) {
                        iconButton(nil, a)
                        ForEach(Self.icons, id: \.self) { iconButton($0, a) }
                    }
                }
            }
        }
    }

    private func iconButton(_ icon: String?, _ a: HarnessAgent) -> some View {
        let on = a.icon == icon
        return Button { model.updateAgent(agentID) { $0.icon = icon } } label: {
            Group {
                if let icon { Image(systemName: icon).font(.system(size: 13)) }
                else { Text(a.initials).font(.system(size: 11, weight: .bold)) }
            }
            .frame(width: 30, height: 30)
            .foregroundStyle(on ? Color.white : Color.primary.opacity(0.75))
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(on ? AgentAvatar.color(a) : Color.primary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(icon == nil ? "Initials" : icon!)
        .accessibilityLabel(icon == nil ? "Use initials" : "Icon \(icon!)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func saveName() {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty, n != agent?.name { model.updateAgent(agentID) { $0.name = n } }
    }

    private func runsOn(_ a: HarnessAgent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            choice(selected: a.local == nil, icon: .engine(a.engine), title: a.engine == .claude ? "Anthropic's models" : "OpenAI's models",
                   detail: a.engine == .claude ? "Fable, Opus, Sonnet, Haiku with your Claude login" : "The GPT models with your ChatGPT login") {
                model.updateAgent(agentID) { $0.local = nil }
            }
            choice(selected: a.local != nil, icon: .ollama, title: "A model on this Mac",
                   detail: "Through Ollama. Private and free; slower, and small models struggle with tools.") {
                if a.local == nil { model.updateAgent(agentID) { $0.local = LocalModel(model: "") } }
            }
            if a.local != nil { localModels(a) }
        }
    }

    @ViewBuilder private func localModels(_ a: HarnessAgent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if ollama == nil && (checking || !checked) {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Looking for Ollama…") }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            } else if ollama == nil {
                Label("Ollama isn't running. Open it, then check again.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(Color(ns: Theme.amberText))
                Button("Check again", action: refreshOllama).controlSize(.small)
            } else if ollama!.isEmpty {
                Text("Ollama has no models. Pull one in Terminal, e.g. `ollama pull qwen3`.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                ForEach(ollama!) { m in localRow(m, selected: a.local?.model == m.name) }
            }
            if let growError { Text(growError).font(.system(size: 11)).foregroundStyle(Color(ns: Theme.red)) }
        }
        .padding(.leading, 26)
    }

    private func localRow(_ m: Ollama.Model, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { model.updateAgent(agentID) { $0.local = LocalModel(model: m.name) } } label: {
                HStack(spacing: 8) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 12)).foregroundStyle(selected ? Color(ns: Theme.blue) : .secondary)
                    Text(m.name).font(.system(size: 12, weight: selected ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text([m.parameterSize, m.context.map { "\($0 / 1024)k ctx" }].compactMap { $0 }.joined(separator: "   "))
                        .font(.system(size: 11)).foregroundStyle(.tertiary).fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if selected && !m.tools {
                Text("This model can't call tools, so it can only talk.").font(.system(size: 11)).foregroundStyle(Color(ns: Theme.amberText))
                    .padding(.leading, 20)
            }
            if selected && m.contextTooSmall {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ollama gives it \((m.context ?? 4096) / 1024)k tokens of context; coding agents need about 32k, or your message gets cut off.")
                        .font(.system(size: 11)).foregroundStyle(Color(ns: Theme.amberText))
                        .fixedSize(horizontal: false, vertical: true)
                    if m.canGrow {
                        Button(growing == m.name ? "Making a copy…" : "Make a copy with a bigger context") { grow(m) }
                            .controlSize(.small).disabled(growing != nil)
                            .help("Creates \(m.name.split(separator: ":").first ?? "")-\(min(m.maxContext ?? 32768, 65536) / 1024)k in Ollama: same weights, no extra disk.")
                    }
                }
                .padding(.leading, 20)
            }
        }
    }

    private func defaults(_ a: HarnessAgent) -> some View {
        HStack(spacing: 6) {
            let current = engine.models.first { $0.id == a.model }
            PickerPill {
                ModelPickerLabel(engine: a.engine, name: current?.label ?? a.model ?? "Engine default",
                                 effort: engine.efforts(for: a.model).first { $0.id == a.effort })
            } content: { close in
                ModelPicker(engine: engine, model: a.model, effort: a.effort, resolved: nil, busy: false,
                            setModel: { m in model.updateAgent(agentID) { $0.model = m } },
                            setEffort: { e in model.updateAgent(agentID) { $0.effort = e } },
                            speed: a.loadout?.speed,
                            setSpeed: { v in model.updateAgent(agentID) { var f = $0.loadout ?? LoadoutFields(); f.speed = v; $0.loadout = f } },
                            close: close)
            }
            let perm = a.permissionMode ?? engine.permissionModes[0].id
            PickerPill {
                Image(systemName: "lock.shield").font(.system(size: 10))
                Text(engine.permissionModes.first { $0.id == perm }?.label ?? perm)
            } content: { close in
                PermissionPicker(engine: engine, mode: perm, set: { p in model.updateAgent(agentID) { $0.permissionMode = p } }, close: close)
            }
        }
    }

    // MARK: Helpers

    private func field<C: View>(_ title: String, hint: String?, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
            c()
            if let hint { Text(hint).font(.system(size: 11)).foregroundStyle(.tertiary) }
        }
    }

    private func choice(selected: Bool, icon: PickerIcon, title: String, detail: String, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14)).foregroundStyle(selected ? Color(ns: Theme.blue) : .secondary).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        icon.image(size: 15)
                        Text(title).font(.system(size: 13, weight: .semibold))
                    }
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func refreshOllama() {
        checking = true
        Task {
            let list = await Ollama.models(base: agent?.local?.baseURL ?? "http://localhost:11434")
            await MainActor.run {
                ollama = list
                checking = false
                checked = true
                // Just switched to local: start on the best model there is.
                if agent?.local?.model.isEmpty == true,
                   let m = list?.first(where: { !$0.contextTooSmall && $0.tools }) ?? list?.first(where: \.tools) ?? list?.first {
                    model.updateAgent(agentID) { $0.local?.model = m.name }
                }
            }
        }
    }

    private func grow(_ m: Ollama.Model) {
        growing = m.name
        growError = nil
        let ctx = min(m.maxContext ?? 32768, 65536)
        Task {
            do {
                let copy = try await Ollama.copyWithContext(m.name, context: ctx)
                let list = await Ollama.models()
                await MainActor.run {
                    ollama = list
                    model.updateAgent(agentID) { $0.local = LocalModel(model: copy) }
                    growing = nil
                }
            } catch {
                await MainActor.run { growError = error.localizedDescription; growing = nil }
            }
        }
    }
}
