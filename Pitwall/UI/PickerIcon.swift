import SwiftUI

/// Shared by the Harness model pickers and Code's dispatch controls.
enum PickerIcon {
    case symbol(String)
    case logo(Image)

    static let ollama = Self.logo(Image(.providerOllama).renderingMode(.template))

    static func engine(_ kind: EngineKind) -> Self {
        switch kind {
        case .claude: .logo(Image(.providerClaude).renderingMode(.original))
        case .codex: .logo(Image(.providerOpenai).renderingMode(.template))
        }
    }

    static func agent(_ kind: AgentKind) -> Self {
        switch kind {
        case .claude: .engine(.claude)
        case .codex: .engine(.codex)
        case .shell: .symbol("terminal")
        }
    }

    @ViewBuilder
    func image(size: CGFloat) -> some View {
        switch self {
        case .symbol(let name):
            Image(systemName: name)
        case .logo(let image):
            image.resizable().scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(Color.primary)
                .accessibilityHidden(true)
        }
    }
}

/// Use the same marks as the model picker while keeping the live state visible.
struct SidebarAgentMark<Status: View>: View {
    let icon: PickerIcon?
    @ViewBuilder var status: () -> Status

    var body: some View {
        if let icon {
            icon.image(size: 16)
                .frame(width: 20, height: 20)
                .overlay(alignment: .bottomTrailing) {
                    status()
                        .frame(width: 12, height: 12)
                        .background(Color(ns: Theme.sidebarFill), in: Circle())
                        .offset(x: 4, y: 4)
                }
                .accessibilityHidden(true)
        } else {
            status().frame(width: 20, height: 20)
        }
    }
}

extension Subagent {
    /// In-engine tasks use the chat's provider. Wall agents have their own launch metadata.
    func sidebarProvider(for agent: HarnessAgent?) -> (name: String, icon: PickerIcon)? {
        guard !shell, let agent else { return nil }
        if let local = agent.local {
            return local.provider == "ollama" ? ("Ollama", .ollama) : nil
        }
        return (agent.engine.label, .engine(agent.engine))
    }
}
