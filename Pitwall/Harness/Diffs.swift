import SwiftUI

/// A change to one file, as lines to show under an edit's tool row.
struct FileDiff: Equatable {
    struct Line: Equatable {
        enum Kind: Equatable { case add, del, context, hunk }
        var kind: Kind
        var text: String
    }

    var path: String
    var lines: [Line]
    /// Made from the edit's input, before the engine said how it went.
    var provisional = false

    var added: Int { lines.filter { $0.kind == .add }.count }
    var removed: Int { lines.filter { $0.kind == .del }.count }

    // MARK: From the engines

    /// Lines of a unified diff (`@@`, `+`, `-`, ` `); file headers are skipped.
    static func unified(path: String, _ lines: [String]) -> FileDiff {
        var out: [Line] = []
        for l in lines {
            if l.hasPrefix("diff ") || l.hasPrefix("index ") { continue }
            if out.isEmpty && (l.hasPrefix("+++ ") || l.hasPrefix("--- ")) { continue }
            if l.hasPrefix("\\") { continue } // "\ No newline at end of file"
            if l.hasPrefix("@@") { out.append(Line(kind: .hunk, text: l)); continue }
            switch l.first {
            case "+": out.append(Line(kind: .add, text: String(l.dropFirst())))
            case "-": out.append(Line(kind: .del, text: String(l.dropFirst())))
            case " ": out.append(Line(kind: .context, text: String(l.dropFirst())))
            default: out.append(Line(kind: .context, text: l))
            }
        }
        return FileDiff(path: path, lines: out)
    }

    /// Every line of a new (or deleted) file.
    static func whole(path: String, _ text: String, kind: Line.Kind) -> FileDiff {
        var ls = text.components(separatedBy: "\n")
        if ls.last == "" { ls.removeLast() }
        return FileDiff(path: path, lines: ls.map { Line(kind: kind, text: $0) })
    }

    /// One replacement, old text to new, with the lines both share at either end as context.
    static func replacement(_ old: String, _ new: String) -> [Line] {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        var pre = 0
        while pre < min(a.count, b.count), a[pre] == b[pre] { pre += 1 }
        var suf = 0
        while suf < min(a.count, b.count) - pre, a[a.count - 1 - suf] == b[b.count - 1 - suf] { suf += 1 }
        var out = a[..<pre].map { Line(kind: .context, text: $0) }
        out += a[pre..<(a.count - suf)].map { Line(kind: .del, text: $0) }
        out += b[pre..<(b.count - suf)].map { Line(kind: .add, text: $0) }
        out += a[(a.count - suf)...].map { Line(kind: .context, text: $0) }
        return out
    }

    /// Claude's Edit, MultiEdit and Write, from the call's input.
    static func claude(tool: String, input: [String: Any]) -> [FileDiff]? {
        guard let path = input["file_path"] as? String ?? input["notebook_path"] as? String else { return nil }
        switch tool {
        case "Edit":
            guard let o = input["old_string"] as? String, let n = input["new_string"] as? String else { return nil }
            return [FileDiff(path: path, lines: replacement(o, n), provisional: true)]
        case "MultiEdit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            var lines: [Line] = []
            for (i, e) in edits.enumerated() {
                guard let o = e["old_string"] as? String, let n = e["new_string"] as? String else { continue }
                if i > 0 { lines.append(Line(kind: .hunk, text: "…")) }
                lines += replacement(o, n)
            }
            return lines.isEmpty ? nil : [FileDiff(path: path, lines: lines, provisional: true)]
        case "Write":
            guard let c = input["content"] as? String else { return nil }
            var d = whole(path: path, c, kind: .add)
            d.provisional = true
            return [d]
        default:
            return nil
        }
    }

    /// Claude's tool result for an edit: `structuredPatch` hunks with line numbers.
    static func claudeResult(_ r: [String: Any]) -> [FileDiff]? {
        guard let path = r["filePath"] as? String, let hunks = r["structuredPatch"] as? [[String: Any]] else { return nil }
        if hunks.isEmpty {
            // A new file: no patch, just its content.
            if r["type"] as? String == "create", let c = r["content"] as? String { return [whole(path: path, c, kind: .add)] }
            return nil
        }
        var lines: [Line] = []
        for h in hunks {
            let os = h["oldStart"] as? Int ?? 0, ol = h["oldLines"] as? Int ?? 0
            let ns = h["newStart"] as? Int ?? 0, nl = h["newLines"] as? Int ?? 0
            lines.append(Line(kind: .hunk, text: "@@ -\(os),\(ol) +\(ns),\(nl) @@"))
            lines += unified(path: path, h["lines"] as? [String] ?? []).lines
        }
        return [FileDiff(path: path, lines: lines)]
    }

    /// A Codex `fileChange` item's changes.
    static func codex(_ changes: [[String: Any]]) -> [FileDiff]? {
        let out: [FileDiff] = changes.compactMap { c in
            guard let path = c["path"] as? String else { return nil }
            let diff = c["diff"] as? String ?? ""
            let kind = (c["kind"] as? [String: Any])?["type"] as? String ?? c["kind"] as? String
            switch kind {
            case "add": return whole(path: path, diff, kind: .add)
            case "delete": return whole(path: path, diff, kind: .del)
            default:
                var ls = diff.components(separatedBy: "\n")
                if ls.last == "" { ls.removeLast() }
                return unified(path: path, ls)
            }
        }
        return out.isEmpty ? nil : out
    }
}

/// An edit's changes, file by file: red for removed lines, green for added.
struct DiffView: View {
    let diffs: [FileDiff]
    /// Long diffs are cut here; the rest is a count.
    var maxLines = 400

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(diffs.enumerated()), id: \.offset) { _, d in
                VStack(alignment: .leading, spacing: 0) {
                    if diffs.count > 1 {
                        HStack(spacing: 6) {
                            Text((d.path as NSString).lastPathComponent).font(.system(size: 11, weight: .semibold))
                            DiffCounts(added: d.added, removed: d.removed)
                            Spacer()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(d.lines.prefix(maxLines).enumerated()), id: \.offset) { _, l in row(l) }
                            if d.lines.count > maxLines {
                                Text("\(d.lines.count - maxLines) more lines")
                                    .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.horizontal, 10).padding(.vertical, 4)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(ns: Theme.terminalBG)))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func row(_ l: FileDiff.Line) -> some View {
        let (sign, tint): (String, Color?) = switch l.kind {
        case .add: ("+", Color(ns: Theme.green))
        case .del: ("−", Color(ns: Theme.red))
        case .context: (" ", nil)
        case .hunk: ("", nil)
        }
        return HStack(spacing: 0) {
            if l.kind == .hunk {
                Text(l.text).foregroundStyle(.tertiary).padding(.vertical, 2)
            } else {
                Text(sign).frame(width: 18).foregroundStyle(tint ?? .secondary)
                Text(l.text.isEmpty ? " " : l.text).foregroundStyle(l.kind == .context ? .secondary : .primary)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, l.kind == .hunk ? 10 : 2).padding(.trailing, 12)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(tint.map { $0.opacity(0.13) } ?? .clear)
    }
}

struct DiffCounts: View {
    let added: Int
    let removed: Int
    var body: some View {
        HStack(spacing: 4) {
            if added > 0 { Text("+\(added)").foregroundStyle(Color(ns: Theme.green)) }
            if removed > 0 { Text("−\(removed)").foregroundStyle(Color(ns: Theme.red)) }
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
    }
}
