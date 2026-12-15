import Foundation
import Network
import CryptoKit

/// A small HTTP server on 127.0.0.1 for the Telegram Mini App: the app's
/// files, a JSON API and long polls for changes. Only the
/// tunnel reaches it from outside, and every API call must carry Telegram's
/// signed init data for the paired owner.
final class MiniAppServer {
    struct Request {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
    }
    enum Response {
        case json(Any, status: Int = 200)
        case file(Data, type: String)
        case status(Int, String)
        /// Answered later with `reply` (a long poll).
        case deferred
    }

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    /// Runs on the main thread.
    var handle: (Request, NWConnection) -> Response = { _, _ in .status(404, "Not found") }
    private let queue = DispatchQueue(label: "pitwall.miniapp")
    /// Connected Macs: WebSocket upgrades on /mesh/ws go to this local port.
    var meshPort: UInt16 = 0

    func start(ready: @escaping (UInt16?) -> Void) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { ready(nil); return }
        listener = l
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: DispatchQueue.main.async { self?.port = l.port?.rawValue ?? 0; ready(l.port?.rawValue) }
            case .failed: DispatchQueue.main.async { ready(nil) }
            default: break
            }
        }
        l.start(queue: queue)
    }

    func stop() { listener?.cancel(); listener = nil; port = 0 }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, buffer: Data())
    }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if err != nil || (done && data == nil) { c.cancel(); return }
            if buf.count > Self.limit(buf) { self.reply(c, .status(413, "Too large")); return }
            guard let req = Self.parse(buf) else { self.read(c, buffer: buf); return }
            if req.headers["upgrade"]?.lowercased() == "websocket" {
                let port = self.meshPort
                guard req.path == "/mesh/ws", port != 0 else { self.reply(c, .status(404, "Not found")); return }
                self.splice(c, first: buf, port: port)
                return
            }
            DispatchQueue.main.async {
                let r = self.handle(req, c)
                self.reply(c, r)
            }
        }
    }

    /// Pipes a WebSocket connection to the mesh listener, both ways, as raw bytes.
    private func splice(_ c: NWConnection, first: Data, port: UInt16) {
        guard let p = NWEndpoint.Port(rawValue: port) else { c.cancel(); return }
        let up = NWConnection(host: "127.0.0.1", port: p, using: .tcp)
        up.stateUpdateHandler = { s in
            switch s {
            case .failed, .cancelled: c.cancel()
            default: break
            }
        }
        up.start(queue: queue)
        up.send(content: first, completion: .contentProcessed { _ in })
        func pump(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                if let d, !d.isEmpty { to.send(content: d, completion: .contentProcessed { _ in }) }
                if err != nil || done { from.cancel(); to.cancel(); return }
                pump(from, to)
            }
        }
        pump(c, up)
        pump(up, c)
    }

    /// Uploads may be big (a video from the phone); everything else is small.
    static let uploadLimit = 100 << 20
    static func limit(_ buf: Data) -> Int {
        let probe = buf.prefix(64)
        guard let line = String(data: probe, encoding: .utf8) else { return 4 << 20 }
        return line.hasPrefix("POST /api/upload") ? uploadLimit + (64 << 10) : 4 << 20
    }

    /// A whole request, or nil while more bytes are due.
    static func parse(_ buf: Data) -> Request? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buf[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let i = l.firstIndex(of: ":") else { continue }
            headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = end.upperBound
        guard buf.count - bodyStart >= length else { return nil }
        let target = String(first[1])
        let comps = URLComponents(string: target)
        // Form-style decoding: the web app builds queries with URLSearchParams, which writes spaces as "+".
        var query: [String: String] = [:]
        for part in (comps?.percentEncodedQuery ?? "").split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0) }
            if let k = kv.first, !k.isEmpty { query[k] = kv.count > 1 ? kv[1] : "" }
        }
        return Request(method: String(first[0]), path: comps?.path ?? target, query: query, headers: headers,
                       body: buf.subdata(in: bodyStart..<(bodyStart + length)))
    }

    func reply(_ c: NWConnection, _ r: Response) {
        let common = "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        switch r {
        case .deferred:
            return
        case .json(let o, let status):
            let body = (try? JSONSerialization.data(withJSONObject: o, options: [.fragmentsAllowed])) ?? Data("null".utf8)
            write(c, status, "application/json; charset=utf-8", common, body)
        case .file(let d, let type):
            write(c, 200, type, common, d)
        case .status(let s, let text):
            write(c, s, "text/plain; charset=utf-8", common, Data(text.utf8))
        }
    }

    private func write(_ c: NWConnection, _ status: Int, _ type: String, _ extra: String, _ body: Data) {
        let reason = [200: "OK", 202: "Accepted", 405: "Method Not Allowed", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 413: "Payload Too Large", 500: "Error"][status] ?? "OK"
        var d = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n".utf8)
        d.append(body)
        c.send(content: d, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// Telegram's signed launch data ("initData"), checked with the bot token:
/// https://core.telegram.org/bots/webapps#validating-data-received-via-the-mini-app
enum TelegramInitData {
    /// The Telegram user id, if the data is genuine and recent.
    static func verify(_ raw: String, botToken: String, maxAge: TimeInterval = 24 * 3600, now: Date = Date()) -> String? {
        var pairs: [(String, String)] = []
        var hash: String?
        for part in raw.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2, let k = kv[0].removingPercentEncoding, let v = kv[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { continue }
            if k == "hash" { hash = v } else { pairs.append((k, v)) }
        }
        guard let hash else { return nil }
        let check = pairs.sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: "\n")
        let secret = HMAC<SHA256>.authenticationCode(for: Data(botToken.utf8), using: SymmetricKey(data: Data("WebAppData".utf8)))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(check.utf8), using: SymmetricKey(data: Data(secret)))
        let hex = mac.map { String(format: "%02x", $0) }.joined()
        guard hex.count == hash.count, zip(hex.utf8, hash.lowercased().utf8).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else { return nil }
        let dict = Dictionary(pairs, uniquingKeysWith: { a, _ in a })
        guard let at = dict["auth_date"].flatMap(Double.init), now.timeIntervalSince1970 - at < maxAge else { return nil }
        guard let u = dict["user"]?.data(using: .utf8),
              let user = try? JSONSerialization.jsonObject(with: u) as? [String: Any] else { return nil }
        if let n = user["id"] as? NSNumber { return n.stringValue }
        return user["id"] as? String
    }
}
