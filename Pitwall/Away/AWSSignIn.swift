import AppKit

/// AWS SSO from the phone. `aws sso login` normally finishes on a localhost
/// page, so it needs this Mac's browser. With a device code any browser can
/// approve it: Pitwall runs the CLI here, sends the link and code to the phone,
/// and the CLI saves the token itself. No credentials pass through Pitwall,
/// the Mini App or the chat service. Main thread only.
final class AWSSignIn: ObservableObject {
    static let shared = AWSSignIn()

    /// Something `aws sso login` can sign in to: an `[sso-session x]`, or an
    /// older profile with its own start URL.
    struct Target: Equatable {
        enum Kind { case session, profile }
        var name: String
        var kind: Kind
        /// The profiles that get credentials from it.
        var profiles: [String]
        /// The AWS access portal. With Google (or another identity provider) the
        /// code link gets lost on the way through the login, so the browser has
        /// to be logged in here before opening it.
        var portal: URL? = nil
        var argument: String { (kind == .session ? "--sso-session=" : "--profile=") + name }
    }

    struct Attempt: Identifiable {
        enum Status: String { case starting, waiting, done, failed }
        var id = "aws-" + UUID().uuidString.prefix(8).lowercased()
        var target: Target
        /// Who asked, for the message ("Claude · Pitwall · Deploy staging").
        var who: String
        var status: Status = .starting
        var code: String?
        var url: URL?
        var error: String?
        /// Agents (chats and tiles) to tell when it ends.
        var wake: Set<String> = []
        /// Asked for in the chat service, so failures are told there too.
        var fromPhone = false
        /// Post the link to the paired chat (the Mini App shows it itself).
        var posts = false
        /// Asked in a chat, which shows its own card: post only once you're
        /// away or haven't answered for a while.
        var postsLater = false
        /// Open the page in this Mac's browser as soon as there's a code.
        var opensHere = false
        var startedAt = Date()
        var refs: [MessageRef] = []
        var isOpen: Bool { status == .starting || status == .waiting }
    }

    /// The latest attempt per target name.
    @Published private(set) var attempts: [String: Attempt] = [:]
    private var processes: [String: Process] = [:]
    private var activities: [String: NSObjectProtocol] = [:]
    private var asked: [String: [Date]] = [:]

    static let perHour = 5
    /// AWS codes last 10 minutes; this only catches a CLI that hangs.
    static let timeout: TimeInterval = 11 * 60
    /// A code takes a second or two.
    static var codeTimeout: TimeInterval { isTestInstance ? 6 : 30 }

    func find(_ id: String) -> Attempt? { attempts.values.first { $0.id == id } }

    // MARK: The AWS config

    private static var env: [String: String] { ProcessInfo.processInfo.environment }
    private static var isTestInstance: Bool { env["PITWALL_HOME"]?.isEmpty == false }

    private static var configFile: URL {
        if let f = env["AWS_CONFIG_FILE"], !f.isEmpty { return URL(fileURLWithPath: (f as NSString).expandingTildeInPath) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws/config")
    }

    static var binary: String? {
        if isTestInstance, let b = env["PITWALL_AWS_BIN"], !b.isEmpty { return b }
        return ["/opt/homebrew/bin/aws", "/usr/local/bin/aws", NSHomeDirectory() + "/.local/bin/aws"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private var cached: (stamp: Date?, targets: [Target]) = (nil, [])

    /// What the user's config can sign in to; reread when the file changes.
    var targets: [Target] {
        let f = Self.configFile
        let stamp = (try? FileManager.default.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date
        guard let stamp else { return [] }
        if stamp != cached.stamp { cached = (stamp, Self.targets(in: (try? String(contentsOf: f, encoding: .utf8)) ?? "")) }
        return cached.targets
    }

    static func targets(in config: String) -> [Target] {
        var sessions: [(name: String, portal: URL?)] = []
        var profiles: [(name: String, session: String?, portal: URL?)] = []
        var inProfile = false, inSession = false
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), let end = line.firstIndex(of: "]") {
                let parts = line[line.index(after: line.startIndex)..<end].split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
                let name = parts.count > 1 ? parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) : ""
                inProfile = false
                inSession = false
                if parts.first == "sso-session", !name.isEmpty { sessions.append((name, nil)); inSession = true }
                else if parts.first == "profile", !name.isEmpty { profiles.append((name, nil, nil)); inProfile = true }
                else if parts == ["default"] { profiles.append(("default", nil, nil)); inProfile = true }
                continue
            }
            guard inProfile || inSession, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if key == "sso_session", inProfile { profiles[profiles.count - 1].session = value }
            if key == "sso_start_url", let u = URL(string: value), u.scheme == "https" {
                if inSession { sessions[sessions.count - 1].portal = u } else { profiles[profiles.count - 1].portal = u }
            }
        }
        return sessions.map { s in Target(name: s.name, kind: .session, profiles: profiles.filter { $0.session == s.name }.map(\.name), portal: s.portal) }
            + profiles.filter { $0.session == nil && $0.portal != nil }.map { Target(name: $0.name, kind: .profile, profiles: [$0.name], portal: $0.portal) }
    }

    /// A session or profile name (or nothing, when there's only one) to a target.
    static func resolve(_ name: String?, in targets: [Target]) -> Result<Target, PhoneError> {
        guard !targets.isEmpty else {
            return .failure(PhoneError(message: "No SSO sessions in ~/.aws/config. Set one up with: aws configure sso"))
        }
        let names = targets.map(\.name).joined(separator: ", ")
        guard let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else {
            return targets.count == 1 ? .success(targets[0]) : .failure(PhoneError(message: "Which one? \(names)"))
        }
        if let t = targets.first(where: { $0.name == n }) ?? targets.first(where: { $0.profiles.contains(n) }) { return .success(t) }
        return .failure(PhoneError(message: "No SSO session or profile named \(n) in ~/.aws/config. There is: \(names)"))
    }

    /// What a reply asks you to sign in to: `aws sso login …` on a line of its
    /// own or as inline code, not a mention of it in a sentence. Without a name
    /// it could be any session.
    static func suggested(in text: String, targets: [Target]) -> [Target] {
        let pattern = #"(?m)(?:^[ \t>*$!`-]*|`[$! ]*)(?:export )?(?:AWS_PROFILE=(\S+)(?: &&|;)? +)?aws sso login((?: +--?[^\s`]+(?:[ =][^\s`-][^\s`]*)?)*)[ \t]*(?:`|$)"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return [] }
        func group(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
        let words = (group(2) ?? "").split(whereSeparator: { $0 == " " || $0 == "=" }).map(String.init)
        let named = words.firstIndex { $0 == "--sso-session" || $0 == "--profile" }.flatMap { words.indices.contains($0 + 1) ? words[$0 + 1] : nil }
        guard let name = named ?? group(1) else { return targets }
        guard case .success(let t) = resolve(name.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")), in: targets) else { return [] }
        return [t]
    }

    // MARK: The CLI's output

    /// The code, and the link that comes with it, once their whole lines have
    /// arrived. The CLI prints a link, the code on a line of its own, then a
    /// link that fills it in. That one used to carry the code
    /// ("…?user_code=ABCD-EFGH"); since December 2026 it's an opaque request.
    static func link(in output: String) -> (url: URL, code: String)? {
        guard let end = output.lastIndex(where: \.isNewline) else { return nil }
        var code: String?
        for raw in output[..<end].split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.range(of: "^[A-Z0-9]{4}-[A-Z0-9]{4}$", options: .regularExpression) != nil { code = line; continue }
            guard line.hasPrefix("https://"), !line.contains(where: \.isWhitespace), let u = URL(string: line) else { continue }
            // awsapps.com puts the query after a "#", so URLComponents doesn't see it.
            if let r = line.range(of: "user_code=") {
                let own = line[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" }
                if !own.isEmpty { return (u, String(own)) }
            }
            if let code { return (u, code) }
        }
        return nil
    }

    static func failure(in output: String) -> String {
        if output.contains("expired") { return "The code expired before it was approved" }
        if output.contains("--use-device-code") { return "This AWS CLI is too old: update it (2.22 or later)" }
        let last = output.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("https://") }
        return last.map { String($0.trimmingCharacters(in: .whitespaces).prefix(300)) } ?? "The AWS CLI stopped"
    }

    // MARK: Signing in

    /// Starts a sign-in, or joins the one already open for that session.
    /// `sender` is the asking chat or tile ("" for the user), for the hourly limit.
    func start(_ name: String?, who: String, sender: String = "", wake: String? = nil,
               posts: Bool, postsLater: Bool = false, fromPhone: Bool = false, opensHere: Bool = false) -> Result<Attempt, PhoneError> {
        let target: Target
        switch Self.resolve(name, in: targets) {
        case .failure(let e): return .failure(e)
        case .success(let t): target = t
        }
        if var a = attempts[target.name], a.isOpen {
            if let wake { a.wake.insert(wake) }
            a.fromPhone = a.fromPhone || fromPhone
            let post = posts && (fromPhone || !a.posts)
            a.posts = a.posts || posts
            // Answering here, so the phone needn't hear about it.
            if opensHere { a.postsLater = false; a.opensHere = a.status == .starting }
            attempts[target.name] = a
            if opensHere, let u = a.url { Self.open(u) }
            if post, a.status == .waiting { self.post(a) }
            return .success(a)
        }
        guard let bin = Self.binary else { return .failure(PhoneError(message: "The AWS CLI isn't installed: brew install awscli")) }
        if !sender.isEmpty {
            let recent = (asked[sender] ?? []).filter { Date().timeIntervalSince($0) < 3600 }
            guard recent.count < Self.perHour else {
                return .failure(PhoneError(message: "You've asked for \(Self.perHour) AWS sign-ins this hour. Wait for the user."))
            }
            asked[sender] = recent + [Date()]
        }

        var a = Attempt(target: target, who: who)
        if let wake { a.wake.insert(wake) }
        a.posts = posts
        a.postsLater = postsLater
        a.fromPhone = fromPhone
        a.opensHere = opensHere

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["sso", "login", target.argument, "--use-device-code", "--no-browser"]
        // The target is explicit; a stray profile in the app's environment could only break it.
        p.environment = Self.env.filter { $0.key != "AWS_PROFILE" && $0.key != "AWS_DEFAULT_PROFILE" }
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return .failure(PhoneError(message: "Couldn't run the AWS CLI: \(error.localizedDescription)")) }

        let id = a.id
        attempts[target.name] = a
        processes[id] = p
        // Asleep, the CLI can't collect the token once you approve.
        activities[id] = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Waiting for an AWS sign-in")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var output = "", announced = false
            while true {
                let d = pipe.fileHandleForReading.availableData
                if d.isEmpty { break }
                output += String(decoding: d, as: UTF8.self)
                if !announced, let l = Self.link(in: output) {
                    announced = true
                    DispatchQueue.main.async { self?.ready(id, url: l.url, code: l.code) }
                }
            }
            p.waitUntilExit()
            let ok = p.terminationStatus == 0
            let error = ok ? nil : Self.failure(in: output)
            DispatchQueue.main.async { self?.finish(id, error: error) }
        }
        // Whatever keeps the code from arriving, it mustn't wait for it silently.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.codeTimeout) { [weak self] in
            guard self?.find(id)?.status == .starting else { return }
            self?.cancel(id, why: "AWS didn't give Pitwall a code. Try again, or run this in a terminal: aws sso login \(target.argument)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) { [weak self] in
            self?.cancel(id, why: "The code expired before it was approved")
        }
        return .success(a)
    }

    func cancel(_ id: String, why: String = "Canceled") {
        guard find(id)?.isOpen == true else { return }
        let p = processes[id]
        finish(id, error: why)
        p?.terminate()
    }

    /// Quitting: an approval after this would have nobody to collect it.
    func shutdown() { processes.values.forEach { $0.terminate() } }

    private func ready(_ id: String, url: URL, code: String) {
        guard var a = find(id), a.isOpen else { return }
        a.status = .waiting
        a.url = url
        a.code = code
        attempts[a.target.name] = a
        if a.opensHere { Self.open(url) }
        if a.posts { post(a) } else if a.postsLater { postWhenAway(id) }
    }

    private func postWhenAway(_ id: String) {
        guard var a = find(id), a.status == .waiting, a.postsLater else { return }
        let relay = AwayRelay.shared
        if relay.away || Date().timeIntervalSince(a.startedAt) >= Prefs.shared.awayUnansweredMinutes * 60 {
            a.postsLater = false
            a.posts = true
            attempts[a.target.name] = a
            post(a)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.postWhenAway(id) }
        }
    }

    /// The card's button: opens the page in this Mac's browser, and tells the
    /// chat when it's done. Returns what went wrong, if anything.
    func signInHere(_ name: String, chat: String) -> String? {
        if case .failure(let e) = start(name, who: "you, from the Mac", wake: chat, posts: false, opensHere: true) { return e.message }
        return nil
    }

    /// Test instances write the address down instead of opening a browser.
    static func open(_ url: URL) {
        guard isTestInstance else { NSWorkspace.shared.open(url); return }
        try? url.absoluteString.write(to: PitwallPaths.runDir.appendingPathComponent("aws-opened"), atomically: true, encoding: .utf8)
    }

    private func finish(_ id: String, error: String?) {
        processes[id] = nil
        if let t = activities.removeValue(forKey: id) { ProcessInfo.processInfo.endActivity(t) }
        guard var a = find(id), a.isOpen else { return }
        a.status = error == nil ? .done : .failed
        a.error = error
        a.url = nil
        a.code = nil
        attempts[a.target.name] = a
        for r in a.refs { edit(r, a) }
        if a.refs.isEmpty, a.fromPhone, error != nil {
            for c in AwayRelay.shared.readyChannels { c.send(Self.message(a), buttons: Self.buttons(a, miniApp: nil)) { _ in } }
        }
        for w in a.wake { Self.tell(w, Self.report(a)) }
    }

    // MARK: Telling the phone and the agents

    private func post(_ a: Attempt) {
        for c in AwayRelay.shared.readyChannels {
            c.send(Self.message(a), buttons: Self.buttons(a, miniApp: c.id == "telegram" ? MiniApp.shared.url : nil)) { [weak self] ref in
                guard let self, let ref, let now = self.find(a.id) else { return }
                self.attempts[now.target.name]?.refs.append(ref)
                // It ended while the message was on its way.
                if !now.isOpen { self.edit(ref, now) }
            }
        }
    }

    private func edit(_ ref: MessageRef, _ a: Attempt) {
        AwayRelay.shared.allChannels.first { $0.id == ref.channel }?.edit(ref, text: Self.message(a), buttons: Self.buttons(a, miniApp: nil))
    }

    static func message(_ a: Attempt) -> String {
        let head = "🔑 " + AwayFormat.bold("Sign in to AWS · \(a.target.name)") + "\n" + AwayFormat.literal("Asked by \(a.who)")
        switch a.status {
        case .starting: return head
        case .waiting:
            let steps = a.target.portal == nil ? "" : "\n\n1. Log in to AWS (with Google, if that's how you do it).\n2. Come back and approve the code."
            return head + steps + "\n\nEnter this code if the page asks for it, and approve only if it matches:\n" + AwayFormat.code(a.code ?? "")
                + "\n" + AwayFormat.italic("Expires in 10 minutes. If Google refuses to sign in, open the link in Safari or Chrome.")
        case .done: return head + "\n\n" + AwayFormat.bold("✓ Signed in on your Mac")
        case .failed: return head + "\n\n" + AwayFormat.literal("✕ \(a.error ?? "Failed")")
        }
    }

    /// Google refuses embedded browsers, and the Mini App can open the phone's
    /// real one, so that comes first; the plain link works without the Mini App.
    static func buttons(_ a: Attempt, miniApp: URL?) -> [[ChannelButton]] {
        switch a.status {
        case .waiting:
            guard let url = a.url else { return [] }
            var rows: [[ChannelButton]] = []
            if let miniApp, var c = URLComponents(url: miniApp, resolvingAgainstBaseURL: false) {
                c.queryItems = [URLQueryItem(name: "sheet", value: "aws")]
                if let u = c.url { rows.append([ChannelButton(label: "Sign in", data: "", webApp: u.absoluteString)]) }
            }
            let portal = a.target.portal.map { ChannelButton(label: "1. Log in", data: "s|link", url: $0.absoluteString) }
            rows.append((portal.map { [$0] } ?? []) + [ChannelButton(label: portal == nil ? "Approve code" : "2. Approve code", data: "s|link", url: url.absoluteString)])
            rows.append([ChannelButton(label: "Cancel", data: "s|stop|\(a.id)")])
            return rows
        case .failed: return startButton("Try again", a.target.name).map { [[$0]] } ?? []
        case .starting, .done: return []
        }
    }

    private static func startButton(_ label: String, _ name: String) -> ChannelButton? {
        let data = "s|go|" + name
        return data.utf8.count <= 64 ? ChannelButton(label: label, data: data) : nil   // Telegram's limit
    }

    static func report(_ a: Attempt) -> String {
        guard a.status == .done else {
            return "The AWS sign-in for \(a.target.name) didn't finish: \(a.error ?? "failed"). Ask the user before requesting another."
        }
        let p = a.target.profiles
        return "The user signed in to AWS (\(a.target.name))." + (p.isEmpty ? "" : " Profiles with fresh credentials: \(p.joined(separator: ", ")).") + " Continue what needed it."
    }

    private static func tell(_ id: String, _ text: String) {
        let store = Store.shared
        if let c = store.findChat(id) {
            guard let s = HarnessSessions.shared.session(id, boardID: c.board.id) else { return }
            let t = "[Pitwall: AWS sign-in] " + text
            if s.state == .waiting || !s.openAsks.isEmpty { s.queued.append(t) } else { s.send(t, via: s.record?.remoteChannel) }
        } else if store.findTile(id) != nil, let ctl = Windows.shared.controller(forTile: id) ?? Windows.shared.hub {
            _ = ctl.sendMessage(from: "aws", to: id, text: text, remoteName: "AWS sign-in", noReply: true)
        }
    }

    // MARK: From the chat service

    /// "/aws": what you can sign in to.
    func sendList(via c: AwayChannel) {
        let buttons = targets.compactMap { Self.startButton($0.name, $0.name).map { [$0] } }
        let text = buttons.isEmpty ? AwayFormat.italic("No SSO sessions in ~/.aws/config on your Mac.")
            : AwayFormat.bold("Sign in to AWS") + "\n" + AwayFormat.italic("Pick a session. The sign-in reaches your Mac.")
        c.send(text, buttons: buttons) { _ in }
    }

    /// A pressed button; the relay has checked it's the owner.
    func pressed(_ data: String, via c: AwayChannel, ackID: String?) {
        let parts = data.split(separator: "|", maxSplits: 2).map(String.init)
        var note: String?
        if parts.count == 3, parts[1] == "stop" {
            cancel(parts[2])
        } else if parts.count == 3, parts[1] == "go" {
            switch start(parts[2], who: "you, from \(c.title)", posts: true, fromPhone: true) {
            case .success: note = "Getting a code…"
            case .failure(let e): note = String(e.message.prefix(190))
            }
        }
        if let ackID { c.acknowledge(ackID, text: note) }
    }
}
