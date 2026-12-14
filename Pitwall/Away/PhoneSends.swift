import Foundation

/// Something an agent sent to the user's phone with send_to_phone. The message
/// goes to the paired Telegram chat (files as photos or documents); each send
/// is kept, with copies of its files, so chats show it as a card and the Mini
/// App can open its HTML.
struct PhoneSend: Codable, Identifiable, Equatable {
    enum Status: String, Codable { case sending, sent, failed }
    struct File: Codable, Equatable {
        enum Kind: String, Codable { case image, html, file }
        var name: String
        var size: Int
        var kind: Kind
    }
    var id: String = "p-" + UUID().uuidString.prefix(8).lowercased()
    /// The chat or tile that sent it ("" from the CLI).
    var from: String
    /// "Claude", or the tile's name.
    var fromName: String
    /// "racing-sim · Coordinating with…": where it came from.
    var context: String?
    var chatID: String?
    var title: String?
    var text: String
    var files: [File] = []
    var sentAt = Date()
    var status: Status = .sending
    var error: String?
}

struct PhoneError: Error, Equatable { let message: String }

final class PhoneSends: ObservableObject {
    static let shared = PhoneSends()

    @Published private(set) var all: [PhoneSend] = []

    static let perHour = 10
    /// Telegram bots can send files up to 50 MB; photos up to 10 MB.
    static let maxFile = 50 * 1024 * 1024
    static let maxPhoto = 10 * 1024 * 1024
    static let maxFiles = 10
    /// Telegram's message limit is 4096 characters, markup included.
    static let maxText = 3500

    private static var folder: URL { PitwallPaths.support.appendingPathComponent("phone", isDirectory: true) }
    private static var index: URL { folder.appendingPathComponent("sends.json") }
    static func dir(_ id: String) -> URL { folder.appendingPathComponent(id, isDirectory: true) }

    init() {
        if let d = try? Data(contentsOf: Self.index), let a = try? Self.decoder.decode([PhoneSend].self, from: d) { all = a }
    }

    func find(_ id: String) -> PhoneSend? { all.first { $0.id == id } }

    /// The kept copy of a send's file.
    func fileURL(_ id: String, _ i: Int) -> URL? {
        guard let p = find(id), p.files.indices.contains(i) else { return nil }
        let u = Self.dir(id).appendingPathComponent(p.files[i].name)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    // MARK: Checks

    static func kind(of name: String) -> PhoneSend.File.Kind {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "webp", "gif", "heic": return .image
        case "html", "htm": return .html
        default: return .file
        }
    }

    /// Why a send can't go (nil = it can): text, files that exist and fit, and
    /// at most `perHour` an hour from one sender.
    static func problem(text: String, files: [URL], earlier: [Date], now: Date = Date()) -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty { return "Give a message or files to send." }
        if earlier.filter({ now.timeIntervalSince($0) < 3600 }).count >= perHour {
            return "You've sent \(perHour) messages to the user's phone this hour. Wait, or tell them in the chat."
        }
        if files.count > maxFiles { return "At most \(maxFiles) files at a time." }
        for f in files {
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: f.path, isDirectory: &dir) else { return "No such file: \(f.path)" }
            if dir.boolValue { return "\(f.path) is a folder; send files (zip it first)." }
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > maxFile { return "\(f.lastPathComponent) is over 50 MB, Telegram's limit for bots." }
        }
        return nil
    }

    // MARK: Sending

    /// Checks, keeps a copy, and starts sending to Telegram. Returns the record
    /// (status `.sending`); it updates when Telegram answers.
    func send(from: String, fromName: String, context: String?, chatID: String?, title: String?,
              text: String, paths: [String], cwd: String?) -> Result<PhoneSend, PhoneError> {
        guard Prefs.shared.agentPhone else {
            return .failure(PhoneError(message: "The user turned off messages from agents to their phone (Settings › Away). Tell them in the chat instead."))
        }
        let tg = AwayRelay.shared.telegram
        guard tg.isReady else {
            return .failure(PhoneError(message: "Telegram isn't set up in Pitwall (Settings › Away › Telegram), so nothing can reach the user's phone. Tell them in the chat instead."))
        }
        let urls = paths.map { p -> URL in
            let x = (p as NSString).expandingTildeInPath
            if x.hasPrefix("/") || cwd == nil { return URL(fileURLWithPath: x).standardizedFileURL }
            return URL(fileURLWithPath: cwd!, isDirectory: true).appendingPathComponent(x).standardizedFileURL
        }
        let earlier = from.isEmpty ? [] : all.filter { $0.from == from }.map(\.sentAt)
        if let why = Self.problem(text: text, files: urls, earlier: earlier) { return .failure(PhoneError(message: why)) }

        var p = PhoneSend(from: from, fromName: fromName, context: context, chatID: chatID,
                          title: title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
                          text: String(text.prefix(Self.maxText)))
        let dir = Self.dir(p.id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var used = Set<String>()
        for u in urls {
            var name = u.lastPathComponent
            // Two files with one name: keep both.
            var n = 2
            while used.contains(name) { name = "\(n)-" + u.lastPathComponent; n += 1 }
            used.insert(name)
            let to = dir.appendingPathComponent(name)
            do { try FileManager.default.copyItem(at: u, to: to) } catch {
                return .failure(PhoneError(message: "Couldn't read \(u.path): \(error.localizedDescription)"))
            }
            let size = (try? to.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            p.files.append(.init(name: name, size: size, kind: Self.kind(of: name)))
        }
        all.append(p)
        if all.count > 300 { forget(all.prefix(all.count - 300).map(\.id)) }
        save()
        deliver(p, via: tg)
        return .success(p)
    }

    private func deliver(_ p: PhoneSend, via tg: TelegramChannel) {
        tg.send(Self.message(p), buttons: Self.buttons(p, miniApp: MiniApp.shared.url)) { [weak self] ref in
            guard let self else { return }
            guard let ref else { return self.finish(p.id, error: tg.lastError ?? "Telegram didn't take the message") }
            self.upload(p, from: 0, replyTo: ref.id, via: tg)
        }
    }

    /// The files, one after another, as replies to the message.
    private func upload(_ p: PhoneSend, from i: Int, replyTo: String, via tg: TelegramChannel) {
        guard p.files.indices.contains(i) else { return finish(p.id, error: nil) }
        let f = p.files[i]
        let url = Self.dir(p.id).appendingPathComponent(f.name)
        let photo = f.kind == .image && f.size <= Self.maxPhoto && !f.name.lowercased().hasSuffix(".gif") && !f.name.lowercased().hasSuffix(".heic")
        let next = { [weak self] (ok: Bool) in
            guard let self else { return }
            if !ok { return self.finish(p.id, error: "Couldn't send \(f.name): " + (tg.lastError ?? "Telegram refused it")) }
            self.upload(p, from: i + 1, replyTo: replyTo, via: tg)
        }
        tg.upload(photo ? "sendPhoto" : "sendDocument", field: photo ? "photo" : "document", file: url,
                  params: ["reply_to_message_id": replyTo]) { o in
            if o != nil || !photo { return next(o != nil) }
            // Telegram can refuse a picture as a photo (its size or shape): send the file.
            tg.upload("sendDocument", field: "document", file: url, params: ["reply_to_message_id": replyTo]) { next($0 != nil) }
        }
    }

    private func finish(_ id: String, error: String?) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        all[i].status = error == nil ? .sent : .failed
        all[i].error = error
        save()
    }

    /// The Telegram message, in the relay's markup (the agent's own **bold** and
    /// ``` blocks render; HTML in it is escaped).
    static func message(_ p: PhoneSend) -> String {
        var head = "📲 " + AwayFormat.bold(p.fromName)
        if let c = p.context, !c.isEmpty { head += " · " + AwayFormat.literal(c) }
        var parts = [head]
        if let t = p.title { parts.append(AwayFormat.bold(t)) }
        let body = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { parts.append(body) }
        if !p.files.isEmpty {
            parts.append(AwayFormat.italic(p.files.count == 1 ? "1 file below" : "\(p.files.count) files below"))
        }
        return parts.joined(separator: "\n\n")
    }

    /// Open buttons into the Mini App, when it's running: the chat, and each HTML file.
    static func buttons(_ p: PhoneSend, miniApp: URL?) -> [[ChannelButton]] {
        guard let base = miniApp, var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return [] }
        var rows: [[ChannelButton]] = []
        for (i, f) in p.files.enumerated() where f.kind == .html {
            c.queryItems = [URLQueryItem(name: "sent", value: p.id), URLQueryItem(name: "file", value: String(i))]
            if let u = c.url { rows.append([ChannelButton(label: "Open " + f.name, data: "", webApp: u.absoluteString)]) }
        }
        if let chat = p.chatID {
            c.queryItems = [URLQueryItem(name: "chat", value: chat)]
            if let u = c.url { rows.append([ChannelButton(label: "Open chat", data: "", webApp: u.absoluteString)]) }
        }
        return rows
    }

    // MARK: Disk

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    private func forget(_ ids: [String]) {
        for id in ids { try? FileManager.default.removeItem(at: Self.dir(id)) }
        all.removeAll { ids.contains($0.id) }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        if let d = try? Self.encoder.encode(all) { try? d.write(to: Self.index, options: .atomic) }
    }
}
