import Foundation

/// Spots a shell command that starts a coding agent with nobody attached
/// (`codex exec`, `claude -p`). In a harness chat those are delegated work the
/// user can't see or answer; start_agent does the same as a real chat.
enum HeadlessAgent {
    /// Put in front of the command when the user did ask for a headless run.
    static let override = "PITWALL_HEADLESS_OK=1"

    /// "codex" or "claude" if the command runs one headless.
    static func detect(_ command: String) -> String? {
        for part in simpleCommands(command) {
            var words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            var allowed = false
            // Assignments and wrappers in front: `FOO=1 nohup timeout 60 codex exec`.
            while let w = words.first {
                if w == override { allowed = true }
                let assignment = w.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil
                let wrapper = ["env", "nohup", "time", "exec", "command", "timeout", "gtimeout", "do", "then", "else", "!", "{"].contains(w)
                let number = w.range(of: #"^[0-9.]+[smh]?$"#, options: .regularExpression) != nil
                guard assignment || wrapper || number else { break }
                words.removeFirst()
            }
            guard !allowed, let name = words.first.map({ ($0 as NSString).lastPathComponent }) else { continue }
            let args = Set(words.dropFirst())
            guard args.isDisjoint(with: ["--help", "-h", "--version", "-V"]) else { continue }
            if name == "codex", !args.isDisjoint(with: ["exec", "e"]) { return "codex" }
            if name == "claude", !args.isDisjoint(with: ["-p", "--print"]) { return "claude" }
        }
        return nil
    }

    static func advice(_ agent: String) -> String {
        "Pitwall didn't run this: a headless \(agent) started from the shell is invisible to the user, who can't watch it, answer it or stop it. "
            + "Use the pitwall start_agent tool with agent \"\(agent)\" instead (load it with ToolSearch if it's deferred). It opens as a chat under this one and its result comes back to you. "
            + "To continue in an existing worktree, pass that folder as cwd with worktree false. "
            + "Only if the user explicitly asked for a headless run, repeat the command with \(override) in front of `\(agent)`."
    }

    /// The commands in a script, without heredoc bodies and quoted text (a
    /// prompt or a commit message may mention `codex exec`).
    private static func simpleCommands(_ script: String) -> [String] {
        var kept: [Substring] = []
        var end: String?
        for line in script.split(separator: "\n", omittingEmptySubsequences: false) {
            if let e = end {
                if line.trimmingCharacters(in: .whitespaces) == e { end = nil }
                continue
            }
            kept.append(line)
            if let r = line.range(of: #"(?<!<)<<-?\s*['"]?[A-Za-z_][A-Za-z0-9_]*"#, options: .regularExpression) {
                end = line[r].trimmingCharacters(in: CharacterSet(charactersIn: "<-'\" \t"))
            }
        }
        var out: [String] = [], cur = "", quote: Character?, escaped = false, comment = false
        for c in kept.joined(separator: "\n") {
            if escaped { escaped = false; if c != "\n" { cur.append(c) } else { cur.append(" ") }; continue }
            if comment { if c != "\n" { continue }; comment = false }
            if c == "\\", quote != "'" { escaped = true; continue }
            if let q = quote { if c == q { quote = nil }; continue }
            switch c {
            case "'", "\"": quote = c; cur.append("_")
            case "#" where cur.isEmpty || cur.last?.isWhitespace == true: comment = true
            case "\n", ";", "|", "&", "(", ")", "`": out.append(cur); cur = ""
            default: cur.append(c)
            }
        }
        out.append(cur)
        return out
    }
}
