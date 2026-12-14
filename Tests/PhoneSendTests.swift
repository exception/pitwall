import XCTest
@testable import Pitwall

/// send_to_phone: what's checked before anything leaves the Mac, and what Telegram gets.
final class PhoneSendTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func file(_ name: String, bytes: Int = 10) -> URL {
        let u = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: u.path, contents: Data(repeating: 65, count: bytes))
        return u
    }

    func testChecks() {
        XCTAssertNotNil(PhoneSends.problem(text: "  ", files: [], earlier: []), "nothing to send")
        XCTAssertNil(PhoneSends.problem(text: "hi", files: [], earlier: []))
        XCTAssertNil(PhoneSends.problem(text: "", files: [file("a.png")], earlier: []), "files alone are fine")
        XCTAssertNotNil(PhoneSends.problem(text: "hi", files: [dir.appendingPathComponent("missing.png")], earlier: []))
        XCTAssertNotNil(PhoneSends.problem(text: "hi", files: [dir], earlier: []), "folders aren't sent")
        XCTAssertNotNil(PhoneSends.problem(text: "hi", files: (0...PhoneSends.maxFiles).map { file("f\($0).txt") }, earlier: []))
    }

    func testRateLimitIsPerHour() {
        let now = Date()
        let full = Array(repeating: now.addingTimeInterval(-60), count: PhoneSends.perHour)
        XCTAssertNotNil(PhoneSends.problem(text: "hi", files: [], earlier: full, now: now))
        let old = Array(repeating: now.addingTimeInterval(-3700), count: PhoneSends.perHour)
        XCTAssertNil(PhoneSends.problem(text: "hi", files: [], earlier: old, now: now))
    }

    func testKinds() {
        XCTAssertEqual(PhoneSends.kind(of: "lap.PNG"), .image)
        XCTAssertEqual(PhoneSends.kind(of: "report.html"), .html)
        XCTAssertEqual(PhoneSends.kind(of: "notes.pdf"), .file)
    }

    func testMessageHighlightsWhoSentIt() {
        var p = PhoneSend(from: "h-1", fromName: "Claude", context: "racing-sim · Multiplayer spec", chatID: "h-1",
                          title: "Spec ready", text: "Read **section 2** first.")
        p.files = [.init(name: "spec.html", size: 10, kind: .html)]
        let html = AwayFormat.telegramHTML(PhoneSends.message(p))
        XCTAssertTrue(html.hasPrefix("📲 <b>Claude</b> · racing-sim · Multiplayer spec"))
        XCTAssertTrue(html.contains("<b>Spec ready</b>"))
        XCTAssertTrue(html.contains("Read <b>section 2</b> first."), "the agent's markdown renders")
        XCTAssertTrue(html.contains("<i>1 file below</i>"))
        // Names from outside can't add markup.
        p.fromName = "**x**"
        let h = AwayFormat.telegramHTML(PhoneSends.message(p)); XCTAssertTrue(h.hasPrefix("📲 <b>**x**</b>"), h)
    }

    func testOpenButtonsNeedTheMiniApp() {
        var p = PhoneSend(from: "h-1", fromName: "Claude", chatID: "h-1", text: "hi")
        p.files = [.init(name: "a.png", size: 1, kind: .image), .init(name: "report.html", size: 1, kind: .html)]
        XCTAssertTrue(PhoneSends.buttons(p, miniApp: nil).isEmpty)
        let rows = PhoneSends.buttons(p, miniApp: URL(string: "https://x.trycloudflare.com/"))
        XCTAssertEqual(rows.map { $0[0].label }, ["Open report.html", "Open chat"])
        XCTAssertEqual(rows[0][0].webApp, "https://x.trycloudflare.com/?sent=\(p.id)&file=1")
        XCTAssertEqual(rows[1][0].webApp, "https://x.trycloudflare.com/?chat=h-1")
    }

    func testMultipartBody() {
        let (body, boundary) = TelegramChannel.multipart(["chat_id": "777", "reply_to_message_id": "12"], field: "photo",
                                                         filename: "a\"b.png", data: Data("PNGDATA".utf8), boundary: "B")
        XCTAssertEqual(boundary, "B")
        let s = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(s.contains("--B\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n777\r\n"))
        XCTAssertTrue(s.contains("name=\"photo\"; filename=\"a%22b.png\""), "quotes in names can't break the header")
        XCTAssertTrue(s.hasSuffix("PNGDATA\r\n--B--\r\n"))
    }
}
