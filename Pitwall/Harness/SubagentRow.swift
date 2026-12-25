import SwiftUI

/// A subagent the agent started: what it's for, what it's doing now, and
/// (opened) every step it took. Opens itself when a step needs your OK.
struct SubagentRow: View {
    @Environment(\.chatDirectory) private var directory
    let id: String
    let call: ToolCall
    @ObservedObject var session: HarnessSession
    @State private var open = false

    private var sub: Subagent { call.sub ?? Subagent(kind: "agent", description: call.summary) }
    private var running: Bool { sub.status == .running }

    var body: some View {
        // Once per update: a chat can hold hundreds of these, and all of them
        // update with every streamed token.
        let steps = session.children(of: id)
        let needsYou = session.needsAnswer(under: id)
        let expanded = open || needsYou
        VStack(alignment: .leading, spacing: 0) {
            Button {
                // Nothing to unfold (a command, or no steps yet): open it instead.
                if steps.isEmpty { AppModel.current?.showSubagent(id, in: session.id) }
                else { withAnimation(Motion.when(Motion.ease(0.26))) { open.toggle() } }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    glyph.padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(sub.description.isEmpty ? (sub.shell ? "Background command" : "Subagent") : sub.description)
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            Text(sub.shell ? "background" : sub.kind).font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.07)))
                                .foregroundStyle(.secondary)
                        }
                        status(steps, needsYou: needsYou)
                    }
                    Spacer(minLength: 8)
                    trailing
                    if steps.isEmpty {
                        Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary).padding(.top, 4)
                    } else {
                        Chevron(open: expanded).foregroundStyle(.tertiary).padding(.top, 4)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { Button("Open") { AppModel.current?.showSubagent(id, in: session.id) } }
            .accessibilityLabel("\(sub.shell ? "Background command" : "Subagent"): \(sub.description). \(statusWords)")
            if expanded && !steps.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(steps) { step in stepView(step) }
                    Button("Open") { AppModel.current?.showSubagent(id, in: session.id) }.buttonStyle(.action(.secondary))
                        .help("Everything it did, with a message box")
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1.5)
                }
                .padding(.leading, 9).padding(.top, 10)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.035)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color(ns: needsYou ? Theme.amber : Theme.blue).opacity(needsYou ? 0.5 : running ? 0.25 : 0)))
        .needsHalo(needsYou)
        .animation(Motion.when(Motion.ease(0.22)), value: needsYou)
    }

    private var glyph: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(ns: sub.status == .failed ? Theme.red : Theme.blue).opacity(0.16))
                .frame(width: 22, height: 22)
            Image(systemName: sub.status == .failed ? "exclamationmark" : sub.status == .completed ? "checkmark" : sub.shell ? "terminal" : "arrow.triangle.branch")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color(ns: sub.status == .failed ? Theme.red : Theme.blue))
        }
    }

    @ViewBuilder private func status(_ steps: [ChatItem], needsYou: Bool) -> some View {
        if needsYou {
            Text("A step needs your OK").font(.system(size: 12, weight: .medium)).foregroundStyle(Color(ns: Theme.amberText))
        } else if running {
            ShimmerText(text: sub.doing ?? (sub.shell ? "Running in the background" : "Starting…"))
        } else {
            let tools = steps.filter { if case .tool = $0.kind { return true }; return false }.count
            Text(statusWords + (tools > 0 ? " · \(tools) step\(tools == 1 ? "" : "s")" : ""))
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private var statusWords: String {
        switch sub.status {
        case .running: return sub.doing ?? "Working"
        case .completed:
            if let end = sub.endedAt { return "Done in \(Int(end.timeIntervalSince(sub.startedAt).rounded()))s" }
            return "Done"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        }
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 8) {
            if let t = sub.tokens { Text("\(t >= 1000 ? String(format: "%.1fk", Double(t) / 1000) : "\(t)") tokens").font(.system(size: 11)).foregroundStyle(.tertiary).monospacedDigit() }
            if running { ElapsedText(since: sub.startedAt).font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary) }
        }
        .padding(.top, 3)
    }

    @ViewBuilder private func stepView(_ step: ChatItem) -> some View {
        switch step.kind {
        case .tool(let c):
            ToolRow(call: c, ask: session.ask(forTool: step.id), session: session)
        case .assistant(let t):
            Text(MessageText.render(t, directory: directory)).font(.system(size: 13)).foregroundStyle(.secondary)
                .lineLimit(12).textSelection(.enabled)
        default:
            EmptyView()
        }
    }
}
