import SwiftUI
import XCTest
@testable import Pitwall

final class MentionTests: XCTestCase {
    private let list = ModelMention.list(
        claude: [ModelOption(id: "opus", label: "Opus"), ModelOption(id: "haiku", label: "Haiku")],
        codex: [ModelOption(id: "gpt-6.3-astra", label: "GPT-6.3-Astra"), ModelOption(id: "gpt-6.2-astra", label: "GPT-6.2-Astra"),
                ModelOption(id: "gpt-6.1-terra", label: "GPT-6.1 Terra"), ModelOption(id: "gpt-5.5", label: "GPT-5.5")])

    private func names(_ s: String) -> [String] { ModelMention.find(in: s, list: list).map { (s as NSString).substring(with: $0.range) } }

    func testNamesResolveToProviderAndModel() {
        func r(_ n: String) -> String? { ModelMention.resolve(n, in: list).map { "\($0.engine.rawValue) \($0.model ?? "-")" } }
        XCTAssertEqual(r("Astra"), "codex gpt-6.3-astra", "the newest of its family")
        XCTAssertEqual(r("@astra"), "codex gpt-6.3-astra")
        XCTAssertEqual(r("GPT-6.2-Astra"), "codex gpt-6.2-astra")
        XCTAssertEqual(r("gpt-6.1-terra"), "codex gpt-6.1-terra")
        XCTAssertEqual(r("GPT-6.1 Terra"), "codex gpt-6.1-terra")
        XCTAssertEqual(r("Opus"), "claude opus")
        XCTAssertEqual(r("codex"), "codex -")
        XCTAssertEqual(r("Claude"), "claude -")
        XCTAssertNil(r("claude-opus-5-6"), "full ids pass through as they are")
        XCTAssertNil(r(""))
    }

    func testMentionsInText() {
        XCTAssertEqual(names("Nice, ask @Astra to do it"), ["@Astra"])
        XCTAssertEqual(names("Have @Astra review it and @opus build it."), ["@Astra", "@opus"])
        XCTAssertEqual(names("Ask @Astra. (@Haiku, @GPT-6.2-Astra)"), ["@Astra", "@Haiku", "@GPT-6.2-Astra"])
        XCTAssertEqual(names("me@opus.com @Astral /x@Astra @nobody"), [])
        XCTAssertEqual(names("! echo @Astra"), [])
        XCTAssertEqual(names("👍 @Astra"), ["@Astra"])
    }

    @MainActor func testMenuCompletesAtTheCaret() {
        let p = MentionPicker()
        var draft = "Nice, ask @hai to do it"
        p.caret = 14
        let c = p.choices(draft, board: Board(name: "t"), excluding: nil)
        XCTAssertEqual(c.first?.title, "Haiku")
        XCTAssertTrue(p.key(.enter, c, &draft))
        XCTAssertEqual(draft, "Nice, ask @Haiku to do it")
        p.caret = 16
        XCTAssertTrue(p.choices(draft, board: Board(name: "t"), excluding: nil).isEmpty, "a finished mention closes it")
        XCTAssertFalse(p.key(.enter, [], &draft), "⏎ sends")
    }

    // MARK: The field

    private func field(_ s: String) -> (NSTextView, ComposerField.Coordinator, () -> Void) {
        let c = ComposerField.Coordinator(ComposerField(text: .constant(s), focused: .constant(false), label: "", onKey: { _ in false }))
        let storage = NSTextStorage(), layout = ChipLayout(), box = NSTextContainer(size: NSSize(width: 400, height: 1000))
        storage.addLayoutManager(layout); layout.addTextContainer(box)
        let tv = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100), textContainer: box)
        tv.isRichText = false; tv.allowsUndo = true
        tv.delegate = c; tv.coordinator = c
        tv.string = s
        c.restyle(tv)
        return (tv, c, { _ = storage })
    }

    func testBackspaceRemovesAWholeChipAndTheCaretSkipsIt() {
        let (tv, _, keep) = field("ask @Haiku now")
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        tv.moveRight(nil)
        XCTAssertEqual(tv.selectedRange().location, 10)
        tv.moveLeft(nil)
        XCTAssertEqual(tv.selectedRange().location, 4)
        tv.setSelectedRange(NSRange(location: 10, length: 0))
        tv.deleteBackward(nil)
        XCTAssertEqual(tv.string, "ask  now")
        tv.undoManager?.undo()
        XCTAssertEqual(tv.string, "ask @Haiku now")
        keep()
    }

    func testOutsideChangesKeepTheCaret() {
        let (tv, c, keep) = field("ask @hai now")
        tv.setSelectedRange(NSRange(location: 8, length: 0))
        c.replace("ask @Haiku now", in: tv)
        XCTAssertEqual(tv.string, "ask @Haiku now")
        XCTAssertEqual(tv.selectedRange().location, 10)
        tv.setSelectedRange(NSRange(location: 14, length: 0))
        c.replace("know", in: tv)
        XCTAssertEqual(tv.selectedRange().location, 4, "a caret at the end stays at the end")
        c.replace("", in: tv)
        XCTAssertEqual(tv.string, "")
        keep()
    }

    func testTypingReachesTheDraftBeforeAnyRedraw() {
        var draft = ""
        let c = ComposerField.Coordinator(ComposerField(text: Binding(get: { draft }, set: { draft = $0 }), focused: .constant(false), label: "", onKey: { _ in false }))
        let (tv, _, keep) = field("")
        tv.delegate = c
        tv.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(draft, "a")
        tv.insertText("b", replacementRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(draft, "ab")
        keep()
    }
}
