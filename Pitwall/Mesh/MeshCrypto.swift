import Foundation
import CryptoKit

// MARK: - Connected Macs: keys, sessions and pairing offers
//
// Every Mac has a Curve25519 key. Two paired Macs know each other's public
// keys; each connection derives fresh keys from both keys and two random
// nonces, so Cloudflare (which ends TLS on quick tunnels) only sees ciphertext.

enum MeshB64 {
    static func encode(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}

/// This Mac in the mesh.
struct MeshIdentity {
    let id: String
    let name: String
    let key: Curve25519.KeyAgreement.PrivateKey
    var publicKey: String { MeshB64.encode(key.publicKey.rawRepresentation) }

    static func random(name: String) -> MeshIdentity {
        MeshIdentity(id: "m-" + UUID().uuidString.prefix(8).lowercased(), name: name, key: .init())
    }
}

/// One connection's keys. The side that dialed is the initiator; each
/// direction has its own key and a counter, and a frame is accepted once.
struct MeshSession {
    enum Failure: Error, Equatable { case badKey, tampered, replayed }

    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(mine: Curve25519.KeyAgreement.PrivateKey, theirs: String, myNonce: Data, theirNonce: Data, initiator: Bool) throws {
        guard let raw = MeshB64.decode(theirs), let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw),
              let shared = try? mine.sharedSecretFromKeyAgreement(with: pub) else { throw Failure.badKey }
        let salt = initiator ? myNonce + theirNonce : theirNonce + myNonce
        func key(_ dir: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data("pitwall-mesh-v1 \(dir)".utf8), outputByteCount: 32)
        }
        sendKey = key(initiator ? "i>r" : "r>i")
        recvKey = key(initiator ? "r>i" : "i>r")
    }

    /// 8-byte counter, then ChaChaPoly (nonce = counter) ciphertext + tag.
    mutating func seal(_ plain: Data) throws -> Data {
        sent += 1
        var n = Data(count: 12)
        withUnsafeBytes(of: sent.bigEndian) { n.replaceSubrange(4..<12, with: $0) }
        let box = try ChaChaPoly.seal(plain, using: sendKey, nonce: ChaChaPoly.Nonce(data: n))
        return Data(n.suffix(8)) + box.ciphertext + box.tag
    }

    mutating func open(_ raw: Data) throws -> Data {
        let frame = Data(raw)
        guard frame.count >= 8 + 16 else { throw Failure.tampered }
        let ctr = frame.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard ctr > received else { throw Failure.replayed }
        var n = Data(count: 4)
        n.append(frame.prefix(8))
        let body = frame.dropFirst(8)
        guard let box = try? ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: n), ciphertext: body.dropLast(16), tag: body.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: recvKey) else { throw Failure.tampered }
        received = ctr
        return plain
    }

    static func nonce() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }
}

/// A Mac's invitation to join: shown as a QR (with a long secret) and as a
/// 6-digit code for typing on the same network.
struct MeshOffer: Equatable {
    var id: String
    var name: String
    var publicKey: String
    /// 32 random bytes: what the QR carries.
    var secret: String
    /// 6 digits: what a person types.
    var code: String
    /// host:port on the local network.
    var lan: [String]
    /// A temporary tunnel, when the hub may be elsewhere.
    var url: String?
    var expires: Date

    static func make(_ me: MeshIdentity, lan: [String], url: String?, lifetime: TimeInterval = 600) -> MeshOffer {
        MeshOffer(id: me.id, name: me.name, publicKey: me.publicKey,
                  secret: MeshB64.encode(Data((0..<32).map { _ in UInt8.random(in: 0...255) })),
                  code: String(format: "%06d", Int.random(in: 0...999_999)), lan: lan, url: url,
                  expires: Date().addingTimeInterval(lifetime))
    }

    var uri: String {
        var c = URLComponents()
        c.scheme = "pitwall"; c.host = "pair"
        var q = [URLQueryItem(name: "i", value: id), URLQueryItem(name: "n", value: name), URLQueryItem(name: "k", value: publicKey),
                 URLQueryItem(name: "s", value: secret), URLQueryItem(name: "e", value: String(Int(expires.timeIntervalSince1970)))]
        q += lan.map { URLQueryItem(name: "l", value: $0) }
        if let url { q.append(URLQueryItem(name: "u", value: url)) }
        c.queryItems = q
        return c.string ?? ""
    }

    /// What the hub learns from a scanned QR (the code isn't in it; the secret is).
    static func parse(_ s: String) -> MeshOffer? {
        guard let c = URLComponents(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), c.scheme == "pitwall", c.host == "pair" else { return nil }
        let items = c.queryItems ?? []
        func v(_ k: String) -> String? { items.first { $0.name == k }?.value }
        guard let id = v("i"), let key = v("k"), let secret = v("s"), MeshB64.decode(secret)?.count == 32,
              let raw = MeshB64.decode(key), raw.count == 32 else { return nil }
        let exp = v("e").flatMap(Double.init).map { Date(timeIntervalSince1970: $0) } ?? Date().addingTimeInterval(300)
        return MeshOffer(id: id, name: v("n") ?? "Mac", publicKey: key, secret: secret, code: "",
                         lan: items.filter { $0.name == "l" }.compactMap(\.value), url: v("u"), expires: exp)
    }

    var expired: Bool { Date() >= expires }
}

enum MeshProof {
    /// The hub proves it saw the offer: an HMAC over both keys and both
    /// nonces, keyed by the QR secret (or the typed code).
    static func make(key: String, hub: String, joiner: String, hubNonce: Data, joinerNonce: Data) -> String {
        let msg = Data("pitwall-pair-v1|\(hub)|\(joiner)|".utf8) + hubNonce + joinerNonce
        return MeshB64.encode(Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: Data(key.utf8)))))
    }

    static func check(_ proof: String, key: String, hub: String, joiner: String, hubNonce: Data, joinerNonce: Data) -> Bool {
        let want = Data(make(key: key, hub: hub, joiner: joiner, hubNonce: hubNonce, joinerNonce: joinerNonce).utf8)
        let got = Data(proof.utf8)
        return want.count == got.count && zip(want, got).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Four emoji both Macs show, to compare by eye.
    static func fingerprint(_ a: String, _ b: String) -> String {
        let set = Array("🍎🚗🌵🎈🐙🔑🌙⚡️🎲🐝🍀🚀🧊🎧🌋🦊".map(String.init))
        let h = SHA256.hash(data: Data(([a, b].sorted().joined(separator: "|")).utf8))
        return h.prefix(4).map { set[Int($0) % set.count] }.joined()
    }
}
