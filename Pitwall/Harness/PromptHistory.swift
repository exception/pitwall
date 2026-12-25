import Foundation

/// ↑ and ↓ in the composer: the chat's earlier prompts, as they'd be typed
/// again, like a shell's history. Only while the composer is empty or shows
/// an unedited recalled prompt, so the arrows still move the caret otherwise.
struct PromptHistory {
    /// Which entry is showing (0 = the latest); nil when not browsing.
    private(set) var index: Int?
    /// What was in the composer before browsing started.
    private var saved = ""

    /// The chat's prompts, newest first, without repeats in a row. Wall
    /// reports aren't the user's; `!` commands come back as `! command`.
    static func entries(_ items: [ChatItem]) -> [String] {
        var out: [String] = []
        for item in items where item.parent == nil {
            guard case .user(let raw) = item.kind else { continue }
            let visible = ConversationTransfer.visiblePrompt(raw)
            guard WallMessage(visible) == nil else { continue }
            let text = Attachments.split(visible).text
            let entry: String
            if let sh = ShellBlock.parse(text) {
                entry = sh.text.isEmpty ? sh.blocks.last.map { "! " + $0.command } ?? "" : sh.text
            } else {
                entry = text
            }
            let t = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, out.last != t { out.append(t) }
        }
        return out.reversed()
    }

    /// ↑: the next older prompt, or nil to let the key through.
    mutating func up(draft: String, entries: [String]) -> String? {
        if let i = index, entries.indices.contains(i), draft != entries[i] { index = nil }   // edited: no longer browsing
        if let i = index {
            if i + 1 < entries.count { index = i + 1 }
            return entries[index!]
        }
        guard !entries.isEmpty, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        saved = draft
        index = 0
        return entries[0]
    }

    /// ↓: the next newer prompt, then back to what was typed; nil to let the key through.
    mutating func down(draft: String, entries: [String]) -> String? {
        guard let i = index, entries.indices.contains(i), draft == entries[i] else { index = nil; return nil }
        if i == 0 { index = nil; return saved }
        index = i - 1
        return entries[i - 1]
    }

    mutating func reset() { index = nil; saved = "" }
}
