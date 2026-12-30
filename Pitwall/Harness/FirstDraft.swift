import SwiftUI

/// Reserve the attachment folder now, but only allocate a chat and worktree on send.
struct FirstDraft: Codable, Equatable {
    var id = "h-" + UUID().uuidString.prefix(8).lowercased()
    var text = ""
    var files: [URL] = []
    var agentID: String?
    var overrides = LoadoutFields()
    var worktree: Bool?

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty }

    mutating func choose(_ id: String) {
        guard agentID != id else { return }
        agentID = id
        overrides = LoadoutFields()
    }
}

extension AppModel {
    func beginChat(agentID: String? = nil) {
        ensureHarness()
        panel = nil
        inspection = nil
        focusedSide = .main
        store.update(boardID) { b in
            b.harness?.selectedSessionID = nil
            if let agentID {
                var draft = b.harness?.firstDraft ?? FirstDraft()
                draft.choose(agentID)
                b.harness?.firstDraft = draft
            }
        }
        harnessFocusToken += 1
    }

    func firstAgent(_ draft: FirstDraft) -> HarnessAgent? {
        if let id = draft.agentID { return harness.agent(id) }
        if let provider = board.options.provider {
            return harness.agents.first { $0.engine == provider && $0.local == nil }
        }
        return harness.agents.first
    }

    @discardableResult
    func submitFirst(_ draft: FirstDraft) -> Bool {
        guard !draft.isEmpty, harness.selectedSessionID == nil else { return false }
        // Never silently redirect a draft whose agent was removed.
        if draft.agentID != nil && firstAgent(draft) == nil { return false }
        guard let id = newChat(agentID: draft.agentID, first: draft),
              let session = HarnessSessions.shared.session(id, boardID: boardID) else { return false }
        session.send(Attachments.compose(draft.text.trimmingCharacters(in: .whitespacesAndNewlines), draft.files))
        return true
    }
}

struct HarnessEmpty: View {
    @ObservedObject var model: AppModel
    let boardID: String
    @State private var draft: FirstDraft
    @State private var focused = false
    @StateObject private var mentions = MentionPicker()

    init(model: AppModel) {
        self.model = model
        boardID = model.boardID
        _draft = State(initialValue: model.harness.firstDraft ?? FirstDraft())
    }

    private var agent: HarnessAgent? { model.firstAgent(draft) }
    private var missing: Bool { draft.agentID != nil && agent == nil }
    private var kind: EngineKind { agent?.engine ?? model.board.options.provider ?? .claude }
    private var engine: ChatEngine { HarnessSessions.engineCatalog(kind) }
    private var name: String { agent?.name ?? (missing ? "Choose agent" : kind.label) }
    private var worktree: Bool { draft.worktree ?? model.board.options.chatWorktree ?? false }

    private func attach(_ urls: [URL]) {
        for url in urls where !draft.files.contains(url) { draft.files.append(url) }
        focused = true
    }

    private var mentionChoices: [MentionChoice] {
        focused ? mentions.choices(draft.text, board: model.board, excluding: nil) : []
    }

    private func submit() {
        guard model.boardID == boardID, !missing else { return }
        if !model.submitFirst(draft) { focused = true }
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 540
            ScrollView {
                VStack(spacing: 19) {
                    Text("What are we working on?")
                        .font(.system(size: compact ? 21 : 26, weight: .semibold)).tracking(-0.6)
                        .multilineTextAlignment(.center)
                    VStack(alignment: .leading, spacing: 14) {
                        if !draft.files.isEmpty {
                            AttachmentStrip(files: draft.files.map(\.path), removable: { draft.files.remove(at: $0) },
                                            thumb: 64, chat: draft.id, annotated: { source, copy in
                                if let i = draft.files.firstIndex(of: source) { draft.files[i] = copy }
                                focused = true
                            })
                        }
                        if !mentionChoices.isEmpty {
                            MentionMenu(choices: mentionChoices, selected: min(mentions.index, mentionChoices.count - 1)) { mentions.pick($0, &draft.text); focused = true }
                                .task(id: model.board.root) { await mentions.loadFiles(model.board.root) }
                        }
                        ZStack(alignment: .topLeading) {
                            if draft.text.isEmpty {
                                Text(missing ? "Write a message…" : "Message \(name)…").font(.system(size: 15)).foregroundStyle(.tertiary)
                                    .padding(.top, ComposerTextView.inset).allowsHitTesting(false)
                            }
                            ComposerField(text: $draft.text, focused: $focused, lines: 3...9, font: .systemFont(ofSize: 15),
                                          label: "First message", caret: { if mentions.caret != $0 { mentions.caret = $0 } }) { k in
                                if mentions.key(k, mentionChoices, &draft.text) { return true }
                                guard k == .enter || k == .commandEnter else { return false }
                                submit()
                                return true
                            }
                            .onChange(of: draft.text) { _, text in mentions.changed(text) }
                        }
                        if compact {
                            HStack { agentPicker; Spacer(); attachButton; sendButton }
                            HStack { options }
                        } else {
                            HStack(spacing: 6) {
                                attachButton
                                agentPicker
                                options
                                Spacer(minLength: 0)
                                sendButton
                            }
                        }
                    }
                    .padding(15)
                    .background(RoundedRectangle(cornerRadius: 19, style: .continuous).fill(Color(ns: Theme.tile))
                        .shadow(color: .black.opacity(0.07), radius: 12, y: 4).onTapGesture { focused = true })
                    .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .strokeBorder(focused ? Color.accentColor.opacity(0.42) : Color.primary.opacity(0.11)))
                    location
                }
                .frame(maxWidth: 650).padding(.horizontal, compact ? 12 : 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .modifier(ComposerAttachments(model: model, chat: draft.id, focused: $focused, attach: attach))
        .task(id: model.harnessFocusToken) {
            guard model.boardID == boardID, model.board.currentMode == .harness else { return }
            model.ensureHarness()
            if let id = model.harness.firstDraft?.agentID { draft.choose(id) }
            // The host window can still be switching workspaces in onAppear.
            await Task.yield()
            guard !Task.isCancelled, model.settingsSection == nil else { return }
            if !focused { focused = true }
        }
        .onChange(of: draft) { _, value in
            // Keep explicit model and permission choices with their provider,
            // even if a workspace default changes before the message is sent.
            if value.agentID == nil, !value.overrides.isEmpty {
                draft.agentID = agent?.id ?? model.addAgent(engine: kind)
                return
            }
            model.store.update(boardID) { b in
                if b.harness?.selectedSessionID == nil { b.harness?.firstDraft = value }
            }
        }
    }

    private var location: some View {
        HStack(spacing: 10) {
            Label(model.board.root.map { ($0 as NSString).lastPathComponent } ?? "Scratch folder", systemImage: "folder")
                .lineLimit(1).truncationMode(.middle)
                .help(model.board.root ?? "A private folder for this agent")
            if model.board.root != nil {
                Divider().frame(height: 13)
                Menu {
                    Button("Workspace folder") { draft.worktree = false }
                    Button("New worktree") { draft.worktree = true }
                } label: {
                    Label(worktree ? "New worktree" : "Local", systemImage: "arrow.triangle.branch")
                }.menuStyle(.borderlessButton).fixedSize().help("Where this chat will work")
            }
        }.font(.system(size: 12)).foregroundStyle(.secondary)
    }

    private var attachButton: some View {
        Button { Attachments.chooseFiles(chat: draft.id, attach: attach) } label: {
            Image(systemName: "paperclip").font(.system(size: 15)).frame(width: 27, height: 28)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help("Attach files or images").accessibilityLabel("Attach files")
    }

    private var sendButton: some View {
        Button(action: submit) {
            Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white).frame(width: 30, height: 30)
                .background(Circle().fill(draft.isEmpty || missing ? Color.secondary.opacity(0.45) : Color.accentColor))
        }.buttonStyle(.plain).disabled(draft.isEmpty || missing)
            .accessibilityLabel("Send first message").help("Send with Return")
    }

    private var otherProviders: [EngineKind] {
        EngineKind.allCases.filter { kind in
            !model.harness.agents.contains { $0.engine == kind && $0.local == nil }
        }
    }

    private var agentPicker: some View {
        PickerPill {
            (agent?.local == nil ? PickerIcon.engine(kind) : .ollama).image(size: 15)
            Text(name).lineLimit(1).fontWeight(.medium).foregroundStyle(.primary)
        } content: { close in
            VStack(alignment: .leading, spacing: 3) {
                Text("Choose agent").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(6)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.harness.agents) { a in
                            Button {
                                draft.choose(a.id)
                                close()
                                focused = true
                            } label: {
                                HStack(spacing: 9) {
                                    (a.local == nil ? PickerIcon.engine(a.engine) : .ollama).image(size: 17)
                                    Text(a.name).lineLimit(1)
                                    Spacer()
                                    if agent?.id == a.id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                                }.padding(7).contentShape(Rectangle()).background(HoverFill())
                            }.buttonStyle(.plain)
                        }
                        ForEach(otherProviders) { k in
                            Button {
                                draft.choose(model.addAgent(engine: k))
                                close()
                                focused = true
                            } label: {
                                HStack(spacing: 9) {
                                    PickerIcon.engine(k).image(size: 17)
                                    Text(k.label)
                                    Spacer()
                                    Image(systemName: "plus").foregroundStyle(.secondary)
                                }.padding(7).contentShape(Rectangle()).background(HoverFill())
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: min(280, CGFloat(model.harness.agents.count + otherProviders.count) * 34))
            }.padding(8).frame(width: 230)
        }.accessibilityLabel("Agent \(name)")
    }

    @ViewBuilder private var options: some View {
        let workspace = model.board.options.loadout(kind, common: model.harness.defaults)
        let modelID = draft.overrides.model ?? agent?.model ?? agent?.loadout?.model ?? workspace.model ?? Prefs.shared.chatModels[kind.rawValue]
        let effort = draft.overrides.effort ?? agent?.effort ?? agent?.loadout?.effort ?? workspace.effort ?? Prefs.shared.chatEfforts[kind.rawValue]
        let current = engine.models.first { $0.id == modelID || (modelID == nil && $0.isDefault) }
        let strength = engine.efforts(for: current?.id ?? modelID).first { $0.id == (effort ?? current?.defaultEffort) }
        let mode = draft.overrides.permissionMode ?? agent?.permissionMode ?? agent?.loadout?.permissionMode ?? workspace.permissionMode ?? engine.permissionModes.first?.id ?? "default"
        if let local = agent?.local {
            Text(local.displayName).font(.callout).lineLimit(1)
        } else if !missing {
            PickerPill {
                Text(current?.label ?? modelID ?? "Default model").lineLimit(1).foregroundStyle(.primary)
                if let strength { Text(strength.label).lineLimit(1) }
            } content: { close in
                ModelPicker(engine: engine, model: modelID, effort: effort, resolved: nil, busy: false,
                            setModel: { draft.overrides.model = $0 }, setEffort: { draft.overrides.effort = $0 },
                            speed: draft.overrides.speed ?? agent?.loadout?.speed ?? workspace.speed,
                            setSpeed: { draft.overrides.speed = $0 }, close: close)
            }
        }
        if !missing {
            PickerPill {
                Image(systemName: "lock.shield").font(.system(size: 10))
                Text(engine.permissionModes.first { $0.id == mode }?.label ?? mode).lineLimit(1)
            } content: { close in
                PermissionPicker(engine: engine, mode: mode, set: { draft.overrides.permissionMode = $0 }, close: close)
            }.accessibilityLabel("Permissions")
        }
    }
}
