import Foundation
import Network
import AppKit
import CryptoKit

// MARK: - Connected Macs
//
// One Mac is the hub (it has the Telegram bot and the tunnel); the others
// are satellites that dial it: directly on the same network (Bonjour), else
// through the hub's tunnel. A satellite that lost the hub's address reads it
// from the bot's menu button, which the hub keeps pointed at its tunnel.

struct MeshPeer: Codable, Identifiable, Equatable {
    enum Role: String, Codable { case hub, satellite }
    /// What that Mac may do here (enforced from phase 2 on).
    enum Level: String, Codable, CaseIterable { case see, talk, full }
    var id: String
    var name: String
    var publicKey: String
    /// Their role from where we stand.
    var role: Role
    var level: Level = .talk
    var pairedAt = Date()
    var lastSeen: Date?
    /// A hub's last known address (its tunnel, or its Mini App server in tests).
    var hubURL: String?
}

/// What a Mac shows the others: its workspaces and how busy they are.
struct MeshDigest: Codable, Equatable {
    struct Space: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        var color: Int
        var agents: Int
        var working: Int
        var needs: Int
    }
    var id: String
    var name: String
    var version: String
    var spaces: [Space]
}

/// Another Mac as the UI shows it.
struct MeshMac: Identifiable, Equatable {
    var id: String
    var name: String
    var online: Bool
    var via: String?
    var isHub: Bool
    var level: MeshPeer.Level?
    var lastSeen: Date?
    var spaces: [MeshDigest.Space]
}

private struct MeshFile: Codable {
    var id: String
    var peers: [MeshPeer] = []
    /// Satellites: the hub's bot chat, to read its menu button.
    var hubChat: String?
}

final class Mesh: ObservableObject {
    static let shared = Mesh()

    enum Pairing: Equatable {
        case idle
        case working(String)
        case done(name: String, fingerprint: String)
        case failed(String)
    }

    @Published private(set) var peers: [MeshPeer] = []
    @Published private(set) var macs: [MeshMac] = []
    /// This Mac's invitation while joining.
    @Published private(set) var offer: MeshOffer?
    @Published private(set) var pairing: Pairing = .idle
    /// Macs on this network that are offering to join (for the PIN).
    @Published private(set) var nearby: [(id: String, name: String)] = []
    /// The hub panel ("Add a Mac") is open: browse for nearby offers.
    @Published var adding = false { didSet { refreshActivity() } }
    @Published private(set) var hubStatus: String = ""
    /// Joining: the temporary tunnel is on its way (its address takes up to a minute).
    var joinTunnelStarting: Bool { joinTunnel != nil && offer?.url == nil }

    private(set) var me: MeshIdentity!
    private var file = MeshFile(id: "")
    private let listener = MeshListener()
    private let browser = MeshBrowser()
    private var found: [MeshBrowser.Found] = []
    private var conns: [Conn] = []
    private var digests: [String: MeshDigest] = [:]
    private var otherMacs: [MeshDigest] = []
    private var otherOnline: [String: Bool] = [:]
    private var lastDigest: MeshDigest?
    private var timer: Timer?
    private var joinTunnel: MiniAppTunnel?
    private var dialing = false
    private var dialFailures = 0
    private var dialTimer: Timer?
    private var started = false
    private var proofFailures = 0

    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private var isTest: Bool { env["PITWALL_HOME"]?.isEmpty == false }
    /// Test instances only see test instances (and the real app only real ones).
    private var ring: String { env["PITWALL_MESH_RING"] ?? (isTest ? "test" : "pitwall") }
    private var useBonjour: Bool { env["PITWALL_MESH_NO_LAN"] != "1" }
    var hub: MeshPeer? { peers.first { $0.role == .hub } }
    var isSatellite: Bool { hub != nil }
    var satellites: [MeshPeer] { peers.filter { $0.role == .satellite } }
    var fingerprint: String { me.map { MeshProof.fingerprint($0.publicKey, $0.publicKey) } ?? "" }

    private static var fileURL: URL { PitwallPaths.support.appendingPathComponent("mesh.json") }

    // MARK: Start

    func start() {
        guard !started else { return }
        started = true
        load()
        refreshActivity()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func shutdown() {
        conns.forEach { $0.link.close() }
        joinTunnel?.stop()
        listener.stop(); browser.stop()
    }

    private func load() {
        if let d = try? Data(contentsOf: Self.fileURL), let f = try? JSONDecoder().decode(MeshFile.self, from: d) { file = f }
        if file.id.isEmpty { file.id = "m-" + UUID().uuidString.prefix(8).lowercased() }
        let key: Curve25519.KeyAgreement.PrivateKey
        if let raw = Secrets.get("mesh-key").flatMap(MeshB64.decode), let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) {
            key = k
        } else {
            key = .init()
            Secrets.set("mesh-key", MeshB64.encode(key.rawRepresentation))
        }
        let name = env["PITWALL_MESH_NAME"] ?? Host.current().localizedName ?? "Mac"
        me = MeshIdentity(id: file.id, name: name, key: key)
        peers = file.peers
        save()
    }

    private func save() {
        file.peers = peers
        try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(file) { try? d.write(to: Self.fileURL, options: .atomic) }
    }

    /// The listener and browser run only once there's something to do, so the
    /// Local Network prompt appears when you first pair, not at launch.
    private func refreshActivity() {
        guard started else { return }
        let active = !peers.isEmpty || offer != nil || adding
        if active, listener.port == 0 {
            listener.onLink = { [weak self] l in self?.accept(l) }
            listener.start(name: "\(me.name) · \(me.id)", txt: txt, bonjour: useBonjour) { [weak self] port in
                guard let self else { return }
                if port == nil { self.hubStatus = "Couldn't listen for other Macs" }
                self.listener.update(name: "\(self.me.name) · \(self.me.id)", txt: self.txt)
                MiniApp.shared.server.meshPort = self.listener.port
                self.offerChanged()
                self.dialHub()
            }
        } else if !active, listener.port != 0 {
            listener.stop()
        }
        if active, useBonjour {
            browser.onChange = { [weak self] f in self?.found = f; self?.foundChanged() }
            browser.start()
        } else {
            browser.stop(); found = []; nearby = []
        }
        MiniApp.shared.server.meshPort = listener.port
        DispatchQueue.main.async { MiniApp.shared.sync() }
        rebuildMacs()
    }

    /// Bonjour announces where to dial: dialing the service itself doesn't carry WebSockets.
    private var txt: [String: String] {
        ["id": me.id, "ring": ring, "join": offer == nil ? "0" : "1", "v": "1", "port": String(listener.port),
         "ips": Self.lanAddresses(includeLoopback: isTest).joined(separator: ",")]
    }

    /// ws://ip:port/mesh/ws for each address a Bonjour record names.
    private static func targets(_ f: MeshBrowser.Found) -> [(NWEndpoint, Bool, String)] {
        guard let port = f.txt["port"], port != "0" else { return [] }
        return (f.txt["ips"] ?? "").split(separator: ",").compactMap { URL(string: "ws://\($0):\(port)/mesh/ws").map { (NWEndpoint.url($0), false, "lan") } }
    }

    /// The hub needs its tunnel while it has satellites.
    var wantsTunnel: Bool { !isSatellite && !satellites.isEmpty }

    // MARK: Joining (the new Mac)

    func startJoining() {
        guard !isSatellite else { pairing = .failed("This Mac is already connected to \(hub?.name ?? "a hub")."); return }
        offer = MeshOffer.make(me, lan: [], url: nil)
        pairing = .idle
        proofFailures = 0
        refreshActivity()
        offerChanged()
        // Away from the hub's network the hub needs a way in: a short-lived tunnel.
        if !isTest || env["PITWALL_MINIAPP_TUNNEL"] == "1" {
            let t = MiniAppTunnel(pidName: "mesh-join-tunnel.pid")
            joinTunnel = t
            waitForPort { [weak self] port in
                t.start(port: port) { r in
                    guard let self, self.offer != nil, case .success(let u) = r else { return }
                    self.offer?.url = u.absoluteString
                }
            }
        }
        let exp = offer!.expires
        DispatchQueue.main.asyncAfter(deadline: .now() + exp.timeIntervalSinceNow + 0.5) { [weak self] in
            guard let self, let o = self.offer, o.expires == exp else { return }
            self.cancelJoining(why: "The code expired.")
        }
    }

    func cancelJoining(why: String? = nil) {
        offer = nil
        joinTunnel?.stop(); joinTunnel = nil
        if let why { pairing = .failed(why) }
        listener.update(name: "\(me.name) · \(me.id)", txt: txt)
        refreshActivity()
    }

    private func waitForPort(_ then: @escaping (UInt16) -> Void) {
        if listener.port != 0 { then(listener.port); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.waitForPort(then) }
    }

    private func offerChanged() {
        guard offer != nil, listener.port != 0 else { return }
        offer?.lan = Self.lanAddresses(includeLoopback: isTest).map { "\($0):\(listener.port)" }
        listener.update(name: "\(me.name) · \(me.id)", txt: txt)
    }

    static func lanAddresses(includeLoopback: Bool) -> [String] {
        var out: [String] = includeLoopback ? ["127.0.0.1"] : []
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0, let first = ifs else { return out }
        defer { freeifaddrs(ifs) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (i.ifa_flags & UInt32(IFF_UP)) != 0,
                  (i.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: host))
            }
        }
        return out
    }

    // MARK: Adding (the hub)

    /// A scanned QR (from the Mini App or pasted).
    func pair(uri: String) -> String? {
        guard !isSatellite else { return "This Mac is connected to \(hub?.name ?? "a hub"); add Macs from there." }
        guard let o = MeshOffer.parse(uri) else { return "That isn't a Pitwall pairing code." }
        guard !o.expired else { return "That code expired. Make a new one on the other Mac." }
        guard o.id != me.id else { return "That's this Mac's own code." }
        pairing = .working(o.name)
        var targets: [(NWEndpoint, Bool, String)] = o.lan.compactMap { hp in
            URL(string: "ws://\(hp)/mesh/ws").map { (NWEndpoint.url($0), false, "lan") }
        }
        if let u = o.url.flatMap(URL.init(string:)).flatMap(MeshLink.url) { targets.append((u, true, "tunnel")) }
        refreshActivity()
        tryPair(targets, expect: o.publicKey, key: o.secret, name: o.name)
        return nil
    }

    /// The 6 digits typed for a Mac on this network.
    func pair(nearby id: String, code: String) -> String? {
        guard !isSatellite else { return "This Mac is connected to a hub; add Macs from there." }
        guard let f = found.first(where: { $0.txt["id"] == id && $0.txt["join"] == "1" && $0.txt["ring"] == ring }) else { return "That Mac isn't offering to join any more." }
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return "The code has 6 digits." }
        pairing = .working(f.service.components(separatedBy: " · ").first ?? "Mac")
        tryPair(Self.targets(f), expect: nil, key: digits, name: f.service.components(separatedBy: " · ").first ?? "Mac")
        return nil
    }

    private func tryPair(_ targets: [(NWEndpoint, Bool, String)], expect: String?, key: String, name: String) {
        guard let (ep, tls, via) = targets.first else {
            if case .working = pairing { pairing = .failed("Couldn't reach \(name). Same Wi-Fi, or wait for its tunnel and scan again.") }
            return
        }
        let link = MeshLink(to: ep, tls: tls, via: via)
        let c = Conn(link: link, mode: .pairing(expect: expect, key: key))
        add(c)
        var settled = false
        c.onFail = { [weak self] why in
            guard let self, !settled else { return }
            settled = true
            if why == "refused" { self.pairing = .failed(c.refusal ?? "\(name) refused the code.") }
            else { self.tryPair(Array(targets.dropFirst()), expect: expect, key: key, name: name) }
        }
        c.onPaired = { settled = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak c] in
            guard let c, c.session == nil else { return }
            c.link.close()
        }
        link.start()
    }

    /// A problem to show where pairing happens.
    func note(_ e: String) { pairing = .failed(e) }
    func clearNote() { if case .working = pairing { return }; pairing = .idle }

    // MARK: Removing

    func remove(_ id: String) {
        for c in conns where c.peerID == id { c.sendBox(["op": "bye"]); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { c.link.close() } }
        peers.removeAll { $0.id == id }
        digests[id] = nil
        if hub == nil { Secrets.set("mesh-hub-bot", nil); file.hubChat = nil; otherMacs = [] }
        save()
        refreshActivity()
        broadcastMacs()
    }

    func setLevel(_ id: String, _ level: MeshPeer.Level) {
        guard let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].level = level
        save()
        rebuildMacs()
    }

    // MARK: Connections

    final class Conn {
        enum Mode { case accepted, dialHub, pairing(expect: String?, key: String) }
        let link: MeshLink
        let mode: Mode
        var peerID: String?
        var peerPub: String?
        var session: MeshSession?
        let nonce = MeshSession.nonce()
        var theirNonce = Data()
        var helloSent = false
        var refusal: String?
        var pairOffer = false
        var onFail: ((String) -> Void)?
        var onPaired: (() -> Void)?
        init(link: MeshLink, mode: Mode) { self.link = link; self.mode = mode }

        func sendBox(_ obj: [String: Any]) {
            guard var s = session, let d = try? JSONSerialization.data(withJSONObject: obj), let sealed = try? s.seal(d) else { return }
            session = s
            link.send(["t": "box", "d": MeshB64.encode(sealed)])
        }
    }

    private func add(_ c: Conn) {
        conns.append(c)
        c.link.onReady = { [weak self, weak c] in
            guard let self, let c, c.link.initiator else { return }
            var hello = self.hello(c)
            if case .pairing = c.mode { hello["pair"] = true }
            c.link.send(hello)
            c.helloSent = true
        }
        c.link.onText = { [weak self, weak c] s in
            guard let self, let c else { return }
            self.received(s, on: c)
        }
        c.link.onClose = { [weak self, weak c] why in
            guard let self, let c else { return }
            self.conns.removeAll { $0 === c }
            if let id = c.peerID, c.session != nil, let i = self.peers.firstIndex(where: { $0.id == id }) {
                self.peers[i].lastSeen = Date()
                self.save()
            }
            c.onFail?(c.refusal != nil ? "refused" : why)
            self.rebuildMacs()
            self.broadcastMacs()
            if case .accepted = c.mode, c.peerID == self.hub?.id { self.dialHub(soon: true) }
            if case .dialHub = c.mode { self.dialing = false; self.dialHub(soon: true) }
        }
    }

    private func hello(_ c: Conn) -> [String: Any] {
        ["t": "hello", "v": 1, "id": me.id, "name": me.name, "pub": me.publicKey, "nonce": MeshB64.encode(c.nonce), "ring": ring]
    }

    private func accept(_ link: MeshLink) {
        let c = Conn(link: link, mode: .accepted)
        add(c)
        link.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak c] in
            guard let c, c.session == nil else { return }
            c.link.close()
        }
    }

    private func refuse(_ c: Conn, _ why: String) {
        c.link.send(["t": "refused", "why": why])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { c.link.close() }
    }

    private func received(_ s: String, on c: Conn) {
        guard let d = s.data(using: .utf8), let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let t = m["t"] as? String else { return }
        switch t {
        case "hello": hello(m, on: c)
        case "refused":
            c.refusal = m["why"] as? String ?? "Refused"
            if case .dialHub = c.mode { hubStatus = c.refusal! }
            c.link.close()
        case "pair": pairProof(m, on: c)
        case "paired": paired(on: c)
        case "box":
            guard var sess = c.session, let raw = (m["d"] as? String).flatMap(MeshB64.decode), let plain = try? sess.open(raw),
                  let obj = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else { c.link.close(); return }
            c.session = sess
            op(obj, on: c)
        default: break
        }
    }

    private func hello(_ m: [String: Any], on c: Conn) {
        guard (m["v"] as? Int) == 1, let id = m["id"] as? String, let pub = m["pub"] as? String,
              let nonce = (m["nonce"] as? String).flatMap(MeshB64.decode), nonce.count == 16 else { refuse(c, "Update Pitwall on both Macs."); return }
        guard (m["ring"] as? String) == ring else { refuse(c, "Not the same kind of Pitwall."); return }
        c.theirNonce = nonce
        let name = m["name"] as? String ?? "Mac"
        switch c.mode {
        case .accepted:
            if m["pair"] as? Bool == true {
                guard let o = offer, !o.expired else { refuse(c, "This Mac isn't offering to join right now."); return }
                c.pairOffer = true
                c.peerID = id; c.peerPub = pub
                c.link.send(hello(c))
                return
            }
            guard let p = peers.first(where: { $0.id == id }), p.publicKey == pub else { refuse(c, "This Mac doesn't know yours. Pair them again."); return }
            c.peerID = id; c.peerPub = pub
            c.link.send(hello(c))
            establish(c)
        case .dialHub:
            guard let h = hub, h.id == id, h.publicKey == pub else { refuse(c, "That isn't your hub."); return }
            c.peerID = id; c.peerPub = pub
            establish(c)
        case .pairing(let expect, let key):
            if let expect, expect != pub { refuse(c, "That isn't the Mac you scanned."); return }
            c.peerID = id; c.peerPub = pub
            let proof = MeshProof.make(key: key, hub: me.publicKey, joiner: pub, hubNonce: c.nonce, joinerNonce: nonce)
            c.link.send(["t": "pair", "proof": proof, "name": me.name])
            pendingNames[id] = name
        }
    }

    private var pendingNames: [String: String] = [:]

    /// The joiner checks the hub's proof: the QR secret, else the typed code.
    private func pairProof(_ m: [String: Any], on c: Conn) {
        guard c.pairOffer, let o = offer, let hubPub = c.peerPub, let id = c.peerID, let proof = m["proof"] as? String else { c.link.close(); return }
        let ok = [o.secret, o.code].contains { MeshProof.check(proof, key: $0, hub: hubPub, joiner: me.publicKey, hubNonce: c.theirNonce, joinerNonce: c.nonce) }
        guard ok else {
            proofFailures += 1
            refuse(c, "Wrong code.")
            if proofFailures >= 5 { cancelJoining(why: "Too many wrong codes; make a new one.") }
            return
        }
        let name = m["name"] as? String ?? "Mac"
        peers.removeAll { $0.id == id }
        peers.append(MeshPeer(id: id, name: name, publicKey: hubPub, role: .hub))
        save()
        c.link.send(["t": "paired"])
        establish(c)
        pairing = .done(name: name, fingerprint: MeshProof.fingerprint(hubPub, me.publicKey))
        cancelJoining()
    }

    /// The hub: the joiner took the proof.
    private func paired(on c: Conn) {
        guard case .pairing = c.mode, let id = c.peerID, let pub = c.peerPub else { return }
        let name = pendingNames[id] ?? "Mac"
        peers.removeAll { $0.id == id }
        peers.append(MeshPeer(id: id, name: name, publicKey: pub, role: .satellite))
        save()
        establish(c)
        var welcome: [String: Any] = ["op": "welcome"]
        if let u = hubURL { welcome["url"] = u }
        if let tok = TelegramChannel.token, let chat = AwayRelay.shared.config.telegram.chatID { welcome["bot"] = tok; welcome["chat"] = chat }
        c.sendBox(welcome)
        pairing = .done(name: name, fingerprint: MeshProof.fingerprint(me.publicKey, pub))
        c.onPaired?()
        refreshActivity()
    }

    private func establish(_ c: Conn) {
        guard let pub = c.peerPub, let s = try? MeshSession(mine: me.key, theirs: pub, myNonce: c.nonce, theirNonce: c.theirNonce, initiator: c.link.initiator) else {
            c.link.close(); return
        }
        c.session = s
        // One live connection per Mac: the newest wins.
        for o in conns where o !== c && o.peerID == c.peerID && o.session != nil { o.link.close() }
        if let i = peers.firstIndex(where: { $0.id == c.peerID }) { peers[i].lastSeen = Date(); peers[i].name = pendingNames[c.peerID!] ?? peers[i].name }
        if c.peerID == hub?.id { dialFailures = 0; hubStatus = "" }
        lastDigest = nil
        tick()
        rebuildMacs()
        broadcastMacs()
    }

    private func op(_ m: [String: Any], on c: Conn) {
        guard let id = c.peerID else { return }
        switch m["op"] as? String {
        case "welcome":
            guard let i = peers.firstIndex(where: { $0.id == id && $0.role == .hub }) else { return }
            if let u = m["url"] as? String { peers[i].hubURL = u }
            if let b = m["bot"] as? String { Secrets.set("mesh-hub-bot", b); file.hubChat = m["chat"] as? String }
            save()
        case "url":
            guard let i = peers.firstIndex(where: { $0.id == id && $0.role == .hub }), let u = m["url"] as? String else { return }
            peers[i].hubURL = u
            save()
        case "digest":
            guard let d = (m["digest"] as? [String: Any]).flatMap(Self.decode(MeshDigest.self)) else { return }
            digests[id] = d
            if let i = peers.firstIndex(where: { $0.id == id }), peers[i].name != d.name { peers[i].name = d.name; save() }
            rebuildMacs()
            broadcastMacs()
        case "macs":
            // Only the hub speaks for the other Macs.
            guard id == hub?.id, let list = m["macs"] as? [[String: Any]] else { return }
            otherMacs = list.compactMap { ($0["digest"] as? [String: Any]).flatMap(Self.decode(MeshDigest.self)) }
            otherOnline = Dictionary(list.compactMap { o in (o["digest"] as? [String: Any])?["id"].flatMap { $0 as? String }.map { ($0, o["online"] as? Bool ?? false) } }, uniquingKeysWith: { a, _ in a })
            rebuildMacs()
        case "bye":
            let who = peers.first { $0.id == id }?.name ?? "the other Mac"
            peers.removeAll { $0.id == id }
            digests[id] = nil
            if hub == nil { Secrets.set("mesh-hub-bot", nil); file.hubChat = nil; otherMacs = [] }
            save()
            hubStatus = "Removed by \(who)"
            c.link.close()
            refreshActivity()
        default: break
        }
    }

    private static func decode<T: Decodable>(_ t: T.Type) -> ([String: Any]) -> T? {
        { o in (try? JSONSerialization.data(withJSONObject: o)).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    }

    private func live(_ id: String) -> Conn? { conns.first { $0.peerID == id && $0.session != nil } }

    // MARK: Satellite: reaching the hub

    private var hubURL: String? {
        if case .live(let u) = MiniApp.shared.status { return u.absoluteString }
        return nil
    }

    /// Bonjour first, then the last address, then the bot's menu button.
    func dialHub(soon: Bool = false) {
        guard started, let h = hub, live(h.id) == nil, !dialing else { return }
        if soon {
            dialTimer?.invalidate()
            let wait = min(2.0 * pow(2, Double(min(dialFailures, 5))), 60)
            dialTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in self?.dialHub() }
            return
        }
        var targets: [(NWEndpoint, Bool, String)] = []
        if let f = found.first(where: { $0.txt["id"] == h.id && $0.txt["ring"] == ring }) { targets += Self.targets(f) }
        if let u = h.hubURL.flatMap(URL.init(string:)).flatMap(MeshLink.url) {
            targets.append((u, h.hubURL!.hasPrefix("https"), "tunnel"))
        }
        dialing = true
        dial(targets) { [weak self] ok in
            guard let self else { return }
            if ok { return }
            self.rediscover { changed in
                self.dialing = false
                self.dialFailures += 1
                if changed { self.dialFailures = 0; self.dialHub() } else {
                    self.hubStatus = "Can't reach \(h.name)"
                    self.dialHub(soon: true)
                }
            }
        }
    }

    private func dial(_ targets: [(NWEndpoint, Bool, String)], done: @escaping (Bool) -> Void) {
        guard let (ep, tls, via) = targets.first else { done(false); return }
        let c = Conn(link: MeshLink(to: ep, tls: tls, via: via), mode: .dialHub)
        var settled = false
        add(c)
        let next = { [weak self] in
            guard !settled else { return }
            settled = true
            self?.dial(Array(targets.dropFirst()), done: done)
        }
        // A link that dies before it's established moves on to the next address.
        let close = c.link.onClose
        c.link.onClose = { [weak self] why in
            let wasLive = c.session != nil
            if !wasLive {
                self?.conns.removeAll { $0 === c }
                next()
            } else { close?(why) }
        }
        c.link.onReady = { [weak self] in
            guard let self else { return }
            c.link.send(self.hello(c)); c.helloSent = true
        }
        let prevText = c.link.onText
        c.link.onText = { s in
            prevText?(s)
            if c.session != nil, !settled { settled = true; done(true) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { if c.session == nil { c.link.close() } }
        c.link.start()
    }

    /// The hub keeps the bot's menu button pointed at its tunnel; read it.
    private func rediscover(_ done: @escaping (Bool) -> Void) {
        guard let tok = Secrets.get("mesh-hub-bot"), let chat = file.hubChat,
              var c = URLComponents(string: (isTest ? env["PITWALL_TELEGRAM_API"] : nil) ?? "https://api.telegram.org") else { done(false); return }
        c.path += "/bot\(tok)/getChatMenuButton"
        guard let u = c.url else { done(false); return }
        // Read-only: a satellite never calls getUpdates (that would take the hub's messages).
        var r = URLRequest(url: u, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["chat_id": chat])
        URLSession.shared.dataTask(with: r) { [weak self] d, _, _ in
            let url = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .flatMap { $0["result"] as? [String: Any] }.flatMap { $0["web_app"] as? [String: Any] }.flatMap { $0["url"] as? String }
            DispatchQueue.main.async {
                guard let self, let url, let i = self.peers.firstIndex(where: { $0.role == .hub }), self.peers[i].hubURL != url else { done(false); return }
                self.peers[i].hubURL = url
                self.save()
                done(true)
            }
        }.resume()
    }

    private func foundChanged() {
        nearby = found.filter { $0.txt["join"] == "1" && $0.txt["ring"] == ring && $0.txt["id"] != me.id }
            .map { (id: $0.txt["id"] ?? "", name: $0.service.components(separatedBy: " · ").first ?? "Mac") }
        if let h = hub, live(h.id) == nil, found.contains(where: { $0.txt["id"] == h.id }) { dialFailures = 0; dialHub() }
    }

    // MARK: Presence

    private func tick() {
        guard me != nil else { return }
        let d = Self.digest(me)
        // Hub: its tunnel address may have changed.
        if !isSatellite, let u = hubURL, u != lastURL {
            lastURL = u
            for p in satellites { live(p.id)?.sendBox(["op": "url", "url": u]) }
        }
        guard d != lastDigest else { return }
        lastDigest = d
        guard let obj = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) else { return }
        for c in conns where c.session != nil { c.sendBox(["op": "digest", "digest": obj]) }
        broadcastMacs()
    }
    private var lastURL: String?

    static func digest(_ me: MeshIdentity) -> MeshDigest {
        let spaces = Store.shared.boards.map { b -> MeshDigest.Space in
            let agents = b.tiles.filter { $0.kind == .agent }
            let chats = b.harness?.sessions ?? []
            return MeshDigest.Space(id: b.id, name: b.name, color: b.colorIndex, agents: agents.count + (b.harness?.agents.count ?? 0),
                                    working: agents.filter { $0.state == .working }.count + chats.filter { $0.state == .working }.count,
                                    needs: agents.filter { $0.state == .waiting }.count + chats.filter { $0.state == .waiting }.count)
        }
        return MeshDigest(id: me.id, name: me.name, version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "", spaces: spaces)
    }

    /// The hub tells each satellite about every other Mac (itself included).
    private func broadcastMacs() {
        guard !isSatellite, me != nil else { return }
        let mine = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.digest(me)))) ?? [:]
        for p in satellites {
            guard let c = live(p.id) else { continue }
            var list: [[String: Any]] = [["digest": mine, "online": true, "hub": true]]
            for o in satellites where o.id != p.id {
                guard let d = digests[o.id], let obj = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) else { continue }
                list.append(["digest": obj, "online": live(o.id) != nil])
            }
            c.sendBox(["op": "macs", "macs": list])
        }
    }

    private func rebuildMacs() {
        var out: [MeshMac] = []
        if let h = hub {
            let c = live(h.id)
            let d = digests[h.id] ?? otherMacs.first { $0.id == h.id }
            out.append(MeshMac(id: h.id, name: d?.name ?? h.name, online: c != nil, via: c?.link.via, isHub: true, level: h.level,
                               lastSeen: h.lastSeen, spaces: d?.spaces ?? []))
            for d in otherMacs where d.id != h.id && d.id != me.id {
                out.append(MeshMac(id: d.id, name: d.name, online: otherOnline[d.id] ?? false, via: "via \(h.name)", isHub: false, level: nil, lastSeen: nil, spaces: d.spaces))
            }
        } else {
            for p in satellites {
                let c = live(p.id)
                out.append(MeshMac(id: p.id, name: digests[p.id]?.name ?? p.name, online: c != nil, via: c?.link.via, isHub: false, level: p.level,
                                   lastSeen: p.lastSeen, spaces: digests[p.id]?.spaces ?? []))
            }
        }
        if out != macs { macs = out }
    }

    // MARK: Status (tests and the CLI)

    func status() -> [String: Any] {
        var o: [String: Any] = ["id": me.id, "name": me.name, "role": isSatellite ? "satellite" : (satellites.isEmpty ? "alone" : "hub"),
                                "listening": Int(listener.port), "fingerprint": fingerprint, "hubStatus": hubStatus]
        o["macs"] = macs.map { m -> [String: Any] in
            ["id": m.id, "name": m.name, "online": m.online, "via": m.via ?? "", "hub": m.isHub, "level": m.level?.rawValue ?? "",
             "spaces": m.spaces.map { ["id": $0.id, "name": $0.name, "agents": $0.agents, "working": $0.working, "needs": $0.needs] }]
        }
        o["peers"] = peers.map { ["id": $0.id, "name": $0.name, "role": $0.role.rawValue, "level": $0.level.rawValue, "hubURL": $0.hubURL ?? ""] }
        if let off = offer { o["offer"] = ["uri": off.uri, "code": off.code, "url": off.url ?? "", "lan": off.lan] }
        o["nearby"] = nearby.map { ["id": $0.id, "name": $0.name] }
        switch pairing {
        case .idle: o["pairing"] = "idle"
        case .working(let n): o["pairing"] = "working: \(n)"
        case .done(let n, let f): o["pairing"] = "done: \(n) \(f)"
        case .failed(let e): o["pairing"] = "failed: \(e)"
        }
        return o
    }
}
