import SwiftUI

/// Sign in to AWS from a chat: under an agent's aws_sign_in call, and under a
/// reply that tells you to run `aws sso login` yourself. The second needs no
/// tool, so it also works in chats whose agent started before it existed.
/// Signing in tells the agent to carry on.
struct AWSCard: View {
    /// An agent's request, by attempt id…
    var attemptID: String?
    /// …or what the reply suggested signing in to.
    var targets: [AWSSignIn.Target] = []
    let chat: String
    @ObservedObject private var aws = AWSSignIn.shared
    @State private var problem: String?

    /// The attempt an aws_sign_in call started (its result names it), while Pitwall knows it.
    static func attemptID(_ call: ToolCall) -> String? {
        guard call.name == "mcp__pitwall__aws_sign_in", call.status == .done, let r = call.result,
              let m = r.range(of: "aws-[0-9a-f]{8}", options: .regularExpression) else { return nil }
        let id = String(r[m])
        return AWSSignIn.shared.find(id) == nil ? nil : id
    }

    /// Sign-ins the chat's latest reply asks for; none once anything follows it.
    static func suggested(_ item: ChatItem, in session: HarnessSession) -> [AWSSignIn.Target] {
        guard case .assistant(let text) = item.kind, text.contains("aws sso login") else { return [] }
        let latest = session.items.last { i in
            switch i.kind {
            case .assistant, .user, .tool: return true
            default: return false
            }
        }
        guard latest?.id == item.id else { return [] }
        return AWSSignIn.suggested(in: text, targets: AWSSignIn.shared.targets)
    }

    private var attempt: AWSSignIn.Attempt? {
        if let attemptID { return aws.find(attemptID) }
        let known = targets.compactMap { aws.attempts[$0.name] }
        // Someone else's finished sign-in says nothing about this reply.
        return known.first(where: \.isOpen) ?? known.first { $0.status == .failed && $0.wake.contains(chat) }
    }

    var body: some View {
        let a = attempt
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: a?.status == .done ? "checkmark.circle.fill" : "key.fill").font(.system(size: 11))
                    .foregroundStyle(Color(ns: a?.status == .done ? Theme.color(for: .done) : Theme.blue))
                Text(title(a)).font(.system(size: 12, weight: .semibold))
                if a?.status == .starting { ProgressView().controlSize(.mini) }
                Spacer(minLength: 0)
                if let a, a.status == .starting { Button("Cancel") { aws.cancel(a.id) }.buttonStyle(.action(.secondary)) }
            }
            if let a, a.status == .waiting { waiting(a) }
            if let e = problem ?? (a?.status == .failed ? a?.error : nil) {
                Text(e).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.red)).fixedSize(horizontal: false, vertical: true)
            }
            if a == nil || a?.status == .failed { start(a) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(ns: Theme.blue).opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(ns: Theme.blue).opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title(a))
    }

    private func title(_ a: AWSSignIn.Attempt?) -> String {
        guard let a else { return targets.count == 1 ? "Sign in to AWS · \(targets[0].name)" : "Sign in to AWS" }
        return (a.status == .done ? "Signed in to AWS · " : "Sign in to AWS · ") + a.target.name
    }

    private func start(_ a: AWSSignIn.Attempt?) -> some View {
        HStack(spacing: 6) {
            Text("The agent carries on once you've signed in.").font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            ForEach(a.map { [$0.target] } ?? targets, id: \.name) { t in
                Button(a != nil ? "Try again" : targets.count == 1 ? "Sign in" : t.name) { problem = aws.signInHere(t.name, chat: chat) }
                    .buttonStyle(.action(.primary))
            }
        }
    }

    private func waiting(_ a: AWSSignIn.Attempt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(a.code ?? "").font(.system(size: 22, weight: .semibold, design: .monospaced)).textSelection(.enabled)
            Text("Enter this code if the page asks for it, and approve only if it matches." + (a.target.portal == nil ? "" : " If your login (Google, for example) loses the code, log in to AWS first, then open the page again."))
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button("Cancel") { aws.cancel(a.id) }.buttonStyle(.action(.destructive))
                if let p = a.target.portal {
                    Button("Log in first") { AWSSignIn.open(p) }.buttonStyle(.action(.secondary))
                }
                Button("Open sign-in page") { problem = aws.signInHere(a.target.name, chat: chat) }.buttonStyle(.action(.primary))
            }
        }
    }
}
