import Foundation
import Security

// MARK: - Secrets

/// Bot tokens. In the Keychain normally; in a test instance (PITWALL_HOME set)
/// a 0600 file inside it, so tests never touch the user's Keychain.
enum Secrets {
    private static let service = "app.pitwall.away"

    private static var testFile: URL? {
        guard let h = ProcessInfo.processInfo.environment["PITWALL_HOME"], !h.isEmpty else { return nil }
        return URL(fileURLWithPath: h).appendingPathComponent("secrets.json")
    }

    static func get(_ key: String) -> String? {
        if let f = testFile {
            return ((try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] })?[key]
        }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String?) {
        if let f = testFile {
            var all = ((try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }) ?? [:]
            all[key] = value
            if let d = try? JSONSerialization.data(withJSONObject: all) {
                try? d.write(to: f, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
            }
            return
        }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - Channel model

/// What a channel delivers back: a button press, a reply to one of our
/// messages, or a plain message (the "status" command, pairing).
enum ChannelEvent {
    case button(data: String, sender: String, ref: MessageRef, ackID: String?)
    case reply(text: String, sender: String, to: MessageRef)
    case text(text: String, sender: String, chat: String)
}

/// A message we sent, so it can be edited later.
struct MessageRef: Hashable, Codable {
    var channel: String
    var chat: String
    var id: String
}

struct ChannelButton {
    var label: String
    var data: String
    /// A Telegram Web App button: opens this URL in the Mini App instead of calling back.
    var webApp: String? = nil
    /// A link: opens this address instead of calling back.
    var url: String? = nil
}

protocol AwayChannel: AnyObject {
    var id: String { get }
    var title: String { get }
    /// Has a token and a paired owner.
    var isReady: Bool { get }
    var onEvent: ((ChannelEvent) -> Void)? { get set }
    func start()
    func stop()
    func send(_ text: String, buttons: [[ChannelButton]], done: @escaping (MessageRef?) -> Void)
    /// The last failure talking to the service, for Settings.
    var lastError: String? { get set }
    /// Replaces the text and the buttons (none removes them).
    func edit(_ ref: MessageRef, text: String, buttons: [[ChannelButton]])
    /// Tells the app the button press landed (Telegram's spinner, Slack's ack).
    func acknowledge(_ ackID: String, text: String?)
}

/// Non-secret channel settings (owner ids), in Application Support.
struct ChannelsConfig: Codable, Equatable {
    struct Telegram: Codable, Equatable {
        var botName: String?
        /// The paired user: only they can answer.
        var ownerID: String?
        var chatID: String?
    }
    struct Slack: Codable, Equatable {
        var team: String?
        var ownerID: String?
        /// The DM channel with the owner.
        var channelID: String?
    }
    var telegram = Telegram()
    var slack = Slack()

    static var file: URL { PitwallPaths.support.appendingPathComponent("channels.json") }

    static func load() -> ChannelsConfig {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(ChannelsConfig.self, from: $0) } ?? ChannelsConfig()
    }

    func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: Self.file, options: .atomic) }
    }
}

/// Test instances may point a channel at a local fake server.
private func apiBase(_ env: String, _ real: String) -> String {
    let e = ProcessInfo.processInfo.environment
    if let h = e["PITWALL_HOME"], !h.isEmpty, let u = e[env], !u.isEmpty { return u }
    return real
}

private func formBody(_ params: [String: Any]) -> Data? {
    try? JSONSerialization.data(withJSONObject: params)
}

// MARK: - Telegram

/// A Telegram bot, long-polled: outbound connections only.
final class TelegramChannel: AwayChannel {
    var lastError: String?
    let id = "telegram"
    let title = "Telegram"
    var onEvent: ((ChannelEvent) -> Void)?
    var config: () -> ChannelsConfig.Telegram
    private let base = apiBase("PITWALL_TELEGRAM_API", "https://api.telegram.org")
    private var offset = 0
    private var running = false
    private var generation = 0
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 40
        return URLSession(configuration: c)
    }()

    init(config: @escaping () -> ChannelsConfig.Telegram) { self.config = config }

    static var token: String? { Secrets.get("telegram-bot") }
    var isReady: Bool { Self.token != nil && config().chatID != nil && config().ownerID != nil }

    private func url(_ method: String) -> URL? {
        guard let t = Self.token else { return nil }
        return URL(string: "\(base)/bot\(t)/\(method)")
    }

    func call(_ method: String, _ params: [String: Any], done: @escaping ([String: Any]?) -> Void = { _ in }) {
        guard let u = url(method) else { done(nil); return }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = formBody(params)
        session.dataTask(with: r) { [weak self] data, _, err in
            let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                let ok = (o?["ok"] as? Bool) == true
                self?.noteResult(method, ok: ok, o, err)
                done(ok ? o : nil)
            }
        }.resume()
    }

    /// The bot's @name, to check a pasted token.
    func check(done: @escaping (String?) -> Void) {
        call("getMe", [:]) { o in done((o?["result"] as? [String: Any])?["username"] as? String) }
    }

    func start() {
        guard !running, Self.token != nil else { return }
        running = true
        generation += 1
        poll(generation)
    }

    func stop() { running = false; generation += 1 }

    private func poll(_ gen: Int) {
        guard running, gen == generation else { return }
        call("getUpdates", ["offset": offset, "timeout": 25, "allowed_updates": ["message", "callback_query"]]) { [weak self] o in
            guard let self, gen == self.generation else { return }
            for u in o?["result"] as? [[String: Any]] ?? [] {
                if let n = u["update_id"] as? Int { self.offset = max(self.offset, n + 1) }
                self.handle(u)
            }
            // Back off a little after an error so a bad token doesn't spin.
            DispatchQueue.main.asyncAfter(deadline: .now() + (o == nil ? 5 : 0.2)) { self.poll(gen) }
        }
    }

    private func handle(_ u: [String: Any]) {
        if let cb = u["callback_query"] as? [String: Any] {
            let from = (cb["from"] as? [String: Any])?["id"].map { "\($0)" } ?? ""
            let msg = cb["message"] as? [String: Any]
            let chat = ((msg?["chat"] as? [String: Any])?["id"]).map { "\($0)" } ?? ""
            let mid = (msg?["message_id"]).map { "\($0)" } ?? ""
            onEvent?(.button(data: cb["data"] as? String ?? "", sender: from,
                             ref: MessageRef(channel: id, chat: chat, id: mid), ackID: cb["id"] as? String))
        } else if let m = u["message"] as? [String: Any], let text = m["text"] as? String {
            let from = (m["from"] as? [String: Any])?["id"].map { "\($0)" } ?? ""
            let chat = ((m["chat"] as? [String: Any])?["id"]).map { "\($0)" } ?? ""
            if let r = m["reply_to_message"] as? [String: Any], let rid = r["message_id"] {
                onEvent?(.reply(text: text, sender: from, to: MessageRef(channel: id, chat: chat, id: "\(rid)")))
            } else {
                onEvent?(.text(text: text, sender: from, chat: chat))
            }
        }
    }

    private static func keyboard(_ buttons: [[ChannelButton]]) -> [String: Any] {
        ["inline_keyboard": buttons.map { row in row.map { b -> [String: Any] in
            if let u = b.webApp { return ["text": b.label, "web_app": ["url": u]] }
            if let u = b.url { return ["text": b.label, "url": u] }
            return ["text": b.label, "callback_data": b.data]
        } }]
    }

    /// Text in the relay's markup, as HTML; if Telegram refuses the markup, as plain text.
    private func formatted(_ method: String, _ base: [String: Any], _ text: String, done: @escaping ([String: Any]?) -> Void) {
        var p = base
        p["text"] = AwayFormat.telegramHTML(text)
        p["parse_mode"] = "HTML"
        call(method, p) { [weak self] o in
            guard o == nil, let self else { done(o); return }
            var plain = base
            plain["text"] = AwayFormat.plain(text)
            self.call(method, plain, done: done)
        }
    }

    func send(_ text: String, buttons: [[ChannelButton]], done: @escaping (MessageRef?) -> Void) {
        guard let chat = config().chatID else { done(nil); return }
        var p: [String: Any] = ["chat_id": chat, "disable_web_page_preview": true]
        if !buttons.isEmpty { p["reply_markup"] = Self.keyboard(buttons) }
        formatted("sendMessage", p, text) { [id] o in
            let mid = ((o?["result"] as? [String: Any])?["message_id"]).map { "\($0)" }
            done(mid.map { MessageRef(channel: id, chat: chat, id: $0) })
        }
    }

    /// Sends a file (sendPhoto, sendDocument) as multipart form data.
    func upload(_ method: String, field: String, file: URL, params: [String: String],
                done: @escaping ([String: Any]?) -> Void) {
        guard let u = url(method), let chat = config().chatID, let data = try? Data(contentsOf: file) else { done(nil); return }
        var fields = params
        fields["chat_id"] = chat
        let (body, boundary) = Self.multipart(fields, field: field, filename: file.lastPathComponent, data: data)
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.timeoutInterval = 300
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        session.uploadTask(with: r, from: body) { [weak self] data, _, err in
            let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                let ok = (o?["ok"] as? Bool) == true
                self?.noteResult(method, ok: ok, o, err)
                done(ok ? o : nil)
            }
        }.resume()
    }

    static func multipart(_ fields: [String: String], field: String, filename: String, data: Data,
                          boundary: String = "pitwall-" + UUID().uuidString) -> (Data, String) {
        var b = Data()
        let quoted = { (s: String) in s.replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") }
        for (k, v) in fields.sorted(by: { $0.key < $1.key }) {
            b.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        b.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"\(quoted(filename))\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        b.append(data)
        b.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return (b, boundary)
    }

    func edit(_ ref: MessageRef, text: String, buttons: [[ChannelButton]]) {
        formatted("editMessageText", ["chat_id": ref.chat, "message_id": Int(ref.id) ?? 0, "disable_web_page_preview": true,
                                      "reply_markup": Self.keyboard(buttons)], text) { _ in }
    }

    func acknowledge(_ ackID: String, text: String?) {
        var p: [String: Any] = ["callback_query_id": ackID]
        if let text { p["text"] = text }
        call("answerCallbackQuery", p)
    }
}

// MARK: - Slack

/// A Slack app over Socket Mode: a websocket Pitwall opens, so nothing listens.
final class SlackChannel: NSObject, AwayChannel, URLSessionWebSocketDelegate {
    var lastError: String?
    let id = "slack"
    let title = "Slack"
    var onEvent: ((ChannelEvent) -> Void)?
    var config: () -> ChannelsConfig.Slack
    private let base = apiBase("PITWALL_SLACK_API", "https://slack.com/api")
    private var socket: URLSessionWebSocketTask?
    private var running = false
    private var generation = 0
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    init(config: @escaping () -> ChannelsConfig.Slack) { self.config = config }

    static var botToken: String? { Secrets.get("slack-bot") }
    static var appToken: String? { Secrets.get("slack-app") }
    var isReady: Bool { Self.botToken != nil && Self.appToken != nil && config().ownerID != nil }

    /// The app manifest to paste at api.slack.com/apps → Create from manifest.
    static let manifest = """
    {
      "display_information": { "name": "Pitwall", "description": "Approvals and questions from your Pitwall agents" },
      "features": { "bot_user": { "display_name": "Pitwall", "always_online": true },
                    "app_home": { "messages_tab_enabled": true, "messages_tab_read_only_enabled": false } },
      "oauth_config": { "scopes": { "bot": ["chat:write", "im:write", "im:history"] } },
      "settings": { "event_subscriptions": { "bot_events": ["message.im"] },
                    "interactivity": { "is_enabled": true },
                    "socket_mode_enabled": true, "org_deploy_enabled": false, "token_rotation_enabled": false }
    }
    """

    func call(_ method: String, token: String?, _ params: [String: Any], done: @escaping ([String: Any]?) -> Void = { _ in }) {
        guard let token, let u = URL(string: "\(base)/\(method)") else { done(nil); return }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        r.httpBody = formBody(params)
        session.dataTask(with: r) { [weak self] data, _, err in
            let o = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                let ok = (o?["ok"] as? Bool) == true
                self?.noteResult(method, ok: ok, o, err)
                done(ok ? o : nil)
            }
        }.resume()
    }

    /// The workspace's name, to check a pasted bot token.
    func check(done: @escaping (String?) -> Void) {
        call("auth.test", token: Self.botToken, [:]) { o in done(o?["team"] as? String) }
    }

    func start() {
        guard !running, Self.appToken != nil else { return }
        running = true
        generation += 1
        connect(generation)
    }

    func stop() {
        running = false
        generation += 1
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    private func connect(_ gen: Int) {
        guard running, gen == generation else { return }
        call("apps.connections.open", token: Self.appToken, [:]) { [weak self] o in
            guard let self, gen == self.generation else { return }
            guard let s = o?["url"] as? String, let u = URL(string: s) else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.connect(gen) }
                return
            }
            let ws = self.session.webSocketTask(with: u)
            self.socket = ws
            ws.resume()
            self.receive(ws, gen)
        }
    }

    private func receive(_ ws: URLSessionWebSocketTask, _ gen: Int) {
        ws.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure:
                    self.socket = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.connect(gen) }
                case .success(let m):
                    var text: String?
                    if case .string(let s) = m { text = s } else if case .data(let d) = m { text = String(data: d, encoding: .utf8) }
                    if let text { self.handle(text, ws) }
                    self.receive(ws, gen)
                }
            }
        }
    }

    private func handle(_ raw: String, _ ws: URLSessionWebSocketTask) {
        guard let o = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return }
        if o["type"] as? String == "disconnect" { ws.cancel(); return }
        let envelope = o["envelope_id"] as? String
        let payload = o["payload"] as? [String: Any] ?? [:]
        switch o["type"] as? String {
        case "interactive":
            let user = (payload["user"] as? [String: Any])?["id"] as? String ?? ""
            let action = (payload["actions"] as? [[String: Any]])?.first
            let channel = (payload["channel"] as? [String: Any])?["id"] as? String
                ?? (payload["container"] as? [String: Any])?["channel_id"] as? String ?? ""
            let ts = (payload["container"] as? [String: Any])?["message_ts"] as? String
                ?? (payload["message"] as? [String: Any])?["ts"] as? String ?? ""
            // Acknowledge at once; Slack retries otherwise.
            if let envelope { ack(envelope) }
            onEvent?(.button(data: action?["value"] as? String ?? "", sender: user,
                             ref: MessageRef(channel: id, chat: channel, id: ts), ackID: nil))
        case "events_api":
            if let envelope { ack(envelope) }
            guard let ev = payload["event"] as? [String: Any], ev["type"] as? String == "message",
                  ev["bot_id"] == nil, ev["subtype"] == nil, let text = ev["text"] as? String else { return }
            let user = ev["user"] as? String ?? ""
            let channel = ev["channel"] as? String ?? ""
            if let thread = ev["thread_ts"] as? String, thread != ev["ts"] as? String {
                onEvent?(.reply(text: text, sender: user, to: MessageRef(channel: id, chat: channel, id: thread)))
            } else {
                onEvent?(.text(text: text, sender: user, chat: channel))
            }
        default:
            if let envelope { ack(envelope) }
        }
    }

    private func ack(_ envelope: String) {
        guard let d = try? JSONSerialization.data(withJSONObject: ["envelope_id": envelope]) else { return }
        socket?.send(.string(String(decoding: d, as: UTF8.self))) { _ in }
    }

    private func blocks(_ text: String, _ buttons: [[ChannelButton]]) -> [[String: Any]] {
        var b: [[String: Any]] = [["type": "section", "text": ["type": "mrkdwn", "text": AwayFormat.slack(text), "verbatim": true]]]
        for (i, row) in buttons.enumerated() {
            b.append(["type": "actions", "block_id": "pw-\(i)", "elements": row.enumerated().map { j, btn -> [String: Any] in
                var e: [String: Any] = ["type": "button", "action_id": "pw-\(i)-\(j)", "value": btn.data,
                                        "text": ["type": "plain_text", "text": String(btn.label.prefix(75))]]
                if let u = btn.url { e["url"] = u }
                if btn.data.hasSuffix(":a") { e["style"] = "primary" } else if btn.data.hasSuffix(":d") || btn.data.hasSuffix("|stop") { e["style"] = "danger" }
                return e
            }])
        }
        return b
    }

    func send(_ text: String, buttons: [[ChannelButton]], done: @escaping (MessageRef?) -> Void) {
        let post: (String) -> Void = { [weak self] channel in
            guard let self else { return }
            self.call("chat.postMessage", token: Self.botToken,
                      ["channel": channel, "text": AwayFormat.plain(text), "blocks": self.blocks(text, buttons)]) { o in
                done((o?["ts"] as? String).map { MessageRef(channel: self.id, chat: channel, id: $0) })
            }
        }
        if let c = config().channelID { post(c); return }
        guard let owner = config().ownerID else { done(nil); return }
        call("conversations.open", token: Self.botToken, ["users": owner]) { o in
            guard let c = (o?["channel"] as? [String: Any])?["id"] as? String else { done(nil); return }
            AwayRelay.shared.update { $0.slack.channelID = c }
            post(c)
        }
    }

    func edit(_ ref: MessageRef, text: String, buttons: [[ChannelButton]]) {
        call("chat.update", token: Self.botToken, ["channel": ref.chat, "ts": ref.id, "text": AwayFormat.plain(text), "blocks": blocks(text, buttons)])
    }

    func acknowledge(_ ackID: String, text: String?) {}
}

extension AwayChannel {
    func edit(_ ref: MessageRef, text: String) { edit(ref, text: text, buttons: []) }

    /// Polling timeouts are quiet; any other failure is kept to show in Settings.
    func noteResult(_ method: String, ok: Bool, _ o: [String: Any]?, _ err: Error?) {
        if ok {
            if method == "sendMessage" || method == "chat.postMessage" { lastError = nil }
            return
        }
        guard method != "getUpdates" else { return }
        let why = (o?["description"] as? String) ?? (o?["error"] as? String) ?? err?.localizedDescription ?? "no answer"
        lastError = why.contains("can't initiate conversation") || why.contains("chat not found")
            ? "Open the bot in Telegram and press Start, then pair again"
            : "\(method) failed: \(why)"
        NSLog("Pitwall away: %@ %@ failed: %@", id, method, why)
        AwayRelay.shared.objectWillChange.send()
    }
}
