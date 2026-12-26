import Foundation

/// Short-lived CLI queries, off the main thread. Use the same login shell as
/// chats, and keep stdout private (it can contain tokens and entire tool schemas).
final class AgentProbe {
    enum Failure: Error {
        case launch, timeout, command, response
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let deadline: ContinuousClock.Instant
    private var buffer = Data()

    init(_ engine: EngineKind, arguments: [String], cwd: String?, timeout: Duration, usesStdin: Bool = false,
         binary: String? = nil) throws {
        deadline = .now + timeout
        let bin = binary ?? HarnessSessions.binary(engine.rawValue)
        // Folder-scoped checks use the same shell startup and environment
        // as chat sessions. Keep the app's background model query noninteractive.
        var env = ProcessInfo.processInfo.environment
        var shellFlags = ["-l"]
        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
            env = PitwallEnv.scrubbed(env)
            env["NO_COLOR"] = "1"
            shellFlags.append("-i")
        }
        if bin.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: bin)
            process.arguments = arguments
        } else {
            let shell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = shellFlags + ["-c", "exec " + ([bin] + arguments).map(shellQuote).joined(separator: " ")]
        }
        process.environment = env
        process.standardInput = usesStdin ? input : FileHandle.nullDevice
        // A missing or older CLI may exit before the initialize request.
        if usesStdin { _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        do { try process.run() } catch { throw Failure.launch }
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    private func checkTime() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.timeout }
    }

    /// A bounded line reader so a hung server can't hang Settings, even if
    /// a descendant keeps the pipe open. Codex replies can span many reads.
    private func nextLine() throws -> Data? {
        let fd = output.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 65536)
        var start = buffer.startIndex
        while true {
            try checkTime()
            if let nl = buffer[start...].firstIndex(of: 0x0A) {
                let line = buffer[..<nl]
                buffer.removeSubrange(...nl)
                return line
            }
            start = buffer.endIndex
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 150) < 0 {
                if errno == EINTR { continue }
                throw Failure.command
            }
            if pfd.revents == 0 { continue }
            let n = read(fd, &chunk, chunk.count)
            if n == 0 {
                defer { buffer = Data() }
                return buffer.isEmpty ? nil : buffer
            }
            guard n > 0, buffer.count + n <= 32 * 1024 * 1024 else { throw Failure.response }
            buffer.append(contentsOf: chunk[..<n])
        }
    }

    func finish(onLine: (String) -> Void = { _ in }) throws {
        while let line = try nextLine() { onLine(String(decoding: line, as: UTF8.self)) }
        while process.isRunning {
            try checkTime()
            usleep(20_000)
        }
        guard process.terminationStatus == 0 else { throw process.terminationStatus == 127 ? Failure.launch : Failure.command }
    }

    private func send(_ message: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: message)
        try input.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))
    }

    /// One app-server for the whole list. Ignore notifications between pages.
    func codexList(_ method: String, params: [String: Any] = [:]) throws -> [[String: Any]] {
        let client = ["name": "pitwall", "version": CodexEngine.appVersion]
        try send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["clientInfo": client]])
        try send(["jsonrpc": "2.0", "method": "initialized"])
        var params = params
        var id = 2
        var rows: [[String: Any]] = []
        func request() throws {
            try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        }
        try request()
        while let line = try nextLine() {
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  o["id"] as? Int == id, o["method"] == nil else { continue }
            guard let result = o["result"] as? [String: Any], let page = result["data"] as? [[String: Any]] else {
                throw Failure.response
            }
            rows += page
            guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty else { return rows }
            guard cursor != params["cursor"] as? String, id < 100 else { throw Failure.response }
            params["cursor"] = cursor
            id += 1
            try request()
        }
        throw Failure.command
    }
}
