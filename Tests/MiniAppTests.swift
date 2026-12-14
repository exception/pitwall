import XCTest
import CryptoKit
@testable import Pitwall

final class MiniAppTests: XCTestCase {
    private let token = "123456:TEST-token"

    /// Signs launch data the way Telegram does.
    private func signed(_ fields: [String: String], token: String) -> String {
        let check = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        let secret = HMAC<SHA256>.authenticationCode(for: Data(token.utf8), using: SymmetricKey(data: Data("WebAppData".utf8)))
        let hash = HMAC<SHA256>.authenticationCode(for: Data(check.utf8), using: SymmetricKey(data: Data(secret))).map { String(format: "%02x", $0) }.joined()
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: allowed)! }
        return (fields.map { "\(enc($0.key))=\(enc($0.value))" } + ["hash=\(hash)"]).joined(separator: "&")
    }

    private func fields(user: String = "580438197", at: Date = Date()) -> [String: String] {
        ["auth_date": String(Int(at.timeIntervalSince1970)), "query_id": "AAH",
         "user": #"{"id":\#(user),"first_name":"E","username":"e"}"#]
    }

    func testGenuineDataGivesTheUser() {
        XCTAssertEqual(TelegramInitData.verify(signed(fields(), token: token), botToken: token), "580438197")
    }

    func testWrongBotTokenIsRejected() {
        XCTAssertNil(TelegramInitData.verify(signed(fields(), token: "999:OTHER"), botToken: token))
    }

    func testTamperedUserIsRejected() {
        let raw = signed(fields(), token: token).replacingOccurrences(of: "580438197", with: "111")
        XCTAssertNil(TelegramInitData.verify(raw, botToken: token))
    }

    func testOldDataIsRejected() {
        XCTAssertNil(TelegramInitData.verify(signed(fields(at: Date().addingTimeInterval(-90_000)), token: token), botToken: token))
    }

    func testMissingHashIsRejected() {
        XCTAssertNil(TelegramInitData.verify("auth_date=1&user=%7B%22id%22%3A1%7D", botToken: token))
    }

    func testParsesWholeRequestsOnly() {
        let head = "POST /api/send?x=1 HTTP/1.1\r\nContent-Length: 5\r\nX-Init-Data: abc\r\n\r\n"
        XCTAssertNil(MiniAppServer.parse(Data((head + "ab").utf8)))
        let r = MiniAppServer.parse(Data((head + "abcde").utf8))
        XCTAssertEqual(r?.path, "/api/send")
        XCTAssertEqual(r?.query["x"], "1")
        XCTAssertEqual(r?.headers["x-init-data"], "abc")
        XCTAssertEqual(r?.body, Data("abcde".utf8))
    }

    /// The web app builds links with URLSearchParams, which writes spaces as "+".
    func testQueryDecodesPlusAsSpace() {
        let r = MiniAppServer.parse(Data("GET /api/attachment?path=%2Ftmp%2FScreenshot+2026-12-14+at+10.02.png&n=a%2Bb HTTP/1.1\r\n\r\n".utf8))
        XCTAssertEqual(r?.query["path"], "/tmp/Screenshot 2026-12-14 at 10.02.png")
        XCTAssertEqual(r?.query["n"], "a+b")
    }
}
