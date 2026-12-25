import SwiftUI

/// Something a chat started that runs inside its engine: a subagent or a
/// background command.
struct SubagentRef: Equatable {
    let chat: String
    /// The tool call that started it.
    let id: String
}

extension AppModel {
    func showSubagent(_ id: String, in chat: String) {
        if harness.selectedSessionID != chat { selectSession(chat) }
        openSubagent = SubagentRef(chat: chat, id: id)
    }

    /// Back to the chat, at the call that started it.
    func closeSubagent() {
        guard let ref = openSubagent else { return }
        openSubagent = nil
        HarnessSessions.shared.existing(ref.chat)?.revealTool = ref.id
    }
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
        return sub.shell ? "About your background command \(ref): "
            : "For your subagent \(ref). Pass this on to it word for word now, then carry on:\n\n"
    }

    /// Subagents only hear from the agent that started them (Codex refuses
    /// anything else), so that agent passes the message on: within its running
    /// turn where the engine can, else when the turn ends.
    @discardableResult
    func messageSubagent(_ id: String, _ text: String) -> Delivery? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let (_, sub) = subagent(id) else { return nil }
        let message = Self.relayHeader(sub) + t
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

/// A subagent or background command, open in place of its chat: everything it
/// did so far, live, with Stop and a message box.
struct SubagentPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    let id: String
    @StateObject private var output = OutputTail()
    @State private var draft = ""
    @State private var sent: String?
    @State private var atBottom = true
    @FocusState private var focused: Bool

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
            .onAppear { focused = true }
        } else {
            VStack(spacing: 10) {
                Text("This agent isn’t in the chat anymore.").foregroundStyle(.secondary)
                Button("Back to the chat") { model.closeSubagent() }.buttonStyle(.action(.secondary))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var agentName: String { session.agent?.name ?? session.engine.kind.label }

    private func title(_ sub: Subagent) -> String {
        sub.description.isEmpty ? (sub.shell ? "Background command" : "Subagent") : sub.description
    }

    private func header(_ sub: Subagent) -> some View {
        let running = sub.status == .running
        return HStack(spacing: 12) {
            Button { model.closeSubagent() } label: {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Back to \(session.record?.displayTitle ?? "the chat")").accessibilityLabel("Back to the chat")
            Group {
                if let p = sub.sidebarProvider(for: session.agent) { p.icon.image(size: 20) }
                else { Image(systemName: sub.shell ? "terminal" : "arrow.triangle.branch").font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary) }
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(sub)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text("\(sub.shell ? "Background command" : "Subagent") of \(session.record?.displayTitle ?? "this chat")")
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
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
            if let n = sub.tokens { Text(ActivityBar.tokens(n)).font(.system(size: 12)).monospacedDigit().foregroundStyle(.tertiary) }
            if running {
                Button("Stop") { session.stopSubagent(id) }.buttonStyle(.action(.secondary))
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop this \(sub.shell ? "command" : "subagent") (⌘.). The chat carries on.")
            }
        }
        .padding(.leading, 12).padding(.trailing, 16)
        .frame(height: 56)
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
                .padding(.horizontal, 28).padding(.vertical, 20)
                .frame(maxWidth: 820).frame(maxWidth: .infinity)
            }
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

    private func composer(_ sub: Subagent) -> some View {
        let hint = sub.shell ? "Ask \(agentName) about this command" : "Message this subagent through \(agentName)"
        return VStack(alignment: .leading, spacing: 6) {
            if let sent { Text(sent).font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.leading, 4).transition(.opacity) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(hint, text: $draft, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...8).focused($focused)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 26, height: 26).background(Circle().fill(Color(ns: Theme.blue)))
                }
                .buttonStyle(.plain).accessibilityLabel("Send")
                .disabled(empty).opacity(empty ? 0.35 : 1)
            }
            .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        }
        .padding(.horizontal, 28).padding(.bottom, 16).padding(.top, 6)
        .frame(maxWidth: 820).frame(maxWidth: .infinity)
        .animation(Motion.when(Motion.ease(0.18)), value: sent)
    }

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard let how = session.messageSubagent(id, draft) else { return }
        draft = ""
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
