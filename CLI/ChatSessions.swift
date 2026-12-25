import Foundation
import Darwin

/// Harness sessions: an engine (`claude -p` stream-json, `codex app-server`)
/// on pipes, owned by the daemon so it keeps running when the app quits.
/// Every line in and out is appended to a log on disk, which is replayed to
/// whoever attaches; the daemon doesn't interpret the engine's protocol.
final class ChatSessions {
    static var dir: URL { PitwallPaths.support.appendingPathComponent("chats", isDirectory: true) }
    static func logURL(_ id: String) -> URL { dir.appendingPathComponent(id + ".log") }

    final class Chat {
        let id: String
        var pid: pid_t = 0
        var stdin: Int32 = -1
        var alive = false
        var exitCode: Int32?
        var cwd: String?
        var startedAt = Date()
        var lastOutputAt: Date?
        let log: FileHandle
        /// Lines in the log (o/i/m), so attaching clients can resume from a count.
        var lines = 0
        var clients: [SessionDaemon.Client] = []
        var partial = Data()
        var readSource: DispatchSourceRead?
        var procSource: DispatchSourceProcess?

        init?(id: String) {
            self.id = id
            let url = ChatSessions.logURL(id)
            try? FileManager.default.createDirectory(at: ChatSessions.dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let h = try? FileHandle(forUpdating: url) else { return nil }
            log = h
            let data = h.readDataToEndOfFile()
            lines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
            // A torn last line (crash mid-write) would glue onto the next one.
            if let last = data.last, last != 0x0A { h.write(Data([0x0A])); lines += 1 }
        }

        func info() -> SessionInfo {
            SessionInfo(id: id, pid: pid, alive: alive, exitCode: exitCode, cwd: cwd, startedAt: startedAt,
                        lastOutputAt: lastOutputAt, attached: !clients.isEmpty)
        }

        /// Appends (unless ephemeral) and broadcasts one tagged line. Must run on the daemon queue.
        func emit(_ tag: Character, _ payload: Data) {
            var line = Data([tag.asciiValue!, 0x09])
            line.append(payload)
            line.append(0x0A)
            if tag != "e" {
                log.seekToEndOfFile()
                log.write(line)
                lines += 1
            }
            clients.removeAll { c in c.writeQueue.sync { c.closed } }
            clients.forEach { $0.send(line) }
        }

        func meta(_ obj: [String: Any]) {
            if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) { emit("m", d) }
        }

        /// The log from line `from` on, as it would have been sent live.
        func replay(from: Int) -> Data {
            log.seek(toFileOffset: 0)
            let data = log.readDataToEndOfFile()
            log.seekToEndOfFile()
            guard from > 0 else { return data }
            var n = 0
            for (i, b) in data.enumerated() where b == 0x0A {
                n += 1
                if n == from { return data.subdata(in: (i + 1)..<data.count) }
            }
            return Data()
        }
    }

    private let q: DispatchQueue
    private let logLine: (String) -> Void
    private var chats: [String: Chat] = [:]

    init(queue: DispatchQueue, log: @escaping (String) -> Void) {
        q = queue
        logLine = log
    }

    // MARK: Connections

    /// Serves one `chat` connection until the client goes away.
    func serve(_ fd: Int32, _ req: DaemonRequest, pending: Data) {
        guard let id = req.id, !id.isEmpty, !id.contains("/"), !id.hasPrefix(".") else {
            UnixSocket.writeAll(fd, Wire.line(DaemonResponse(ok: false, error: "bad id"))); close(fd); return
        }
        let client = SessionDaemon.Client(fd: fd)
        var failure: String?
        q.sync {
            let chat = chats[id] ?? Chat(id: id)
            guard let chat else { failure = "can't open log"; return }
            chats[id] = chat
            var created = false
            if !chat.alive, req.spawn == true, let argv = req.argv, !argv.isEmpty {
                if let err = spawn(chat, argv: argv, cwd: req.cwd, env: req.env ?? [:]) { failure = err; return }
                created = true
            }
            let from = max(0, req.fromLine ?? 0)
            client.send(Wire.line(DaemonResponse(ok: true, session: chat.info(), created: created,
                                                 replayLines: max(0, chat.lines - from))))
            // Replay and registration happen together on `q`, so no line is
            // missed or sent twice.
            let past = chat.replay(from: from)
            if !past.isEmpty { client.send(past) }
            if chat.alive { chat.clients.append(client) } else { client.close() }
        }
        if let failure {
            UnixSocket.writeAll(fd, Wire.line(DaemonResponse(ok: false, error: failure))); close(fd); return
        }

        // Lines from the client go to the engine.
        var buf = pending
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.subdata(in: buf.startIndex..<nl)
                buf = Data(buf[buf.index(after: nl)...])
                guard !line.isEmpty else { continue }
                q.sync {
                    guard let chat = chats[id], chat.alive else { return }
                    var out = line
                    out.append(0x0A)
                    UnixSocket.writeAll(chat.stdin, out)
                    chat.emit("i", line)
                }
            }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            buf.append(chunk, count: n)
        }
        q.sync { chats[id]?.clients.removeAll { $0 === client } }
        client.writeQueue.sync { client.closed = true }
        close(fd)
    }

    func list() -> [SessionInfo] {
        q.sync { chats.values.map { $0.info() } }
    }

    /// Ends the engine (its process group). Returns false if there's no such chat.
    func kill(_ id: String) -> Bool {
        q.sync {
            guard let chat = chats[id] else { return false }
            if chat.alive, chat.pid > 0 {
                Darwin.kill(-chat.pid, SIGTERM)
                let pid = chat.pid
                q.asyncAfter(deadline: .now() + 3) { if chat.alive, chat.pid == pid { Darwin.kill(-pid, SIGKILL) } }
            }
            return true
        }
    }

    func hangUpAll() {
        q.sync { for c in chats.values where c.alive && c.pid > 0 { Darwin.kill(-c.pid, SIGTERM) } }
    }

    // MARK: Spawning

    /// Must be called on `q`. Returns an error, or nil once the engine runs.
    private func spawn(_ chat: Chat, argv: [String], cwd: String?, env extra: [String: String]) -> String? {
        var env = PitwallEnv.scrubbed(ProcessInfo.processInfo.environment)
        for (k, v) in extra { env[k] = v }
        env[PitwallEnv.sessionID] = chat.id
        let shell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        // Through a login shell so PATH matches the user's terminal; `exec`
        // makes the engine the process we watch. Anything the shell's rc files
        // print isn't JSON, and readers skip it.
        let args = [shell, "-l", "-i", "-c", "exec " + argv.map(shellQuote).joined(separator: " ")]

        var inPipe: [Int32] = [-1, -1], outPipe: [Int32] = [-1, -1]
        guard pipe(&inPipe) == 0, pipe(&outPipe) == 0 else { return "pipe failed" }
        let errPath = ChatSessions.dir.appendingPathComponent(chat.id + ".stderr").path

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, errPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        for fd in [inPipe[0], inPipe[1], outPipe[0], outPipe[1]] { posix_spawn_file_actions_addclose(&actions, fd) }
        let dir = cwd ?? env["HOME"] ?? "/"
        if #available(macOS 26.0, *) {
            posix_spawn_file_actions_addchdir(&actions, dir)
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, dir)
        }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Own process group, so ending the session ends what it started.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let cArgv = args.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgv.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, shell, &actions, &attr, cArgv, cEnv)
        close(inPipe[0]); close(outPipe[1])
        guard rc == 0 else {
            close(inPipe[1]); close(outPipe[0])
            logLine("chat \(chat.id): spawn failed (\(rc))")
            return "spawn failed: \(String(cString: strerror(rc)))"
        }
        _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL) | O_NONBLOCK)

        chat.pid = pid
        chat.stdin = inPipe[1]
        chat.alive = true
        chat.exitCode = nil
        chat.cwd = dir
        chat.startedAt = Date()
        chat.partial = Data()
        chat.meta(["start": ISO8601DateFormatter().string(from: Date()), "argv": argv, "cwd": dir])
        logLine("chat \(chat.id) started pid=\(pid) argv=\(argv.prefix(3))")

        let out = outPipe[0]
        let rs = DispatchSource.makeReadSource(fileDescriptor: out, queue: q)
        var buf = [UInt8](repeating: 0, count: 65536)
        rs.setEventHandler { [weak self, weak chat] in
            guard let chat else { return }
            while true {
                let n = read(out, &buf, buf.count)
                if n > 0 {
                    chat.partial.append(contentsOf: buf[0..<n])
                    chat.lastOutputAt = Date()
                    while let nl = chat.partial.firstIndex(of: 0x0A) {
                        let line = chat.partial.subdata(in: chat.partial.startIndex..<nl)
                        chat.partial = Data(chat.partial[chat.partial.index(after: nl)...])
                        if !line.isEmpty { chat.emit(Self.isEphemeral(line) ? "e" : "o", line) }
                    }
                    continue
                }
                if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
                self?.finish(chat)
                return
            }
        }
        rs.setCancelHandler { close(out) }
        rs.resume()
        chat.readSource = rs

        let ps = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: q)
        ps.setEventHandler { [weak self, weak chat] in
            guard let chat else { return }
            self?.q.asyncAfter(deadline: .now() + 0.2) { self?.finish(chat) }
        }
        ps.resume()
        chat.procSource = ps
        return nil
    }

    /// Streaming deltas: shown live, but the finished message carries the
    /// same text, so the log skips them (they would be most of its size).
    static func isEphemeral(_ line: Data) -> Bool {
        let head = String(decoding: line.prefix(96), as: UTF8.self)
        // Streaming pieces (the finished item is logged) and Codex chatter.
        return head.hasPrefix("{\"type\":\"stream_event\"")
            || head.contains("/delta\"") || head.contains("Delta\"") || head.contains("\"codex/event/")
            || head.contains("\"turn/moderationMetadata\"") || head.contains("\"account/rateLimits/updated\"")
    }

    /// Must be called on `q`.
    private func finish(_ chat: Chat) {
        guard chat.alive else { return }
        chat.alive = false
        var status: Int32 = 0
        for _ in 0..<40 {
            if waitpid(chat.pid, &status, WNOHANG) == chat.pid {
                chat.exitCode = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                break
            }
            usleep(5_000)
        }
        if !chat.partial.isEmpty { chat.emit("o", chat.partial); chat.partial = Data() }
        chat.readSource?.cancel()
        chat.procSource?.cancel()
        close(chat.stdin)
        chat.stdin = -1
        var m: [String: Any] = ["exit": Int(chat.exitCode ?? -1)]
        if let err = try? String(contentsOfFile: ChatSessions.dir.appendingPathComponent(chat.id + ".stderr").path, encoding: .utf8),
           chat.exitCode != 0, !err.isEmpty {
            m["stderr"] = String(err.suffix(2000))
        }
        chat.meta(m)
        logLine("chat \(chat.id) exited code=\(chat.exitCode ?? -1)")
        chat.clients.forEach { $0.close() }
        chat.clients.removeAll()
    }
}
