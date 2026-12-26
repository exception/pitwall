import SwiftUI

/// A model or provider named in a message: "ask @Astra to do it". The message
/// stays plain text. The chat's agent reads the name and passes it to
/// start_agent, and `resolve` turns it into the provider and model there.
struct ModelMention: Equatable, Identifiable {
    /// What follows the "@": "Astra", "GPT-6.2-Sol", "Codex".
    let name: String
    let engine: EngineKind
    /// nil = the provider's default.
    var model: String?
    var detail = ""
    /// Offered before you type a name; the rest only when it matches.
    var primary = true
    var id: String { name }

    static var all: [ModelMention] {
        list(claude: HarnessSessions.engineCatalog(.claude).models, codex: HarnessSessions.engineCatalog(.codex).models)
    }

    /// Models come newest first, so a family's short name means its newest.
    static func list(claude: [ModelOption], codex: [ModelOption]) -> [ModelMention] {
        var out: [ModelMention] = [], taken = Set<String>()
        func add(_ m: ModelMention) { if taken.insert(m.name.lowercased()).inserted { out.append(m) } }
        for m in claude { add(.init(name: token(m.label), engine: .claude, model: m.id, detail: m.detail, primary: !m.isOlder)) }
        for m in codex where !m.isOlder {
            if let family = token(m.label).split(separator: "-").last, family.allSatisfy(\.isLetter) {
                add(.init(name: String(family), engine: .codex, model: m.id, detail: m.label))
            }
        }
        for e in EngineKind.allCases { add(.init(name: e.rawValue.capitalized, engine: e, detail: "Its default model")) }
        for m in codex { add(.init(name: token(m.label), engine: .codex, model: m.id, detail: m.detail, primary: false)) }
        return out
    }

    private static func token(_ label: String) -> String { label.replacingOccurrences(of: " ", with: "-") }

    static func resolve(_ name: String, in list: [ModelMention] = all) -> ModelMention? {
        var n = token(name.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        if n.hasPrefix("@") { n.removeFirst() }
        return list.first { $0.name.lowercased() == n } ?? list.first { $0.model?.lowercased() == n }
    }

    private static let pattern = try! NSRegularExpression(pattern: #"(?<![^\s(\[{"'“‘,;:])@[A-Za-z][A-Za-z0-9._-]*"#)

    /// The mentions in a text, with their "@". Shell commands have none.
    static func find(in text: String, list: [ModelMention]? = nil) -> [(range: NSRange, mention: ModelMention)] {
        guard text.contains("@"), !text.hasPrefix("!") else { return [] }
        let ns = text as NSString, known = list ?? all
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            var r = m.range
            // "Ask @Astra." ends the sentence, not the name.
            while r.length > 1, ".-_".contains(ns.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1))) { r.length -= 1 }
            return resolve(ns.substring(with: r), in: known).map { (r, $0) }
        }
    }

    static func logo(_ engine: EngineKind) -> NSImage { NSImage(resource: engine == .claude ? .providerClaude : .providerOpenai) }

    /// A sent message, its mentions with their logo.
    static func text(_ s: String) -> Text {
        let found = find(in: s)
        guard !found.isEmpty else { return Text(verbatim: s) }
        let ns = s as NSString
        var out = Text(verbatim: ""), at = 0
        for (r, m) in found {
            let icon = logo(m.engine).copy() as! NSImage
            icon.size = NSSize(width: 13, height: 13)
            icon.isTemplate = m.engine == .codex
            out = out + Text(verbatim: ns.substring(with: NSRange(location: at, length: r.location - at)))
                + Text(Image(nsImage: icon)).baselineOffset(-1.5)
                + Text(verbatim: "\u{00A0}" + ns.substring(with: NSRange(location: r.location + 1, length: r.length - 1))).fontWeight(.semibold)
            at = NSMaxRange(r)
        }
        return out + Text(verbatim: ns.substring(from: at))
    }
}

// MARK: The @ menu

struct MentionChoice: Identifiable {
    let id: String
    let icon: PickerIcon
    let title: String
    let detail: String
    /// Replaces the "@…" being typed.
    let insert: String
}

/// What the "@" menu offers for the word at the caret, and which row is selected.
@MainActor
final class MentionPicker: ObservableObject {
    /// UTF-16 offset of the caret; nil until the field reports one (= the end).
    @Published var caret: Int?
    @Published var index = 0
    @Published private var dismissed = false
    @Published private var files: [String] = []
    private var filesFrom: String?

    /// The "@…" that ends at the caret, unless it's already a finished mention.
    nonisolated static func query(_ draft: String, caret: Int? = nil) -> (text: String, range: NSRange)? {
        guard draft.contains("@"), !draft.hasPrefix("!") else { return nil }
        let ns = draft as NSString
        let end = min(caret ?? ns.length, ns.length)
        let gap = ns.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: NSRange(location: 0, length: end))
        let start = gap.location == NSNotFound ? 0 : NSMaxRange(gap)
        let word = ns.substring(with: NSRange(location: start, length: end - start))
        guard word.hasPrefix("@") else { return nil }
        return (String(word.dropFirst()), NSRange(location: start, length: end - start))
    }

    func choices(_ draft: String, board: Board, excluding chat: String?) -> [MentionChoice] {
        guard !dismissed, let q = Self.query(draft, caret: caret)?.text else { return [] }
        let known = ModelMention.all
        guard q.isEmpty || ModelMention.resolve(q, in: known) == nil else { return [] }
        func hit(_ s: String) -> Bool { q.isEmpty || s.localizedCaseInsensitiveContains(q) }
        // A family's newest goes by its short name; its full one still works typed out.
        let short = Set(known.filter(\.primary).compactMap(\.model))
        var out = known.filter { m in
            q.isEmpty ? m.primary : hit(m.name) && (m.primary || !short.contains(m.model ?? "")) || (m.primary && hit(m.detail) && m.engine == .codex)
        }.map {
            MentionChoice(id: "model-" + $0.name, icon: .engine($0.engine), title: $0.name, detail: $0.detail, insert: "@\($0.name) ")
        }
        out += (board.harness?.activeSessions ?? []).filter { $0.id != chat && hit($0.displayTitle) }.prefix(3).map {
            MentionChoice(id: $0.id, icon: .symbol("bubble.left"), title: $0.displayTitle, detail: "Quote chat",
                          insert: "From “\($0.displayTitle)”\n> \($0.preview ?? $0.displayTitle)\n")
        }
        out += files.lazy.filter(hit).prefix(5).map {
            MentionChoice(id: "file-" + $0, icon: .symbol("doc"), title: $0, detail: "File", insert: "`\($0)` ")
        }
        return out
    }

    func pick(_ c: MentionChoice, _ draft: inout String) {
        guard let r = Self.query(draft, caret: caret)?.range else { return }
        let ns = draft as NSString
        // Don't double the space when the name goes into the middle of a sentence.
        let spaced = c.insert.hasSuffix(" ") && NSMaxRange(r) < ns.length && ns.substring(from: NSMaxRange(r)).first?.isWhitespace == true
        draft = ns.replacingCharacters(in: r, with: spaced ? String(c.insert.dropLast()) : c.insert)
    }

    /// Keys the open menu takes; false lets the composer have them.
    func key(_ k: ComposerKey, _ choices: [MentionChoice], _ draft: inout String) -> Bool {
        guard !choices.isEmpty else { return false }
        let i = min(index, choices.count - 1)
        switch k {
        case .down: index = (i + 1) % choices.count
        case .up: index = (i - 1 + choices.count) % choices.count
        case .tab, .enter: pick(choices[i], &draft)
        case .escape: dismissed = true
        default: return false
        }
        return true
    }

    func changed(_ draft: String) {
        index = 0
        if Self.query(draft, caret: caret) == nil { dismissed = false }
    }

    func loadFiles(_ dir: String?) async {
        guard let dir, filesFrom != dir else { return }
        filesFrom = dir
        files = await Task.detached {
            (Git.run(["ls-files", "-z", "--", "."], in: dir) ?? "").split(separator: "\0").map(String.init)
        }.value
    }
}

struct MentionMenu: View {
    let choices: [MentionChoice]
    let selected: Int
    let onPick: (MentionChoice) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(choices.enumerated()), id: \.element.id) { i, c in
                        Button { onPick(c) } label: {
                            HStack(spacing: 8) {
                                c.icon.image(size: 14).frame(width: 18)
                                Text(c.title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                                Spacer(minLength: 12)
                                Text(c.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .font(.system(size: 13))
                            .padding(.horizontal, 8).frame(height: 28)
                            .contentShape(Rectangle())
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(i == selected ? 0.08 : 0)))
                            .background(HoverFill())
                        }
                        .buttonStyle(.plain).id(c.id)
                        .accessibilityAddTraits(i == selected ? .isSelected : [])
                    }
                }
            }
            .frame(height: min(CGFloat(choices.count), 7) * 29)
            .onChange(of: selected) { _, i in if choices.indices.contains(i) { proxy.scrollTo(choices[i].id) } }
        }
        .padding(.bottom, 6)
    }
}
