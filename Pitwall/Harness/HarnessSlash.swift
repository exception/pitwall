import Foundation

// `/` in a Harness chat's composer: Pitwall's own commands (done here, never
// sent), and for Claude the skills and commands its engine loads (sent as typed;
// Claude Code runs them).

enum HarnessSlash {
    static let new = "new", clear = "clear", fork = "fork", model = "model", effort = "effort", archive = "archive"

    /// What `/` offers in this chat.
    static func commands(for s: HarnessSession, loaded: [SlashCommand]) -> [SlashCommand] {
        let e = s.engine
        var out: [SlashCommand] = [
            .init(name: new, description: "Start a new chat with this agent", source: .app),
            .init(name: clear, description: "Start fresh: a new chat with this agent (this one stays)", source: .app),
            .init(name: fork, description: "Copy this conversation into a new chat", source: .app),
            .init(name: model, description: "Switch model: " + e.models.filter { !$0.isOlder }.map(\.id).joined(separator: ", "),
                  argumentHint: "<name>", source: .app),
            .init(name: effort, description: "Set reasoning: " + e.efforts(for: s.chosenModel).map(\.id).joined(separator: ", "),
                  argumentHint: "<level>", source: .app),
            .init(name: "workflow", description: "Open a saved team or create a workflow", source: .app),
            .init(name: archive, description: "Put this chat away (it keeps everything)", source: .app),
        ]
        guard e.kind == .claude else { return out }
        out.append(.init(name: "compact", description: "Summarize the conversation so far to free context", argumentHint: "[focus]", source: .builtIn))
        // Skills turned off in the chat's loadout aren't loaded, so don't offer them.
        let off = Set(s.skillsOff(in: loaded.filter { $0.source != .builtIn }.map { SkillInfo(name: $0.name, description: $0.description, source: $0.source.label) }))
        out += loaded.filter { !off.contains($0.name) && !out.map(\.name).contains($0.name) }
        return out
    }

    /// What a Pitwall command does, for typed text like "/model opus".
    enum Action: Equatable {
        case newChat, fork, archive, workflow(String)
        case setModel(String), setEffort(String)
        /// Known command, bad argument: say why.
        case invalid(String)
    }

    /// nil = not one of Pitwall's commands (send it to the agent).
    static func action(_ text: String, engine: ChatEngine, model chosen: String?) -> Action? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("/") else { return nil }
        let parts = t.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
        guard let name = parts.first?.lowercased() else { return nil }
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces).lowercased() : ""
        switch name {
        case new, clear: return .newChat
        case fork: return .fork
        case archive: return .archive
        case "workflow": return .workflow(arg)
        case model:
            guard !arg.isEmpty else { return .invalid("Which model? " + engine.models.map(\.id).joined(separator: ", ")) }
            if let m = engine.models.first(where: { $0.id.lowercased() == arg || $0.label.lowercased() == arg })
                ?? engine.models.first(where: { $0.id.lowercased().hasPrefix(arg) || $0.label.lowercased().hasPrefix(arg) }) {
                return .setModel(m.id)
            }
            return .invalid("No model “\(arg)”. Try " + engine.models.map(\.id).joined(separator: ", "))
        case effort:
            let levels = engine.efforts(for: chosen)
            let norm = arg.replacingOccurrences(of: " ", with: "")
            if let l = levels.first(where: { $0.id.lowercased() == norm || $0.label.lowercased().replacingOccurrences(of: " ", with: "") == norm }) {
                return .setEffort(l.id)
            }
            return .invalid((arg.isEmpty ? "Which level? " : "No level “\(arg)”. Try ") + levels.map(\.id).joined(separator: ", "))
        default: return nil
        }
    }
}
