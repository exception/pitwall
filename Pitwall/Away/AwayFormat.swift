import Foundation

/// The relay writes messages in a small markup, and each channel renders it:
/// `**bold**`, `_italic_` (a whole line), and ``` fenced blocks for commands.
/// Anything the agent or user wrote is escaped first, so it can't add markup.
enum AwayFormat {
    /// Text from outside (commands, titles, previews): markers in it stay literal.
    static func literal(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1}", with: "").replacingOccurrences(of: "\u{2}", with: "")
            .replacingOccurrences(of: "*", with: "\u{1}*\u{1}")   // so no ** forms, even next to our own; restored on render
            .replacingOccurrences(of: "```", with: "\u{1}`\u{1}`\u{1}`")
    }

    static func bold(_ s: String) -> String { "**" + literal(s) + "**" }
    static func italic(_ s: String) -> String { "_" + "\u{2}" + literal(s) + "\u{2}" + "_" }
    static func code(_ s: String) -> String { "```\n" + literal(s) + "\n```" }

    private enum Piece { case text(String), code(String) }

    private static func pieces(_ s: String) -> [Piece] {
        var out: [Piece] = []
        var buf: [Substring] = []
        var inCode = false
        for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            if line == "```" {
                out.append(inCode ? .code(buf.joined(separator: "\n")) : .text(buf.joined(separator: "\n")))
                buf = []
                inCode.toggle()
            } else {
                buf.append(line)
            }
        }
        let rest = buf.joined(separator: "\n")
        out.append(inCode ? .code(rest) : .text(rest))
        return out
    }

    private static func restore(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1}", with: "").replacingOccurrences(of: "\u{2}", with: "")
    }

    private static func html(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Spans of `**…**` and `_\u{2}…\u{2}_`, wrapped by `wrap`.
    private static func inline(_ s: String, bold: (String) -> String, italic: (String) -> String) -> String {
        var t = s
        while let a = t.range(of: "**"), let b = t.range(of: "**", range: a.upperBound..<t.endIndex) {
            t.replaceSubrange(a.lowerBound..<b.upperBound, with: bold(String(t[a.upperBound..<b.lowerBound])))
        }
        while let a = t.range(of: "_\u{2}"), let b = t.range(of: "\u{2}_", range: a.upperBound..<t.endIndex) {
            t.replaceSubrange(a.lowerBound..<b.upperBound, with: italic(String(t[a.upperBound..<b.lowerBound])))
        }
        return t
    }

    /// Telegram's HTML parse mode.
    static func telegramHTML(_ s: String) -> String {
        pieces(s).map { p -> String in
            switch p {
            case .code(let c): return "<pre>" + html(restore(c)) + "</pre>"
            case .text(let t):
                return restore(inline(html(t), bold: { "<b>" + $0 + "</b>" }, italic: { "<i>" + $0 + "</i>" }))
            }
        }.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    /// Slack mrkdwn (with `verbatim`, so `&<>` must be escaped too).
    static func slack(_ s: String) -> String {
        pieces(s).map { p -> String in
            switch p {
            case .code(let c): return "```" + html(restore(c)) + "```"
            case .text(let t): return restore(inline(html(t), bold: { "*" + $0 + "*" }, italic: { "_" + $0 + "_" }))
            }
        }.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    /// No markup at all (notification fallback, Telegram when HTML is refused).
    static func plain(_ s: String) -> String {
        pieces(s).map { p -> String in
            switch p {
            case .code(let c): return restore(c)
            case .text(let t): return restore(inline(t, bold: { $0 }, italic: { $0 }))
            }
        }.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }
}
