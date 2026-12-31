import SwiftUI

/// Something a chat started that runs inside its engine: a subagent or a
/// background command.
struct SubagentRef: Hashable {
    let chat: String
    /// The tool call that started it.
    let id: String
}

extension HarnessSession {
    enum Delivery: Equatable { case sent, queued }

    func subagent(_ id: String) -> (call: ToolCall, sub: Subagent)? {
        guard case .tool(let call)? = item(id)?.kind, let sub = call.sub else { return nil }
        return (call, sub)
    }

    func stopSubagent(_ id: String) {
        guard let (_, sub) = subagent(id), sub.status == .running else { return }
        deliver(engine.stop(sub, session: self))
    }

    static func relayHeader(_ sub: Subagent) -> String {
        let ref = "“\(sub.description)”" + (sub.taskID.map { " (\($0))" } ?? "")
        if sub.status != .running && !sub.shell { return "About your subagent \(ref), which has finished: " }
        return sub.shell ? "About your background command \(ref): "
            : "For your subagent \(ref). Pass this on to it word for word now, then carry on:\n\n"
    }

    /// Subagents only hear from the agent that started them (Codex refuses
    /// anything else), so that agent passes the message on: within its running
    /// turn where the engine can, else when the turn ends.
    @discardableResult
    func messageSubagent(_ id: String, _ text: String, files: [URL] = []) -> Delivery? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || !files.isEmpty, let (_, sub) = subagent(id) else { return nil }
        let message = Attachments.compose(Self.relayHeader(sub) + t, files)
        if engine.turnRunning, let lines = engine.steer(message, session: self) {
            deliver(lines)
            return .sent
        }
        let before = queued.count
        send(message)
        return queued.count > before ? .queued : .sent
    }
}

/// Follows a background command's output file, or the file the command sends
/// its output to when its own stays empty (`… > run.log 2>&1`).
final class OutputTail: ObservableObject {
    @Published private(set) var text = ""
    /// Where the text comes from, when it isn't the command's own output.
    @Published private(set) var redirected: String?
    @Published private(set) var changedAt: Date?
    private static let limit: UInt64 = 64 * 1024

    func follow(_ own: String?, command: String, cwd: String?, since: Date) async {
        let other = Self.redirect(in: command, cwd: cwd)
        let read = await Task.detached { () -> (String, String?, Date?) in
            if let own, let r = Self.tail(own), !r.text.isEmpty { return (r.text, nil, r.changed) }
            // An older file of that name isn't this run's.
            if let other, let r = Self.tail(other), r.changed >= since.addingTimeInterval(-2) { return (r.text, other, r.changed) }
            return ("", nil, nil)
        }.value
        if text != read.0 { text = read.0 }
        if redirected != read.1 { redirected = read.1 }
        if changedAt != read.2 { changedAt = read.2 }
    }

    static func tail(_ path: String) -> (text: String, changed: Date)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path), a[.type] as? FileAttributeType == .typeRegular,
              let changed = a[.modificationDate] as? Date, let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > limit ? size - limit : 0)
        var s = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        // Starting partway: drop the cut line.
        if size > limit, let nl = s.firstIndex(of: "\n") { s = "[… earlier output not shown]" + s[nl...] }
        return (ShellBlock.clean(s), changed)
    }

    /// The last file a command's output is redirected to, if its path is plain.
    static func redirect(in command: String, cwd: String?) -> String? {
        let re = try! NSRegularExpression(pattern: #"(?:^|[\s1&])>>?\s*(["']?)([^\s"'&;|<>()]+)\1"#)
        let ns = command as NSString
        guard let m = re.matches(in: command, range: NSRange(location: 0, length: ns.length)).last else { return nil }
        let p = (ns.substring(with: m.range(at: 2)) as NSString).expandingTildeInPath
        guard !p.contains("$"), !p.hasPrefix("/dev/") else { return nil }
        return p.hasPrefix("/") ? p : cwd.map { ($0 as NSString).appendingPathComponent(p) }
    }
}

/// A message to a subagent that isn't sent yet; it outlives the pane.
final class ToolDraft: ObservableObject {
    @Published var text = ""
    @Published var files: [URL] = []
    var isEmpty: Bool { files.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

extension AppModel {
    func toolDraft(_ ref: SubagentRef) -> ToolDraft {
        if let d = toolDrafts[ref] { return d }
        let d = ToolDraft()
        toolDrafts[ref] = d
        return d
    }
}

/// A subagent or background command, open beside its chat: everything it
/// did so far, live, with Stop and a message box.
struct SubagentPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    let id: String
    let width: CGFloat
    let place: ChatPlace
    @StateObject private var output = OutputTail()
    @ObservedObject private var draft: ToolDraft
    @StateObject private var mentions = MentionPicker()
    @StateObject private var voice = VoiceDraft()
    @State private var sent: String?
    /// It finished with a message half written: the message would now go to
    /// the agent that started it, so sending asks once more.
    @State private var redirected = false
    @State private var confirming = false
    @State private var atBottom = true
    @State private var focused = false

    init(model: AppModel, session: HarnessSession, id: String, width: CGFloat, place: ChatPlace) {
        self.model = model
        self.session = session
        self.id = id
        self.width = width
        self.place = place
        draft = model.toolDraft(SubagentRef(chat: session.id, id: id))
    }

    private var inset: CGFloat { width < 450 ? 12 : 28 }

    private func takeFocus() {
        guard model.activeSide == .side, !place.covered, model.settingsSection == nil, model.board.currentMode == .harness else { return }
        focused = true
    }

    var body: some View {
        if let (call, sub) = session.subagent(id) {
            VStack(spacing: 0) {
                header(sub)
                Divider().opacity(0.5)
                transcript(call, sub).transcriptLinks(session)
                composer(sub)
            }
            .task(id: "\(sub.outputFile ?? "")\(sub.status)") {
                guard sub.shell else { return }
                repeat {
                    await output.follow(sub.outputFile, command: call.summary, cwd: session.record?.cwd, since: sub.startedAt)
                    try? await Task.sleep(for: .seconds(1))
                } while !Task.isCancelled && sub.status == .running
            }
            .environment(\.answerKeys, model.takesAnswerKeys(place))
            .onAppear(perform: takeFocus)
            .onChange(of: model.harnessFocusToken) { _, _ in takeFocus() }
            .onChange(of: focused) { _, on in if on && !place.covered { model.focusedSide = .side } }
            .modifier(ComposerAttachments(model: model, chat: session.id, focused: $focused, attach: attach))
            .modifier(AnnotatesImages(chat: session.id, attach: attach))
            .onDisappear { voice.stop(cancel: true) }
            .onChange(of: sub.status) { old, now in
                if old == .running, now != .running, !sub.shell, !draft.isEmpty { redirected = true }
            }
            .onExitCommand { _ = model.escapeSide() }
        } else if session.loaded {
            VStack(spacing: 10) {
                Text("This agent isn’t in the chat anymore.").foregroundStyle(.secondary)
                Button("Close") { model.closeSide() }.buttonStyle(.action(.secondary))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ChatLoadingView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var agentName: String { session.agent?.name ?? session.engine.kind.label }

    private func title(_ sub: Subagent) -> String {
        sub.description.isEmpty ? (sub.shell ? "Background command" : "Subagent") : sub.description
    }

    private func header(_ sub: Subagent) -> some View {
        let running = sub.status == .running
        return HStack(spacing: 12) {
            Group {
                if let p = sub.sidebarProvider(for: session.agent) { p.icon.image(size: 20) }
                else { Image(systemName: sub.shell ? "terminal" : "arrow.triangle.branch").font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary) }
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(sub)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                owner(sub).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Circle().fill(Color(ns: Theme.color(for: Self.state(sub)))).frame(width: 7, height: 7)
                switch sub.status {
                case .running: ElapsedText(since: sub.startedAt)
                case .completed: Text("Done in " + ElapsedText.format((sub.endedAt ?? sub.startedAt).timeIntervalSince(sub.startedAt)))
                case .failed: Text("Failed")
                case .stopped: Text("Stopped")
                }
            }
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            .padding(.horizontal, 10).frame(height: 24)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            if width >= 480, let n = sub.tokens { Text(ActivityBar.tokens(n)).font(.system(size: 12)).monospacedDigit().foregroundStyle(.tertiary) }
            if running {
                Button("Stop") { session.stopSubagent(id) }.buttonStyle(.action(.secondary))
                    .keyboardShortcut(model.activeSide == .side ? KeyboardShortcut(".", modifiers: .command) : nil)
                    .help("Stop this \(sub.shell ? "command" : "subagent") (⌘.). The chat carries on.")
            }
            SideButtons(model: model, narrow: place.narrow)
        }
        .padding(.leading, 16).padding(.trailing, 10)
        .frame(height: 56)
    }

    /// Whose it is. One started by a chat that isn't on the left links there.
    @ViewBuilder private func owner(_ sub: Subagent) -> some View {
        let what = sub.shell ? "Background command" : "Subagent"
        if session.id == model.harness.selectedSessionID {
            Text("\(what) of \(agentName)")
        } else {
            Button { model.revealChat(session.id) } label: {
                Text("\(what) of \(session.record?.displayTitle ?? "another chat")").underline()
            }
            .buttonStyle(.plain).help("Open that chat")
        }
    }

    static func state(_ sub: Subagent) -> AgentState {
        switch sub.status {
        case .running: .working
        case .completed: .done
        case .failed: .error
        case .stopped: .idle
        }
    }

    private func transcript(_ call: ToolCall, _ sub: Subagent) -> some View {
        let steps = session.children(of: id)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if sub.shell {
                        TaskCard(title: "Command", text: call.summary, code: true)
                        shellOutput(sub)
                    } else {
                        if let p = call.prompt { TaskCard(title: "Task", text: p) }
                        ForEach(steps) { ChatItemView(item: $0, session: session).id($0.id) }
                        if sub.status == .running {
                            ShimmerText(text: sub.doing ?? (steps.isEmpty ? "Starting" : "Thinking"), size: 13).lineLimit(1)
                        } else if steps.isEmpty {
                            Text("It took no steps.").font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                    }
                    Color.clear.frame(height: 8).id("bottom")
                }
                .padding(.horizontal, inset).padding(.vertical, 20)
                .frame(maxWidth: 820).frame(maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)
            .modifier(StickToBottom(stuck: $atBottom) { proxy.scrollTo("bottom", anchor: .bottom) })
            .onChange(of: steps.count) { _, _ in if atBottom { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: output.text) { _, _ in if atBottom { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    @ViewBuilder private func shellOutput(_ sub: Subagent) -> some View {
        if let from = output.redirected {
            Text("Output from \((from as NSString).abbreviatingWithTildeInPath)")
                .font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if output.text.isEmpty {
            Text(sub.status == .running ? "No output yet" : "It printed nothing.").font(.system(size: 13)).foregroundStyle(.secondary)
        } else {
            Text(output.text).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.primary.opacity(0.85))
                .textSelection(.enabled)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(ns: Theme.terminalBG)))
        }
        // A command waiting for input or stuck looks just like a busy one otherwise.
        if sub.status == .running {
            TimelineView(.periodic(from: .now, by: 5)) { ctx in
                let quiet = ctx.date.timeIntervalSince(output.changedAt ?? sub.startedAt)
                if quiet > 60 {
                    Label("Nothing new for \(Int(quiet / 60))m", systemImage: "clock")
                        .font(.system(size: 12)).foregroundStyle(Color(ns: Theme.amberText))
                }
            }
        }
    }

    /// The main chat's composer, without what only a chat has (its model, permissions and folder).
    private func composer(_ sub: Subagent) -> some View {
        let hint = sub.shell ? "Ask \(agentName) about this command…"
            : sub.status == .running ? "Message this subagent through \(agentName)…" : "Ask \(agentName) about this run…"
        return VStack(alignment: .leading, spacing: 6) {
            if confirming {
                Text("It finished before you sent this. Send again to ask \(agentName) instead.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(ns: Theme.amberText)).padding(.leading, 14)
            } else if let sent { Text(sent).font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.leading, 14).transition(.opacity) }
            VStack(alignment: .leading, spacing: 8) {
                if !draft.files.isEmpty {
                    AttachmentStrip(files: draft.files.map(\.path), removable: { i in
                        withAnimation(Motion.when(.snappy)) { _ = draft.files.remove(at: i) }
                    }, thumb: 56, chat: session.id, annotated: { source, copy in
                        if let i = draft.files.firstIndex(of: source) { draft.files[i] = copy }
                        focused = true
                    })
                    .padding(.top, 4)
                }
                if !mentionChoices.isEmpty {
                    MentionMenu(choices: mentionChoices, selected: min(mentions.index, mentionChoices.count - 1)) { mentions.pick($0, &draft.text); focused = true }
                        .task(id: session.record?.cwd) { await mentions.loadFiles(session.record?.cwd) }
                }
                if let issue = voice.issue { Text(issue).foregroundStyle(.secondary).font(.caption) }
                ZStack(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text(hint).font(.system(size: 14)).foregroundStyle(.tertiary).lineLimit(1)
                            .padding(.top, ComposerTextView.inset).allowsHitTesting(false)
                    }
                    ComposerField(text: $draft.text, focused: $focused, label: hint,
                                  caret: { if mentions.caret != $0 { mentions.caret = $0 } }, onKey: key)
                        .onChange(of: draft.text) { _, text in mentions.changed(text) }
                }
                HStack(spacing: 8) {
                    Button(action: { Attachments.chooseFiles(chat: session.id, attach: attach) }) { ComposerIcon(symbol: "paperclip") }
                        .buttonStyle(.plain).help("Attach files, images or videos (or paste or drop them)")
                        .accessibilityLabel("Attach")
                        .padding(.leading, -6)   // the icon lines up with the text above, not its click area
                    Spacer(minLength: 0)
                    Button {
                        if voice.active { voice.stop() } else { dictate() }
                    } label: {
                        ComposerIcon(symbol: voice.active ? "stop.circle.fill" : "mic", color: voice.active ? .red : .secondary)
                    }
                    .buttonStyle(.plain).help("Dictate on this Mac  Hold ⌥Space")
                    .accessibilityLabel(voice.active ? "Stop dictating" : "Dictate")
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(draft.isEmpty ? Color.secondary.opacity(0.4) : Color(ns: Theme.blue)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).disabled(draft.isEmpty).help("Send (⏎)").accessibilityLabel("Send")
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(ns: Theme.tile)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(focused ? Color(ns: Theme.blue).opacity(0.7) : Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
        }
        .padding(.horizontal, inset).padding(.bottom, 18).padding(.top, 6)
        .frame(maxWidth: 876).frame(maxWidth: .infinity)
        .animation(Motion.when(Motion.ease(0.18)), value: sent)
    }

    private var mentionChoices: [MentionChoice] {
        focused ? mentions.choices(draft.text, board: model.board, excluding: session.id) : []
    }

    private func attach(_ urls: [URL]) {
        let new = urls.filter { !draft.files.contains($0) }
        guard !new.isEmpty else { return }
        withAnimation(Motion.when(.snappy)) { draft.files += new }
        focused = true
    }

    private func dictate() {
        let before = draft.text
        voice.start { draft.text = before + (before.isEmpty ? "" : " ") + $0 }
    }

    private func key(_ k: ComposerKey) -> Bool {
        if mentions.key(k, mentionChoices, &draft.text) { return true }
        switch k {
        case .enter, .commandEnter: send()
        case .escape: return model.escapeSide()
        case .dictate: dictate()
        case .dictateEnd:
            guard voice.active else { return false }
            voice.stop()
        case .tab, .up, .down: return false
        }
        return true
    }

    private func send() {
        voice.stop(cancel: true)
        if redirected, !draft.isEmpty { redirected = false; confirming = true; return }
        confirming = false
        guard let how = session.messageSubagent(id, draft.text, files: draft.files) else { return }
        draft.text = ""
        draft.files = []
        atBottom = true
        sent = switch how {
        case .sent: "Sent through \(agentName)."
        case .queued: "\(agentName) passes this on when its turn ends."
        }
    }
}

/// What a subagent was asked to do, or the command that runs; long ones fold.
private struct TaskCard: View {
    let title: String
    let text: String
    var code = false
    @State private var open = false
    var body: some View {
        let long = text.count > 400 || text.split(separator: "\n").count > 5
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Text(text).font(.system(size: code ? 12 : 13, design: code ? .monospaced : .default)).textSelection(.enabled).lineLimit(open || !long ? nil : 5)
            if long { Button(open ? "Show less" : "Show all") { open.toggle() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.blue)) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(ns: Theme.blue).opacity(0.1)))
    }
}
