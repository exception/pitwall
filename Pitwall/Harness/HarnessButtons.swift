import SwiftUI

/// Compact action buttons for approvals and questions: one filled primary,
/// a quiet secondary, and a plain destructive one that only colours on hover.
struct ActionButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }
    var kind: Kind
    /// A shortcut shown inside the button, e.g. "⌘⇧⏎".
    var hint: String? = nil

    func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(configuration: configuration, kind: kind, hint: hint)
    }

    private struct ActionButtonBody: View {
        let configuration: Configuration
        let kind: Kind
        let hint: String?
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            HStack(spacing: 6) {
                configuration.label
                if let hint {
                    Text(hint).font(.system(size: 10.5, weight: .medium)).opacity(0.6)
                }
            }
            .font(.system(size: 12.5, weight: kind == .primary ? .semibold : .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(kind == .secondary ? Color.primary.opacity(hover ? 0.16 : 0.1) : .clear))
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.when(.easeOut(duration: 0.12)), value: configuration.isPressed)
            .animation(Motion.when(.easeOut(duration: 0.12)), value: hover)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary: .white
            case .secondary: .primary
            case .destructive: hover ? Color(ns: Theme.red) : .secondary
            }
        }

        private var fill: Color {
            switch kind {
            case .primary: Color(ns: Theme.blue).opacity(configuration.isPressed ? 0.8 : hover ? 0.92 : 1)
            case .secondary: Color.primary.opacity(hover ? 0.1 : 0.06)
            case .destructive: Color(ns: Theme.red).opacity(hover ? 0.12 : 0)
            }
        }
    }
}

extension ButtonStyle where Self == ActionButtonStyle {
    static func action(_ kind: ActionButtonStyle.Kind, hint: String? = nil) -> ActionButtonStyle {
        ActionButtonStyle(kind: kind, hint: hint)
    }
}

/// Allow / Always allow / Deny for an open approval, right-aligned with the
/// primary last (where the eye ends and ⌘⇧⏎ lands).
struct ApprovalBar: View {
    let ask: PermissionAsk
    @ObservedObject var session: HarnessSession
    @Environment(\.answerKeys) private var keys

    var body: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            Button("Deny") { session.answer(ask.requestID, .deny) }
                .buttonStyle(.action(.destructive))
                .help("Don't run it; the agent is told you said no")
            if ask.canAlways {
                Button("Always allow") { session.answer(ask.requestID, .allowAlways) }
                    .buttonStyle(.action(.secondary))
                    .help("Allow this and anything like it for the rest of this chat")
            }
            Button("Allow") { session.answer(ask.requestID, .allow) }
                .buttonStyle(.action(.primary, hint: keys ? "⌘⇧⏎" : nil))
                .keyboardShortcut(keys ? KeyboardShortcut(.return, modifiers: [.command, .shift]) : nil)
                .help("Allow once")
        }
    }
}
