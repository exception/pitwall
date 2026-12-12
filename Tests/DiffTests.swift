import XCTest
@testable import Pitwall

final class DiffTests: XCTestCase {
    func testReplacementKeepsSharedLinesAsContext() {
        let l = FileDiff.replacement("a\nb\nc", "a\nB\nc")
        XCTAssertEqual(l.map(\.kind), [.context, .del, .add, .context])
        XCTAssertEqual(l.map(\.text), ["a", "b", "B", "c"])
    }

    func testClaudeEditFromInput() {
        let d = FileDiff.claude(tool: "Edit", input: ["file_path": "/x/f.swift", "old_string": "let a = 1", "new_string": "let a = 2\nlet b = 3"])
        XCTAssertEqual(d?.first?.path, "/x/f.swift")
        XCTAssertEqual(d?.first?.added, 2)
        XCTAssertEqual(d?.first?.removed, 1)
        XCTAssertNil(FileDiff.claude(tool: "Bash", input: ["command": "ls"]))
    }

    func testClaudeStructuredPatch() {
        let r: [String: Any] = ["filePath": "/x/f.swift", "structuredPatch": [
            ["oldStart": 3, "oldLines": 2, "newStart": 3, "newLines": 2, "lines": [" keep", "-old", "+new"]],
        ]]
        let d = FileDiff.claudeResult(r)!.first!
        XCTAssertEqual(d.lines.map(\.kind), [.hunk, .context, .del, .add])
        XCTAssertEqual(d.lines.first?.text, "@@ -3,2 +3,2 @@")
        XCTAssertFalse(d.provisional)
    }

    func testCodexChanges() {
        let d = FileDiff.codex([
            ["path": "/r/new.txt", "kind": ["type": "add"], "diff": "hi\nthere\n"],
            ["path": "/r/a.txt", "kind": ["type": "update"], "diff": "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-x\n+y\n"],
        ])!
        XCTAssertEqual(d[0].lines.map(\.kind), [.add, .add])
        XCTAssertEqual(d[1].lines.map(\.kind), [.hunk, .del, .add])
        XCTAssertEqual(d[1].lines.last?.text, "y")
    }
}

final class AttachmentTests: XCTestCase {
    func testComposeAndSplitRoundTrip() {
        let files = [URL(fileURLWithPath: "/a/b/x1y2z3-shot.png"), URL(fileURLWithPath: "/a/clip.mov")]
        let m = Attachments.compose("look at this", files)
        let p = Attachments.split(m)
        XCTAssertEqual(p.text, "look at this")
        XCTAssertEqual(p.files, ["/a/b/x1y2z3-shot.png", "/a/clip.mov"])
        XCTAssertTrue(Attachments.isImage(p.files[0]))
        XCTAssertTrue(Attachments.isVideo(p.files[1]))
    }

    func testAttachmentsOnly() {
        let p = Attachments.split(Attachments.compose("", [URL(fileURLWithPath: "/a/doc.pdf")]))
        XCTAssertEqual(p.text, "")
        XCTAssertEqual(p.files, ["/a/doc.pdf"])
    }

    func testPlainTextIsUntouched() {
        let t = "Attached:\nnot a list"
        XCTAssertEqual(Attachments.split(t).text, t)
        XCTAssertEqual(Attachments.split("hello").files, [])
    }

    func testCodexInputCarriesImages() {
        let m = Attachments.compose("hi", [URL(fileURLWithPath: "/a/s.png"), URL(fileURLWithPath: "/a/r.txt")])
        let input = CodexEngine.input(m)
        XCTAssertEqual(input.count, 2)
        XCTAssertEqual(input[1]["type"] as? String, "localImage")
        XCTAssertEqual(input[1]["path"] as? String, "/a/s.png")
    }
}

final class AwayFormatTests: XCTestCase {
    func testTelegramHTMLEscapesAndFormats() {
        let m = AwayFormat.bold("Claude <wants> to run") + "\nHome · a & b\n" + AwayFormat.code("rm -rf **/x && echo '<hi>'")
            + "\n" + AwayFormat.italic("Tap a choice")
        XCTAssertEqual(AwayFormat.telegramHTML(m),
                       "<b>Claude &lt;wants&gt; to run</b>\nHome · a &amp; b\n<pre>rm -rf **/x &amp;&amp; echo '&lt;hi&gt;'</pre>\n<i>Tap a choice</i>")
    }

    func testOutsideTextCantAddMarkup() {
        let m = AwayFormat.literal("**not bold** and ```not code```")
        XCTAssertEqual(AwayFormat.telegramHTML(m), "**not bold** and ```not code```")
        XCTAssertEqual(AwayFormat.plain(AwayFormat.bold("x") + " " + m), "x **not bold** and ```not code```")
    }

    func testSlack() {
        XCTAssertEqual(AwayFormat.slack(AwayFormat.bold("Done") + "\n" + AwayFormat.code("ls <dir>")), "*Done*\n```ls &lt;dir&gt;```")
    }

    func testApprovalButtons() {
        let b = AwayRelay.approvalButtons(always: true, chat: "h-12345678")
        XCTAssertEqual(b[0].map(\.label), ["Allow once", "Always allow"])
        XCTAssertEqual(b[1].map(\.data), ["T:d", "c|h-12345678|card"])
        XCTAssertEqual(AwayRelay.approvalButtons(always: false, chat: nil).flatMap { $0 }.count, 2)
    }
}
