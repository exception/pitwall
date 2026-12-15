import XCTest
import CryptoKit
@testable import Pitwall

/// Connected Macs: per-connection keys, sealed frames and pairing codes.
final class MeshTests: XCTestCase {
    private func pair() throws -> (MeshSession, MeshSession) {
        let a = MeshIdentity.random(name: "A"), b = MeshIdentity.random(name: "B")
        let na = MeshSession.nonce(), nb = MeshSession.nonce()
        let sa = try MeshSession(mine: a.key, theirs: b.publicKey, myNonce: na, theirNonce: nb, initiator: true)
        let sb = try MeshSession(mine: b.key, theirs: a.publicKey, myNonce: nb, theirNonce: na, initiator: false)
        return (sa, sb)
    }

    func testFramesGoBothWays() throws {
        var (a, b) = try pair()
        for i in 0..<5 {
            XCTAssertEqual(try b.open(try a.seal(Data("to b \(i)".utf8))), Data("to b \(i)".utf8))
            XCTAssertEqual(try a.open(try b.seal(Data("to a \(i)".utf8))), Data("to a \(i)".utf8))
        }
    }

    func testDirectionsUseDifferentKeys() throws {
        var (a, _) = try pair()
        var a2 = a
        let f = try a.seal(Data("hi".utf8))
        // A frame A sent can't be opened as if B had sent it.
        XCTAssertThrowsError(try a2.open(f))
    }

    func testTamperedFrameIsRefused() throws {
        var (a, b) = try pair()
        var f = try a.seal(Data("approve".utf8))
        f[f.count - 20] ^= 0x01
        XCTAssertThrowsError(try b.open(f)) { XCTAssertEqual($0 as? MeshSession.Failure, .tampered) }
    }

    func testReplayIsRefused() throws {
        var (a, b) = try pair()
        let f1 = try a.seal(Data("one".utf8)), f2 = try a.seal(Data("two".utf8))
        _ = try b.open(f1); _ = try b.open(f2)
        XCTAssertThrowsError(try b.open(f1)) { XCTAssertEqual($0 as? MeshSession.Failure, .replayed) }
    }

    func testNewNoncesMakeNewKeys() throws {
        let a = MeshIdentity.random(name: "A"), b = MeshIdentity.random(name: "B")
        let n1 = MeshSession.nonce(), n2 = MeshSession.nonce(), n3 = MeshSession.nonce()
        var old = try MeshSession(mine: a.key, theirs: b.publicKey, myNonce: n1, theirNonce: n2, initiator: true)
        var fresh = try MeshSession(mine: b.key, theirs: a.publicKey, myNonce: n3, theirNonce: n1, initiator: false)
        // A frame recorded from an earlier connection doesn't open in a new one.
        XCTAssertThrowsError(try fresh.open(try old.seal(Data("old".utf8))))
    }

    func testAnotherKeyCantRead() throws {
        let a = MeshIdentity.random(name: "A"), b = MeshIdentity.random(name: "B"), eve = MeshIdentity.random(name: "E")
        let na = MeshSession.nonce(), nb = MeshSession.nonce()
        var sa = try MeshSession(mine: a.key, theirs: b.publicKey, myNonce: na, theirNonce: nb, initiator: true)
        var se = try MeshSession(mine: eve.key, theirs: a.publicKey, myNonce: nb, theirNonce: na, initiator: false)
        XCTAssertThrowsError(try se.open(try sa.seal(Data("secret".utf8))))
    }

    func testOfferRoundTripsThroughTheQR() {
        let me = MeshIdentity.random(name: "Erik's Mac mini")
        let o = MeshOffer.make(me, lan: ["192.168.1.4:5000", "127.0.0.1:5000"], url: "https://a-b-c.trycloudflare.com")
        let p = MeshOffer.parse(o.uri)
        XCTAssertEqual(p?.id, o.id)
        XCTAssertEqual(p?.name, "Erik's Mac mini")
        XCTAssertEqual(p?.publicKey, o.publicKey)
        XCTAssertEqual(p?.secret, o.secret)
        XCTAssertEqual(p?.lan, o.lan)
        XCTAssertEqual(p?.url, o.url)
        // The typed code isn't in the QR.
        XCTAssertEqual(p?.code, "")
        XCTAssertFalse(o.uri.contains(o.code))
        XCTAssertEqual(o.code.count, 6)
    }

    func testBadOffersDontParse() {
        XCTAssertNil(MeshOffer.parse("https://example.com/pair?i=x"))
        XCTAssertNil(MeshOffer.parse("pitwall://pair?i=m-1&k=short&s=short"))
        XCTAssertNil(MeshOffer.parse("pitwall://other?i=m-1"))
    }

    func testProofNeedsTheSecretAndBothKeys() {
        let hub = MeshIdentity.random(name: "H"), joiner = MeshIdentity.random(name: "J"), eve = MeshIdentity.random(name: "E")
        let nh = MeshSession.nonce(), nj = MeshSession.nonce()
        let proof = MeshProof.make(key: "secret", hub: hub.publicKey, joiner: joiner.publicKey, hubNonce: nh, joinerNonce: nj)
        XCTAssertTrue(MeshProof.check(proof, key: "secret", hub: hub.publicKey, joiner: joiner.publicKey, hubNonce: nh, joinerNonce: nj))
        XCTAssertFalse(MeshProof.check(proof, key: "other", hub: hub.publicKey, joiner: joiner.publicKey, hubNonce: nh, joinerNonce: nj))
        XCTAssertFalse(MeshProof.check(proof, key: "secret", hub: eve.publicKey, joiner: joiner.publicKey, hubNonce: nh, joinerNonce: nj))
        XCTAssertFalse(MeshProof.check(proof, key: "secret", hub: hub.publicKey, joiner: joiner.publicKey, hubNonce: nj, joinerNonce: nh))
    }

    func testFingerprintIsTheSameOnBothSides() {
        let a = MeshIdentity.random(name: "A"), b = MeshIdentity.random(name: "B")
        XCTAssertEqual(MeshProof.fingerprint(a.publicKey, b.publicKey), MeshProof.fingerprint(b.publicKey, a.publicKey))
        XCTAssertEqual(MeshProof.fingerprint(a.publicKey, b.publicKey).count, 4)
    }

    func testJSONValueFromAny() {
        let v = JSONValue(any: ["a": 1, "b": true, "c": ["x", 2.5], "d": NSNull()] as [String: Any])
        guard case .object(let o) = v else { return XCTFail() }
        XCTAssertEqual(o["a"], .number(1))
        XCTAssertEqual(o["b"], .bool(true))
        XCTAssertEqual(o["c"], .array([.string("x"), .number(2.5)]))
        XCTAssertEqual(o["d"], .null)
    }
}
