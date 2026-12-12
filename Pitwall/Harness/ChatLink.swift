import Foundation

/// One connection to a harness session in the daemon: the log replayed from a
/// line, then live lines; lines written here go to the engine's stdin.
final class ChatLink {
    struct Start {
        var argv: [String]
        var cwd: String?
        var env: [String: String]
    }

    enum Event {
        /// The daemon's ack: is the engine running, did this connection start it.
        case attached(alive: Bool, created: Bool)
        case line(tag: Character, json: Data)
        /// The log so far has been delivered (all of it in the same batch).
        case caughtUp
        case failed(String)
        case closed
    }

    private let fd: Int32
    private let writeQueue = DispatchQueue(label: "pitwall.chatlink.write")
    private final class Flag { var closed = false }
    private let flag = Flag()

    /// Connects and starts reading; events arrive on the main queue.
    init?(id: String, fromLine: Int, spawn: Start?, onEvent: @escaping (Event) -> Void) {
        Sessions.ensureDaemon()
        guard let fd = try? UnixSocket.connect(PitwallPaths.daemonSocket.path) else { return nil }
        self.fd = fd
        var req = DaemonRequest(op: .chat, id: id)
        req.fromLine = fromLine
        if let spawn {
            req.spawn = true
            req.argv = spawn.argv
            req.cwd = spawn.cwd
            req.env = spawn.env
        }
        UnixSocket.writeAll(fd, Wire.line(req))
        Thread.detachNewThread { [fd] in
            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 65536)
            var acked = false
            var caughtUp = false
            var ackedAt = Date()
            var batch: [Event] = []
            func flush() {
                guard !batch.isEmpty else { return }
                let b = batch
                batch.removeAll()
                DispatchQueue.main.async { b.forEach(onEvent) }
            }
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                buf.append(chunk, count: n)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: buf.startIndex..<nl)
                    buf = Data(buf[buf.index(after: nl)...])
                    if !acked {
                        acked = true
                        guard let res = try? Wire.decoder.decode(DaemonResponse.self, from: line), res.ok else {
                            let err = (try? Wire.decoder.decode(DaemonResponse.self, from: line))?.error ?? "bad reply"
                            batch.append(.failed(err))
                            continue
                        }
                        batch.append(.attached(alive: res.session?.alive ?? false, created: res.created ?? false))
                        ackedAt = Date()
                        continue
                    }
                    guard line.count > 2, line[line.startIndex + 1] == 0x09 else { continue }
                    let tag = Character(UnicodeScalar(line[line.startIndex]))
                    batch.append(.line(tag: tag, json: line.subdata(in: (line.startIndex + 2)..<line.endIndex)))
                }
                // The replay comes in many chunks: hold them until the socket goes
                // quiet, so the whole transcript lands in one update instead of
                // visibly scrolling past. Live lines go as they come.
                if acked && !caughtUp {
                    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let more = poll(&p, 1, 40) > 0
                    if more && Date().timeIntervalSince(ackedAt) < 3 { continue }
                    caughtUp = true
                    batch.append(.caughtUp)
                }
                flush()
            }
            Darwin.close(fd)
            if acked && !caughtUp { batch.append(.caughtUp) }
            batch.append(.closed)
            flush()
        }
    }

    func send(_ json: Data) {
        var line = json
        line.append(0x0A)
        writeQueue.async { [fd, flag] in
            if flag.closed { return }
            if !UnixSocket.writeAll(fd, line) { flag.closed = true }
        }
    }

    func send(_ obj: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: obj) { send(d) }
    }

    func close() {
        // The reader thread closes the descriptor when it sees the hangup.
        writeQueue.async { [fd, flag] in
            if flag.closed { return }
            flag.closed = true
            shutdown(fd, SHUT_RDWR)
        }
    }

    deinit { close() }
}
