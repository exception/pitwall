import Foundation

/// Codex's models, asked of `codex app-server` itself: at launch, and again
/// when a picker opens if the list is over an hour old. Cached on disk, so
/// pickers have the real list right away (new models like GPT-6.3-Astra,
/// and each model's own efforts and speeds).
final class CodexModels: ObservableObject {
    static let shared = CodexModels()

    @Published private(set) var list: [ModelOption]?
    private var fetchedAt: Date?
    private var fetching = false
    private static var cacheURL: URL { PitwallPaths.support.appendingPathComponent("codex-models.json") }

    private init() {
        if let d = try? Data(contentsOf: Self.cacheURL),
           let raw = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            let l = CodexEngine.parseModels(raw)
            if !l.isEmpty { list = l }
        }
    }

    /// A `model/list` reply's data: becomes the list and the cache.
    func adopt(_ data: [[String: Any]]) {
        let l = CodexEngine.parseModels(data)
        guard !l.isEmpty else { return }
        list = l
        fetchedAt = Date()
        if let d = try? JSONSerialization.data(withJSONObject: data) { try? d.write(to: Self.cacheURL, options: .atomic) }
    }

    /// Asks Codex again unless it answered within the hour.
    func refresh(force: Bool = false) {
        guard !fetching, force || fetchedAt.map({ Date().timeIntervalSince($0) > 3600 }) ?? true else { return }
        fetching = true
        DispatchQueue.global(qos: .utility).async {
            let data = Self.fetch()
            DispatchQueue.main.async {
                self.fetching = false
                if let data { self.adopt(data) }
            }
        }
    }

    /// One short-lived app-server: initialize, model/list, done. Through a
    /// login shell, so it finds the same `codex` as the user's terminal.
    private static func fetch() -> [[String: Any]]? {
        let p = Process()
        let bin = HarnessSessions.binary("codex")
        if bin.hasPrefix("/") {
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = CodexEngine.serverArguments
        } else {
            let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
            p.executableURL = URL(fileURLWithPath: shell)
            let command = ([bin] + CodexEngine.serverArguments).map(shellQuote).joined(separator: " ")
            p.arguments = ["-l", "-c", "exec " + command]
        }
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        defer { if p.isRunning { p.terminate() } }
        let lines: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["clientInfo": ["name": "pitwall", "version": CodexEngine.appVersion]]],
            ["jsonrpc": "2.0", "method": "initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "model/list", "params": [String: Any]()],
        ]
        for l in lines {
            guard let d = try? JSONSerialization.data(withJSONObject: l) else { return nil }
            input.fileHandleForWriting.write(d + Data("\n".utf8))
        }
        // Read until the model/list reply, for at most 20 seconds.
        let deadline = Date().addingTimeInterval(20)
        var buffer = Data()
        let fd = output.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 500) >= 0 else { return nil }
            if pfd.revents == 0 { continue }
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any], o["id"] as? Int == 2 else { continue }
                return (o["result"] as? [String: Any])?["data"] as? [[String: Any]]
            }
        }
        return nil
    }
}
