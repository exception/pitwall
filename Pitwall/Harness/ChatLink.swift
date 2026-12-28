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
        case attached(alive: Bool, created: Bool, pid: Int32, replayLines: Int?)
        case line(tag: Character, json: [String: Any]?)
        /// The log so far has been delivered.
        case caughtUp
        case failed(String)
        case closed
    }

    /// Publish in order, giving the run loop a chance to draw between slices.
    /// Only the reader waits, limiting the amount of decoded history held in memory.
    private static func deliver(_ events: [Event], to receive: @escaping (Event) -> Void) {
        let done = DispatchSemaphore(value: 0)
        func slice(from start: Int) {
            let deadline = DispatchTime.now() + .milliseconds(5)
            for i in start..<events.count {
                receive(events[i])
                if i + 1 < events.count, DispatchTime.now() >= deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { slice(from: i + 1) }
                    return
                }
            }
            done.signal()
        }
        DispatchQueue.main.async { slice(from: 0) }
        done.wait()
    }

    /// One line of the log.
    static func event(_ line: Data) -> Event {
        guard line.count > 2, line[line.startIndex + 1] == 0x09 else { return .line(tag: "?", json: nil) }
        return .line(tag: Character(UnicodeScalar(line[line.startIndex])),
                     json: try? JSONSerialization.jsonObject(with: line.dropFirst(2)) as? [String: Any])
    }

    private let fd: Int32
    private let writeQueue = DispatchQueue(label: "pitwall.chatlink.write")
    private final class Flag { var closed = false }
    private let flag = Flag()

    /// Connects and starts reading; events arrive on the main queue.
    convenience init?(id: String, fromLine: Int, spawn: Start?, onEvent: @escaping (Event) -> Void) {
        Sessions.ensureDaemon()
        guard let fd = try? UnixSocket.connect(PitwallPaths.daemonSocket.path) else { return nil }
        self.init(fd: fd, id: id, fromLine: fromLine, spawn: spawn, onEvent: onEvent)
    }

    init(fd: Int32, id: String, fromLine: Int, spawn: Start?, onEvent: @escaping (Event) -> Void) {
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
        Thread.detachNewThread { [fd, flag, writeQueue] in
            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 65536)
            var acked = false
            var caughtUp = false
            var remaining: Int?
            var batch: [Event] = []
            var scanned = 0
            func flush() {
                guard !batch.isEmpty else { return }
                ChatLink.deliver(batch, to: onEvent)
                batch.removeAll(keepingCapacity: true)
            }
            func finishReplay() {
                caughtUp = true
                batch.append(.caughtUp)
            }
            reading: while true {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                buf.append(chunk, count: n)
                var start = 0
                while let nl = buf[scanned...].firstIndex(of: 0x0A) {
                    let line = buf[start..<nl]
                    start = nl + 1
                    scanned = start
                    if !acked {
                        let res = try? Wire.decoder.decode(DaemonResponse.self, from: line)
                        guard let res, res.ok else {
                            batch.append(.failed(res?.error ?? "Bad reply from the session daemon."))
                            break reading
                        }
                        // A quiet socket is not a replay boundary. The previous
                        // daemon can spend seconds seeking to the requested line.
                        remaining = res.replayLines ?? ChatLog.remainingLines(ChatLog.url(id), fromLine: fromLine)
                        if remaining == nil && res.session?.alive == true {
                            batch.append(.failed("Couldn't read the conversation log. Reopen the chat to try again."))
                            break reading
                        }
                        acked = true
                        batch.append(.attached(alive: res.session?.alive ?? false, created: res.created ?? false,
                                               pid: res.session?.pid ?? 0, replayLines: remaining))
                        if remaining == 0 { finishReplay() }
                        flush()
                        continue
                    }
                    // Even a torn log line counts towards the daemon's resume cursor.
                    batch.append(ChatLink.event(line))
                    if !caughtUp, let left = remaining, line.first != UInt8(ascii: "e") {
                        remaining = left - 1
                        if left == 1 { finishReplay() }
                    }
                    if batch.count >= 96 { flush() }
                }
                if start > 0 { buf = Data(buf[start...]) }
                scanned = buf.count
                flush()
            }
            // Serialize final close with queued sends and shutdown. Once the OS
            // reuses the descriptor a late deinit must not close another chat.
            writeQueue.async {
                flag.closed = true
                Darwin.close(fd)
            }
            if !acked && batch.isEmpty { batch.append(.failed("The session daemon disconnected.")) }
            if acked && !caughtUp {
                // A stopped engine closes the socket at the end of its history.
                // EOF is an exact fallback if its log couldn't be mapped.
                if remaining == nil { finishReplay() }
                else { batch.append(.failed("The connection closed before the full conversation loaded.")) }
            }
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
