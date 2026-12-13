import SwiftUI

/// A `!` command typed in the composer, like Claude Code's bash mode: it runs
/// in the chat's folder, and its output goes to the agent with the next message
/// (or at once, with Send now).
final class ShellRun: ObservableObject, Identifiable {
    let id = "sh-" + UUID().uuidString.prefix(8).lowercased()
    let command: String
    let cwd: String
    @Published private(set) var stdout = ""
    @Published private(set) var stderr = ""
    @Published private(set) var exitCode: Int32?
    @Published private(set) var stopped = false
    private var process: Process?

    var running: Bool { exitCode == nil }

    init(command: String, cwd: String, env: [String: String] = [:]) {
        self.command = command
        self.cwd = cwd
        start(env: env)
    }

    private func start(env extra: [String: String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        // A login shell, so PATH and the rest are what a terminal would have.
        p.arguments = ["-l", "-c", command]
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("PITWALL_") }
        env.merge(extra) { $1 }
        env["NO_COLOR"] = "1"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            guard !s.isEmpty else { return }
            DispatchQueue.main.async { self?.stdout += s }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            guard !s.isEmpty else { return }
            DispatchQueue.main.async { self?.stderr += s }
        }
        p.terminationHandler = { [weak self] p in
            // What's left in the pipes first, then the end.
            let restOut = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let restErr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.stdout += restOut
                self.stderr += restErr
                self.exitCode = p.terminationStatus
                self.process = nil
            }
        }
        do {
            try p.run()
            process = p
        } catch {
            stderr = error.localizedDescription
            exitCode = 127
        }
    }

    func stop() {
        guard let p = process, p.isRunning else { return }
        stopped = true
        p.interrupt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
    }

    /// What the agent reads: Claude Code's own bash-mode tags.
    var context: String {
        var err = ShellBlock.clean(stderr)
        if stopped { err += (err.isEmpty ? "" : "\n") + "[stopped by the user]" }
        else if let c = exitCode, c != 0 { err += (err.isEmpty ? "" : "\n") + "[exit code \(c)]" }
        return ShellBlock(command: command, stdout: ShellBlock.clean(stdout), stderr: err).tagged
    }
}

/// A `!` command and its output inside a sent message.
struct ShellBlock: Equatable {
    var command: String
    var stdout: String
    var stderr: String

    static let limit = 30_000

    var tagged: String {
        "<bash-input>\(command)</bash-input>\n<bash-stdout>\(Self.trim(stdout))</bash-stdout><bash-stderr>\(Self.trim(stderr))</bash-stderr>"
    }

    /// The blocks in a message, and the words the user typed with them.
    static func parse(_ message: String) -> (blocks: [ShellBlock], text: String)? {
        guard message.contains("<bash-input>") else { return nil }
        let re = try! NSRegularExpression(pattern: #"<bash-input>(.*?)</bash-input>\s*<bash-stdout>(.*?)</bash-stdout>\s*<bash-stderr>(.*?)</bash-stderr>\s*"#,
                                          options: .dotMatchesLineSeparators)
        let ns = message as NSString
        let matches = re.matches(in: message, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        let blocks = matches.map { m in
            ShellBlock(command: ns.substring(with: m.range(at: 1)), stdout: ns.substring(with: m.range(at: 2)), stderr: ns.substring(with: m.range(at: 3)))
        }
        let rest = re.stringByReplacingMatches(in: message, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        return (blocks, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Terminal output as text: no colour codes, progress lines collapsed to their last state.
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\x{1B}\][^\x{07}]*\x{07}"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "\r\n", with: "\n")
        t = t.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(separator: "\r", omittingEmptySubsequences: false).last.map(String.init) ?? "" }
            .joined(separator: "\n")
        return t.trimmingCharacters(in: .newlines)
    }

    /// Long output keeps its end, where the result usually is.
    static func trim(_ s: String) -> String {
        guard s.count > limit else { return s }
        return "[… earlier output trimmed]\n" + s.suffix(limit)
    }
}

extension Theme {
    /// Shell (`!`) commands, pink like Claude Code's bash mode.
    static let shell = dynamic(light: hex(0xC2337A), dark: hex(0xFD5DB1))
}

/// The look shared by a running `!` command and one already sent.
struct ShellCardBody: View {
    let command: String
    let output: String
    let status: AnyView
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("!").font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(Color(ns: Theme.shell))
                Text(command).font(.system(size: 12.5, design: .monospaced)).lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 8)
                status
            }
            if !output.isEmpty {
                let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
                let long = lines.count > 12
                Text(open || !long ? output : lines.suffix(12).joined(separator: "\n"))
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.primary.opacity(0.8))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if long {
                    Button(open ? "Show less" : "Show all \(lines.count) lines") { withAnimation(Motion.when(Motion.ease(0.22))) { open.toggle() } }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.blue))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(ns: Theme.shell).opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(ns: Theme.shell).opacity(0.25)))
    }
}

/// A `!` command that was sent to the agent, in the transcript.
struct ShellBlockCard: View {
    let block: ShellBlock
    var body: some View {
        let failed = block.stderr.contains("[exit code ") || block.stderr.contains("[stopped by the user]")
        ShellCardBody(command: block.command,
                      output: [block.stdout, block.stderr].filter { !$0.isEmpty }.joined(separator: "\n"),
                      status: AnyView(Image(systemName: failed ? "xmark.circle" : "checkmark.circle")
                        .font(.system(size: 12)).foregroundStyle(failed ? Color(ns: Theme.red) : Color.secondary)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Shell command \(block.command)")
    }
}

/// A `!` command not sent yet: live output, Stop, Send now, Discard.
struct ShellRunCard: View {
    @ObservedObject var run: ShellRun
    @ObservedObject var session: HarnessSession
    let agentName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ShellCardBody(command: run.command,
                          output: [ShellBlock.clean(run.stdout), ShellBlock.clean(run.stderr)].filter { !$0.isEmpty }.joined(separator: "\n"),
                          status: AnyView(status))
            HStack(spacing: 10) {
                Text(run.running ? "Running in \((run.cwd as NSString).abbreviatingWithTildeInPath)"
                     : "Goes to \(agentName) with your next message")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                Spacer()
                if run.running {
                    Button("Stop") { run.stop() }.buttonStyle(.action(.secondary))
                } else {
                    Button("Discard") { session.discardShell(run.id) }.buttonStyle(.action(.secondary))
                    Button("Send now") { session.send("") }.buttonStyle(.action(.primary))
                        .help("Send the output to \(agentName) now")
                }
            }
            .padding(.horizontal, 4)
        }
    }

    @ViewBuilder private var status: some View {
        if run.running {
            ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
        } else if run.stopped {
            Text("Stopped").font(.system(size: 11)).foregroundStyle(.secondary)
        } else if let c = run.exitCode, c != 0 {
            Text("Exit \(c)").font(.system(size: 11, weight: .medium)).foregroundStyle(Color(ns: Theme.red))
        } else {
            Image(systemName: "checkmark.circle").font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}
