import Foundation
import Network
import Darwin
import CryptoKit

/// The Telegram Mini App: Pitwall's chats, agents and workspaces on the phone.
/// The app serves it on 127.0.0.1, a Cloudflare quick tunnel gives it an
/// HTTPS address, and the bot's menu button opens it. Only the paired owner
/// gets in: every call carries Telegram's signed init data.
final class MiniApp: ObservableObject {
    static let shared = MiniApp()

    enum Status: Equatable {
        case off
        case starting
        case live(URL)
        case failed(String)
    }
    @Published private(set) var status: Status = .off

    let server = MiniAppServer()
    private let tunnel = MiniAppTunnel()
    private var waiters: [Waiter] = []
    private var timer: Timer?
    private var verified: [String: Date] = [:]

    /// A long poll: the phone's request, held until something changes (or 25 s pass).
    private struct Waiter {
        let c: NWConnection
        let version: String
        let chat: String?
        let deadline: Date
    }

    private var isTestInstance: Bool { ProcessInfo.processInfo.environment["PITWALL_HOME"]?.isEmpty == false }

    // MARK: On and off

    /// Follows the setting and the bot: running only while both are there.
    func sync() {
        // Also while this Mac is a hub with satellites: they reach it through the tunnel.
        let want = (Prefs.shared.miniApp && TelegramChannel.token != nil && AwayRelay.shared.config.telegram.ownerID != nil) || Mesh.shared.wantsTunnel || RemoteMCP.shared.wantsTunnel
        if want, status == .off || isFailed { start() }
        if !want, status != .off { stop() }
    }

    private var isFailed: Bool { if case .failed = status { return true }; return false }

    private func start() {
        status = .starting
        server.handle = { [weak self] req, c in self?.route(req, c) ?? .status(500, "Gone") }
        server.start { [weak self] port in
            guard let self else { return }
            guard let port else { self.status = .failed("Couldn't open a local port"); return }
            self.writeRunInfo(port: port, url: nil)
            if self.isTestInstance, ProcessInfo.processInfo.environment["PITWALL_MINIAPP_TUNNEL"] != "1" {
                // Isolated instances stay local: tests open 127.0.0.1 directly.
                let u = URL(string: "http://127.0.0.1:\(port)/")!
                self.status = .live(u)
                self.writeRunInfo(port: port, url: u)
                // With a fake Bot API, publish it like the tunnel (satellites find the hub there).
                if ProcessInfo.processInfo.environment["PITWALL_TELEGRAM_API"] != nil { self.setMenuButton(u) }
                return
            }
            self.tunnel.start(port: port) { [weak self] result in
                guard let self, self.status != .off else { return }
                switch result {
                case .success(let url):
                    self.status = .live(url)
                    self.writeRunInfo(port: port, url: url)
                    self.setMenuButton(url)
                case .failure(let e):
                    self.status = .failed(e.message)
                }
            }
        }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.answerWaiters() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        if case .live = status, !isTestInstance { clearMenuButton() }
        tunnel.stop()
        server.stop()
        timer?.invalidate(); timer = nil
        waiters.forEach { $0.c.cancel() }
        waiters = []
        status = .off
        try? FileManager.default.removeItem(at: runInfo)
    }

    /// The address setting changed: start over with the new kind of tunnel.
    /// Saving sets the name and the host; one restart covers both.
    private var restartPending = false
    func restartTunnel() {
        guard !restartPending else { return }
        restartPending = true
        DispatchQueue.main.async {
            self.restartPending = false
            guard self.status != .off else { return }
            self.stop()
            self.sync()
        }
    }

    /// Quitting: stop the tunnel; the menu button gets the new address next launch.
    func shutdown() { tunnel.stop(); server.stop() }

    private var runInfo: URL { PitwallPaths.runDir.appendingPathComponent("miniapp.json") }

    private func writeRunInfo(port: UInt16, url: URL?) {
        let o: [String: Any] = ["port": Int(port), "url": url?.absoluteString ?? NSNull()]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: runInfo, options: .atomic) }
    }

    /// The bot's menu button (next to the message field) opens the app.
    private func setMenuButton(_ url: URL) {
        guard let chat = AwayRelay.shared.config.telegram.chatID else { return }
        AwayRelay.shared.telegram.call("setChatMenuButton", [
            "chat_id": chat,
            "menu_button": ["type": "web_app", "text": "Pitwall", "web_app": ["url": url.absoluteString]],
        ])
    }

    private func clearMenuButton() {
        guard let chat = AwayRelay.shared.config.telegram.chatID else { return }
        AwayRelay.shared.telegram.call("setChatMenuButton", ["chat_id": chat, "menu_button": ["type": "default"]])
    }

    /// For messages: a button that opens the app, straight into a chat when given.
    var url: URL? { if case .live(let u) = status, u.scheme == "https" { return u }; return nil }

    // MARK: Routing

    private func route(_ req: MiniAppServer.Request, _ c: NWConnection) -> MiniAppServer.Response {
        // Remote agents (Codex on Windows…): their own bearer tokens, whether or not the Mini App is on.
        if req.path == "/mcp" { return RemoteMCP.shared.handle(req, c, server: server) }
        // Running only for Connected Macs: the phone app stays off.
        guard Prefs.shared.miniApp else { return .status(403, "The Mini App is off in Pitwall's Settings → Away.") }
        if !req.path.hasPrefix("/api/") { return file(req.path) }
        let auth = req.headers["x-init-data"] ?? req.query["auth"] ?? ""
        guard authorized(auth) else { return .status(401, "Open Pitwall from your paired Telegram account.") }
        let body = req.path == "/api/upload" ? [:] : (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
        let api = MiniAppAPI.self
        switch (req.method, req.path) {
        case ("GET", "/api/state"): return .json(api.snapshot())
        case ("GET", "/api/chat"):
            guard let id = req.query["id"] else { return .status(400, "id") }
            return .json(api.chat(id))
        case ("GET", "/api/sent"):
            guard let p = req.query["id"].flatMap(PhoneSends.shared.find) else { return .status(404, "Not found") }
            return .json(api.phone(p))
        case ("GET", "/api/sentfile"):
            guard let id = req.query["id"], let i = req.query["i"].flatMap(Int.init),
                  let u = PhoneSends.shared.fileURL(id, i), let d = try? Data(contentsOf: u) else { return .status(404, "Not found") }
            return .file(d, type: Self.mime(u.pathExtension))
        case ("POST", "/api/upload"):
            // The raw file; a new chat's files wait in "phone" until the chat exists.
            let chat = req.query["chat"].flatMap { $0.isEmpty ? nil : $0 }.flatMap { Store.shared.findChat($0) != nil ? $0 : nil } ?? "phone"
            guard !req.body.isEmpty, let u = Attachments.importData(req.body, name: req.query["name"] ?? "File", chat: chat) else {
                return .json(["error": "Couldn't save that file"], status: 400)
            }
            return .json(["path": u.path, "name": AttachmentStrip.displayName(u.path), "image": Attachments.isImage(u.path)])
        case ("GET", "/api/attachment"):
            guard let u = req.query["path"].flatMap(Attachments.isOurs), let d = try? Data(contentsOf: u) else { return .status(404, "Not found") }
            return .file(d, type: Self.mime(u.pathExtension))
        case ("GET", "/api/peek"):
            return .json(["text": api.peek(req.query["tile"] ?? "")])
        case ("GET", "/api/wait"):
            let chat = req.query["chat"].flatMap { $0.isEmpty ? nil : $0 }
            let now = Self.current(chat)
            if now.version != req.query["v"] { return .json(now.body) }
            waiters.append(Waiter(c: c, version: now.version, chat: chat, deadline: Date().addingTimeInterval(25)))
            return .deferred
        case ("POST", let p):
            let op = String(p.dropFirst("/api/".count))
            do {
                let result = try api.act(op, body)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.answerWaiters() }
                return .json(result)
            } catch let e as MiniAppAPI.Failure {
                return .json(["error": e.message], status: 400)
            } catch {
                return .json(["error": "\(error)"], status: 400)
            }
        default: return .status(404, "Not found")
        }
    }

    static func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "pdf": return "application/pdf"
        case "txt", "md", "log", "csv", "json": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    private func authorized(_ raw: String) -> Bool {
        guard !raw.isEmpty, let owner = AwayRelay.shared.config.telegram.ownerID, let token = TelegramChannel.token else { return false }
        if let at = verified[raw], Date().timeIntervalSince(at) < 600 { return true }
        guard let user = TelegramInitData.verify(raw, botToken: token), user == owner else { return false }
        if verified.count > 50 { verified = [:] }
        verified[raw] = Date()
        return true
    }

    private func file(_ path: String) -> MiniAppServer.Response {
        guard let root = Self.root else { return .status(404, "Missing app files") }
        var rel = path == "/" ? "index.html" : String(path.drop { $0 == "/" })
        rel = rel.removingPercentEncoding ?? rel
        guard !rel.contains(".."), ["index.html", "style.css", "app.js", "api.js", "mock.js"].contains(rel),
              let d = try? Data(contentsOf: root.appendingPathComponent(rel)) else { return .status(404, "Not found") }
        let type = rel.hasSuffix(".css") ? "text/css; charset=utf-8" : rel.hasSuffix(".js") ? "text/javascript; charset=utf-8" : "text/html; charset=utf-8"
        return .file(d, type: type)
    }

    /// The app's files: in the bundle, or a checkout's miniapp/ in test instances.
    static var root: URL? {
        let env = ProcessInfo.processInfo.environment
        if env["PITWALL_HOME"]?.isEmpty == false, let d = env["PITWALL_MINIAPP_DIR"], !d.isEmpty { return URL(fileURLWithPath: d, isDirectory: true) }
        return Bundle.main.resourceURL?.appendingPathComponent("miniapp", isDirectory: true)
    }

    // MARK: Live changes

    /// Everything the phone shows, and a version that changes when any of it does.
    private static func current(_ chat: String?) -> (version: String, body: [String: Any]) {
        var body: [String: Any] = ["state": MiniAppAPI.snapshot()]
        if let chat { body["chat"] = MiniAppAPI.chat(chat) }
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        let v = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        body["v"] = v
        return (v, body)
    }

    private func answerWaiters() {
        guard !waiters.isEmpty else { return }
        var cache: [String: (version: String, body: [String: Any])] = [:]
        let now = Date()
        var keep: [Waiter] = []
        for w in waiters {
            let key = w.chat ?? ""
            let cur = cache[key] ?? Self.current(w.chat)
            cache[key] = cur
            if cur.version != w.version || now >= w.deadline {
                server.reply(w.c, .json(cur.body))
            } else if w.c.state == .ready {
                keep.append(w)
            }
        }
        waiters = keep
    }
}

// MARK: - Tunnel

/// `cloudflared tunnel --url …`: a free quick tunnel, no account. Its
/// trycloudflare.com address changes each start; the menu button follows it.
final class MiniAppTunnel {
    struct Failure: Error { var message: String }
    private var process: Process?
    private var wanted = false
    private var port: UInt16 = 0
    private var done: ((Result<URL, Failure>) -> Void)?
    /// Tries in a row that ended without a working tunnel; the wait grows with it.
    private var failures = 0
    /// Each tunnel has its own pid file, so one never stops another (Mini App vs joining a Mac).
    private let pidName: String
    init(pidName: String = "miniapp-tunnel.pid") { self.pidName = pidName }

    static var binary: String? {
        let candidates = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start(port: UInt16, done: @escaping (Result<URL, Failure>) -> Void) {
        wanted = true
        self.port = port
        self.done = done
        launch()
    }

    private func launch() {
        guard wanted else { return }
        guard let bin = Self.binary else {
            done?(.failure(Failure(message: "Needs cloudflared: brew install cloudflared")))
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        let named = Self.named
        p.arguments = named.map { ["tunnel", "--no-autoupdate", "run", "--url", "http://127.0.0.1:\(port)", $0.name] }
            ?? ["tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(port)"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        var found = false
        var buffer = ""
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            buffer += s
            // A named tunnel: its address is fixed, so it's ready once Cloudflare has a connection.
            if !found, let named, buffer.contains("Registered tunnel connection"), let url = URL(string: "https://\(named.host)/") {
                found = true
                buffer = ""
                DispatchQueue.main.async { self?.failures = 0; self?.done?(.success(url)) }
            }
            if !found, named == nil, let r = buffer.range(of: #"https://[a-z0-9-]+\.trycloudflare\.com"#, options: .regularExpression),
               let url = URL(string: String(buffer[r])) {
                found = true
                buffer = ""
                // Hand out the address only once it resolves: an early lookup gets a
                // "no such host" that resolvers then cache for minutes.
                Self.waitForDNS(url) { DispatchQueue.main.async { self?.failures = 0; self?.done?(.success(url)) } }
            }
            if buffer.count > 20000 { buffer = String(buffer.suffix(4000)) }
        }
        p.terminationHandler = { [weak self] _ in
            err.fileHandleForReading.readabilityHandler = nil
            let said = buffer
            DispatchQueue.main.async {
                // Only the current cloudflared restarts itself. One stopped by
                // stop() or replaced by a restart must not: its relaunch would
                // kill the new one, and the two would keep replacing each other.
                guard let self, self.wanted, self.process === p else { return }
                self.process = nil
                if !found { self.failures += 1 }
                // Cloudflare limits how often quick tunnels can be made (HTTP 429).
                let wait = found ? 5 : min(5 * (1 << min(self.failures - 1, 5)), 120)
                let why = said.contains("429") ? "Cloudflare is limiting new tunnels"
                    : found ? "The tunnel stopped"
                    : named != nil && said.contains("cert.pem") ? "cloudflared isn't logged in (run: cloudflared tunnel login)"
                    : named != nil && said.lowercased().contains("not found") ? "No tunnel named \(named!.name) in your Cloudflare account"
                    : "The tunnel didn't start"
                self.done?(.failure(Failure(message: "\(why); trying again in \(wait) s")))
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(wait)) { if self.process == nil { self.launch() } }
            }
        }
        killLeftover()
        do {
            try p.run(); process = p
            try? String(p.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)
        } catch { done?(.failure(Failure(message: "Couldn't start cloudflared"))) }
    }

    /// Settings → Macs → Address. Test instances use one only when told
    /// (PITWALL_NAMED_TUNNEL="name host"), so they never share the real app's tunnel.
    static var named: (name: String, host: String)? {
        let env = ProcessInfo.processInfo.environment
        if env["PITWALL_HOME"]?.isEmpty == false {
            let parts = (env["PITWALL_NAMED_TUNNEL"] ?? "").split(separator: " ").map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        let n = Prefs.shared.tunnelName.trimmingCharacters(in: .whitespaces), h = Prefs.shared.tunnelHost.trimmingCharacters(in: .whitespaces)
        return n.isEmpty || h.isEmpty ? nil : (n, h.replacingOccurrences(of: "https://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    /// Asks Cloudflare's resolver directly (1.1.1.1 over HTTPS, so nothing
    /// caches a miss locally) until the new hostname resolves, for up to a minute.
    static func waitForDNS(_ url: URL, tries: Int = 30, then: @escaping () -> Void) {
        guard let host = url.host, tries > 0,
              let q = URL(string: "https://cloudflare-dns.com/dns-query?name=\(host)&type=A") else { then(); return }
        var r = URLRequest(url: q, timeoutInterval: 5)
        r.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: r) { d, _, _ in
            let answer = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["Answer"] as? [Any]
            if answer?.isEmpty == false { then(); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { waitForDNS(url, tries: tries - 1, then: then) }
        }.resume()
    }

    func stop() {
        wanted = false
        failures = 0
        process?.terminate()
        process = nil
        try? FileManager.default.removeItem(at: pidFile)
    }

    private var pidFile: URL { PitwallPaths.runDir.appendingPathComponent(pidName) }

    /// A tunnel left running by a crash: stop it, if it's still ours.
    private func killLeftover() {
        guard let s = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        var name = [CChar](repeating: 0, count: 64)
        if proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "cloudflared" { kill(pid, SIGTERM) }
        try? FileManager.default.removeItem(at: pidFile)
    }
}
