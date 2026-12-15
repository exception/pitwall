import Foundation
import Network
import CryptoKit

/// Pitwall's MCP tools for agents that aren't on this Mac (Codex on Windows,
/// for example): `https://<address>/mcp`, Streamable HTTP with a bearer token
/// per client. Each client gets its own `pitwall mcp` helper, told who it
/// serves and what it may do, so the tools are the same code as on the Mac.
final class RemoteMCP: ObservableObject {
    static let shared = RemoteMCP()

    struct Client: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        /// SHA-256 of the token; the token itself is shown once.
        var tokenHash: String
        var level: MeshPeer.Level
        var created = Date()
        var lastUsed: Date?
    }

    @Published private(set) var clients: [Client] = []
    private var helpers: [String: Helper] = [:]
    /// Tiles each client has messaged: those agents may reply to it.
    private var talked: [String: Set<String>] = [:]

    private static var fileURL: URL { PitwallPaths.support.appendingPathComponent("remote-clients.json") }

    init() {
        if let d = try? Data(contentsOf: Self.fileURL), let c = try? JSONDecoder().decode([Client].self, from: d) { clients = c }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(clients) {
            try? d.write(to: Self.fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fileURL.path)
        }
        DispatchQueue.main.async { MiniApp.shared.sync() }
    }

    /// The tunnel runs while there's a client to serve.
    var wantsTunnel: Bool { !clients.isEmpty }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A new client; returns its token (shown once).
    func add(name: String, level: MeshPeer.Level) -> (Client, String) {
        let token = "pw_" + MeshB64.encode(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        let c = Client(id: "r-" + UUID().uuidString.prefix(8).lowercased(), name: name.isEmpty ? "Remote agent" : name,
                       tokenHash: Self.hash(token), level: level)
        clients.append(c)
        save()
        return (c, token)
    }

    func remove(_ id: String) {
        clients.removeAll { $0.id == id }
        helpers.removeValue(forKey: id)?.stop()
        save()
    }

    func setLevel(_ id: String, _ level: MeshPeer.Level) {
        guard let i = clients.firstIndex(where: { $0.id == id }) else { return }
        clients[i].level = level
        // The next call starts a helper with the new tool set.
        helpers.removeValue(forKey: id)?.stop()
        save()
    }

    func client(_ id: String) -> Client? { clients.first { $0.id == id } }

    /// Constant-time match of a bearer token.
    func authenticate(_ header: String?) -> Client? {
        guard let h = header, h.lowercased().hasPrefix("bearer ") else { return nil }
        let want = Data(Self.hash(String(h.dropFirst(7)).trimmingCharacters(in: .whitespaces)).utf8)
        return clients.first { c in
            let got = Data(c.tokenHash.utf8)
            return got.count == want.count && zip(got, want).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
        }
    }

    func noteTalked(client: String, tile: String) { talked[client, default: []].insert(tile) }
    func mayReply(from tile: String, to client: String) -> Bool { talked[client]?.contains(tile) == true }

    /// The public address clients should use, if there is one.
    var endpoint: String? {
        if let n = MiniAppTunnel.named { return "https://\(n.host)/mcp" }
        if case .live(let u) = MiniApp.shared.status { return u.appendingPathComponent("mcp").absoluteString }
        return nil
    }

    // MARK: HTTP

    /// One JSON-RPC message (or a batch) from a client; answers it later.
    func handle(_ req: MiniAppServer.Request, _ c: NWConnection, server: MiniAppServer) -> MiniAppServer.Response {
        guard let client = authenticate(req.headers["authorization"]) else {
            return .status(401, "Unknown or missing token. Make one in Pitwall → Settings → Macs → Remote agents.")
        }
        if let i = clients.firstIndex(where: { $0.id == client.id }) {
            if (clients[i].lastUsed.map { Date().timeIntervalSince($0) > 60 } ?? true) { clients[i].lastUsed = Date(); save() }
        }
        switch req.method {
        case "GET": return .status(405, "No server-sent stream; POST JSON-RPC messages.")
        case "DELETE": return .json([:])
        case "POST": break
        default: return .status(405, "POST only")
        }
        guard let msg = try? JSONSerialization.jsonObject(with: req.body) else { return .json(rpcError(nil, -32700, "Parse error"), status: 400) }
        let msgs: [[String: Any]] = (msg as? [[String: Any]]) ?? [(msg as? [String: Any]) ?? [:]]
        let calls = msgs.filter { $0["id"] != nil && $0["method"] != nil }
        let helper = helpers[client.id] ?? start(client)
        helpers[client.id] = helper
        // Notifications and responses: nothing to answer.
        for n in msgs where n["id"] == nil { helper.forward(n, done: nil) }
        guard !calls.isEmpty else { return .status(202, "") }
        var answers: [Any] = []
        let group = DispatchGroup()
        for m in calls {
            group.enter()
            helper.forward(m) { reply in answers.append(reply); group.leave() }
        }
        group.notify(queue: .main) {
            server.reply(c, .json(msg is [Any] ? answers : (answers.first ?? [:])))
        }
        return .deferred
    }

    private func rpcError(_ id: Any?, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    private func start(_ c: Client) -> Helper {
        var env = PitwallEnv.scrubbed(ProcessInfo.processInfo.environment)
        env[PitwallEnv.appSocket] = PitwallPaths.appSocket.path
        env["PITWALL_REMOTE_CLIENT"] = c.id
        env["PITWALL_REMOTE_NAME"] = c.name
        env["PITWALL_REMOTE_LEVEL"] = c.level.rawValue
        let h = Helper(env: env)
        h.start()
        return h
    }

    /// A `pitwall mcp` process: JSON-RPC lines in, lines out. Ids are
    /// renumbered so clients' ids never collide.
    final class Helper {
        private let p = Process()
        private let input = Pipe(), output = Pipe()
        private var waiting: [Int: (Any?, ([String: Any]) -> Void)] = [:]
        private var next = 1
        private var buffer = Data()

        init(env: [String: String]) {
            p.executableURL = URL(fileURLWithPath: Sessions.helperPath)
            p.arguments = ["mcp"]
            p.environment = env
            p.standardInput = input
            p.standardOutput = output
            p.standardError = FileHandle.nullDevice
            p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        }

        func start() {
            output.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                guard !d.isEmpty else { return }
                DispatchQueue.main.async { self?.read(d) }
            }
            p.terminationHandler = { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    for (_, w) in self.waiting { w.1(["jsonrpc": "2.0", "id": w.0 ?? NSNull(), "error": ["code": -32603, "message": "Pitwall's tool server stopped; try again."]]) }
                    self.waiting = [:]
                }
            }
            try? p.run()
        }

        func stop() { if p.isRunning { p.terminate() } }

        func forward(_ m: [String: Any], done: (([String: Any]) -> Void)?) {
            var m = m
            if let done {
                let id = next; next += 1
                waiting[id] = (m["id"], done)
                m["id"] = id
                let original = waiting[id]!.0
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                    guard let w = self?.waiting.removeValue(forKey: id) else { return }
                    w.1(["jsonrpc": "2.0", "id": original ?? NSNull(), "error": ["code": -32603, "message": "Timed out"]])
                }
            }
            guard p.isRunning, var d = try? JSONSerialization.data(withJSONObject: m) else {
                if let done { waiting.removeValue(forKey: next - 1); done(["jsonrpc": "2.0", "id": m["id"] ?? NSNull(), "error": ["code": -32603, "message": "Pitwall's tool server isn't running"]]) }
                return
            }
            d.append(0x0A)
            input.fileHandleForWriting.write(d)
        }

        private func read(_ d: Data) {
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer = Data(buffer[(nl + 1)...])
                guard var obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let id = obj["id"] as? Int, let w = waiting.removeValue(forKey: id) else { continue }
                obj["id"] = w.0 ?? NSNull()
                w.1(obj)
            }
        }
    }
}
