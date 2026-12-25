import Foundation
import Combine

// MARK: - Archive and unarchive

extension AppModel {
    /// Archives a chat. A chat that's still working only archives with
    /// `stop: true` (the user said so); returns false otherwise.
    @discardableResult
    func archiveChat(_ id: String, stop: Bool = false) -> Bool {
        guard Self.archiveChat(id, boardID: boardID, stop: stop) else { return false }
        toasts.removeAll { $0.chatSessionID == id }
        if let r = harness.session(id) { lastArchived = (r.id, r.displayTitle, [r.id]) }
        return true
    }

    /// Puts a chat away without a window (the Mini App): out of the lists,
    /// its engine stopped; transcript, attachments, folder and the engine's
    /// conversation all stay, so it reopens where it was.
    @discardableResult
    static func archiveChat(_ id: String, boardID: String, stop: Bool = false, now: Date = Date()) -> Bool {
        let store = Store.shared
        guard let rec = store.board(boardID)?.harness?.session(id), !rec.isArchived else { return false }
        let live = HarnessSessions.shared.existing(id)
        if !stop && (ArchiveHeuristics.busy(rec) || (live.map(Self.liveBusy) ?? false)) { return false }
        live?.shutDown()
        HarnessSessions.shared.forget(id)
        store.update(boardID) { b in
            guard var h = b.harness, let i = h.sessions.firstIndex(where: { $0.id == id }) else { return }
            h.sessions[i].archivedAt = now
            h.sessions[i].needsYou = nil
            // Put away is seen: no "finished" left for the Inbox.
            if h.sessions[i].state != .error { h.sessions[i].state = .idle }
            if h.selectedSessionID == id {
                h.selectedSessionID = h.activeSessions(of: rec.agentID).first?.id ?? h.activeSessions.max { $0.lastActiveAt < $1.lastActiveAt }?.id
            }
            b.harness = h
        }
        ArchiveHints.shared.drop(id)
        // The engine ends; its conversation resumes (engineSessionID) when the chat is used again.
        DispatchQueue.global().async { Sessions.kill(id) }
        return true
    }

    /// Work still going in a live chat that isn't its turn: queued messages,
    /// subagents or background commands.
    static func liveBusy(_ s: HarnessSession) -> Bool {
        s.state == .working || s.state == .waiting || !s.queued.isEmpty || s.runningSubagents || s.engine.turnRunning
    }

    func unarchiveChat(_ id: String, open: Bool = false) {
        Self.unarchiveChat(id, boardID: boardID)
        if lastArchived?.ids.contains(id) == true { lastArchived = nil }
        if open { selectSession(id) }
    }

    /// Back in the lists. It isn't suggested for archiving again until it's used.
    static func unarchiveChat(_ id: String, boardID: String, now: Date = Date()) {
        Store.shared.update(boardID) { b in
            guard let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
            b.harness!.sessions[i].archivedAt = nil
            b.harness!.sessions[i].keepAt = now
        }
    }

    /// "Not finished": Pitwall stops suggesting it until it's active again.
    func keepChat(_ id: String) { Self.keepChat(id, boardID: boardID) }

    static func keepChat(_ id: String, boardID: String, now: Date = Date()) {
        Store.shared.update(boardID) { b in
            guard let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
            b.harness!.sessions[i].keepAt = now
        }
        ArchiveHints.shared.drop(id)
    }

    /// Archives every chat on this workspace that looks finished. Returns how many.
    @discardableResult
    static func archiveSuggested(boardID: String) -> Int { archiveSuggestedIDs(boardID: boardID).count }

    /// The chats it archived, for Undo.
    static func archiveSuggestedIDs(boardID: String) -> [String] {
        ArchiveHints.shared.suggested(on: boardID).filter { archiveChat($0, boardID: boardID) }
    }

    /// Archive All, with an Undo strip for the lot.
    func archiveAllSuggested() {
        let ids = Self.archiveSuggestedIDs(boardID: boardID)
        guard !ids.isEmpty else { return }
        lastArchived = ("all-" + ids[0], ids.count == 1 ? (harness.session(ids[0])?.displayTitle ?? "1 chat") : "\(ids.count) chats", ids)
    }

    /// Undo: back in the lists (and open, when it was a single chat).
    func undoArchive() {
        guard let last = lastArchived else { return }
        lastArchived = nil
        for id in last.ids { Self.unarchiveChat(id, boardID: boardID) }
        if last.ids.count == 1 { selectSession(last.ids[0]) }
    }
}

extension HarnessSessionRecord {
    /// "archived 2d ago", "archived just now".
    var archivedLabel: String? {
        archivedAt.map { $0.elapsedShort == "now" ? "archived just now" : "archived \($0.elapsedShort) ago" }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Which chats look finished

/// Why a chat looks finished. Pitwall only suggests; the user archives.
enum ArchiveHint: Equatable {
    case prMerged(String)
    case prClosed(String)
    case folderGone
    case movedToWall
    case neverStarted
    case quiet(days: Int)

    /// A few words for the row.
    var short: String {
        switch self {
        case .prMerged: "Merged"
        case .prClosed: "PR closed"
        case .folderGone: "Folder gone"
        case .movedToWall: "On the wall"
        case .neverStarted: "Empty"
        case .quiet(let d): "\(d)d quiet"
        }
    }

    /// The reason in a sentence (help tags, the Mini App).
    var reason: String {
        switch self {
        case .prMerged(let pr): "\(pr) was merged"
        case .prClosed(let pr): "\(pr) was closed"
        case .folderGone: "Its folder (worktree) is gone"
        case .movedToWall: "It continued in a terminal on the wall"
        case .neverStarted: "Nothing was ever sent"
        case .quiet(let d): "Nothing happened for \(d) days"
        }
    }
}

enum ArchiveHeuristics {
    /// No suggestion until a chat has been quiet this long after its last turn.
    static let settle: TimeInterval = 15 * 60
    /// Quiet this long, with nothing else to go on, looks finished.
    static let quietDays = 3

    struct PRState: Equatable {
        var ref: String     // "PR #12"
        var state: String   // gh: OPEN, MERGED, CLOSED
    }

    /// What Pitwall knows about a chat beyond its record.
    struct Signals: Equatable {
        /// Its folder doesn't exist (a removed worktree).
        var folderMissing = false
        /// The PR of its worktree's branch, or one it followed on the wall.
        var pr: PRState?
        /// Something it started is still going: wall agents, subagents, queued messages.
        var busyWork = false
    }

    /// Its turn is still going, or it waits on the user.
    static func busy(_ r: HarnessSessionRecord) -> Bool {
        r.state == .working || r.state == .waiting || r.needsYou == true
    }

    static func hint(_ r: HarnessSessionRecord, now: Date, signals: Signals) -> ArchiveHint? {
        guard !r.isArchived, r.favorite != true, !busy(r), r.state != .error, !signals.busyWork else { return nil }
        if let keep = r.keepAt, r.lastActiveAt <= keep { return nil }
        let quiet = now.timeIntervalSince(r.lastActiveAt)
        guard quiet >= settle else { return nil }
        if let pr = signals.pr {
            if pr.state == "MERGED" { return .prMerged(pr.ref) }
            if pr.state == "CLOSED" { return .prClosed(pr.ref) }
        }
        if signals.folderMissing { return .folderGone }
        if r.movedToTile != nil && quiet >= 3600 { return .movedToWall }
        if r.title == nil && r.engineSessionID == nil && quiet >= 86400 { return .neverStarted }
        let days = Int(quiet / 86400)
        if days >= quietDays { return .quiet(days: days) }
        return nil
    }

    /// What a followed PR tile's status says about the PR (see `prUpdated`).
    static func prState(fromTileStatus s: String?) -> String? {
        switch s {
        case "Merged": "MERGED"
        case "Closed": "CLOSED"
        case nil: nil
        default: "OPEN"
        }
    }
}

/// Keeps the suggestions for every workspace, cheaply: a pass a minute over
/// the records, with git and gh looked up in the background, at most one at
/// a time, and cached (a finished PR for a day, anything else for 15 minutes).
final class ArchiveHints: ObservableObject {
    static let shared = ArchiveHints()
    @Published private(set) var hints: [String: ArchiveHint] = [:]

    private var timer: Timer?
    private let q = DispatchQueue(label: "pitwall.archive-hints", qos: .utility)
    /// Folder → its linked worktree's top and branch (nil: a main checkout or no repo).
    private var worktrees: [String: (at: Date, top: String?, branch: String?)] = [:]
    /// "top|branch" → the branch's PR.
    private var prs: [String: (at: Date, pr: ArchiveHeuristics.PRState?)] = [:]
    private var looking = Set<String>()

    /// Idempotent. Nothing runs in the unit-test host.
    func start() {
        guard timer == nil, !AppDelegate.isTestHost else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }

    func drop(_ id: String) { if hints[id] != nil { hints[id] = nil } }

    /// Chat ids on a workspace that look finished, most recent first.
    func suggested(on boardID: String) -> [String] {
        guard let h = Store.shared.board(boardID)?.harness else { return [] }
        return h.activeSessions.filter { hints[$0.id] != nil }.sorted { $0.lastActiveAt > $1.lastActiveAt }.map(\.id)
    }

    func refresh(now: Date = Date()) {
        let store = Store.shared
        var next: [String: ArchiveHint] = [:]
        for b in store.boards {
            guard let h = b.harness else { continue }
            let busyParents = Set(h.activeSessions.filter(ArchiveHeuristics.busy).compactMap { $0.delegation?.parentID })
            let started = Dictionary(grouping: b.tiles.filter { $0.delegatedBy != nil }, by: { $0.delegatedBy! })
            for r in h.sessions where !r.isArchived && r.favorite != true && !ArchiveHeuristics.busy(r) {
                guard now.timeIntervalSince(r.lastActiveAt) >= ArchiveHeuristics.settle else { continue }
                var sig = ArchiveHeuristics.Signals()
                let kids = started[r.id] ?? []
                sig.busyWork = busyParents.contains(r.id) || kids.contains { $0.kind == .agent && ($0.state == .working || $0.state == .waiting) }
                if let live = HarnessSessions.shared.existing(r.id), AppModel.liveBusy(live) { sig.busyWork = true }
                // A PR it followed on the wall.
                if let t = kids.last(where: { $0.kind == .pr }), let st = ArchiveHeuristics.prState(fromTileStatus: t.statusMessage) {
                    sig.pr = .init(ref: t.prRef.map { "PR #" + ($0.split(separator: "/").last.map(String.init) ?? $0) } ?? "Its PR", state: st)
                }
                if let cwd = r.cwd, !cwd.contains("/scratch/") {
                    if !FileManager.default.fileExists(atPath: cwd) {
                        sig.folderMissing = true
                    } else if sig.pr == nil {
                        sig.pr = branchPR(cwd, now: now)
                    }
                }
                if let hint = ArchiveHeuristics.hint(r, now: now, signals: sig) { next[r.id] = hint }
            }
        }
        if next != hints { hints = next }
    }

    /// The cached PR for a chat's worktree branch; a stale or missing entry is looked up for next time.
    private func branchPR(_ cwd: String, now: Date) -> ArchiveHeuristics.PRState? {
        guard let wt = worktrees[cwd], now.timeIntervalSince(wt.at) < 15 * 60 else { lookUp(cwd); return nil }
        guard let top = wt.top, let branch = wt.branch else { return nil }
        let key = top + "|" + branch
        if let c = prs[key] {
            let finished = c.pr.map { $0.state != "OPEN" } ?? false
            if now.timeIntervalSince(c.at) < (finished ? 86400 : 15 * 60) { return c.pr }
        }
        lookUp(cwd)
        return prs[key]?.pr
    }

    private func lookUp(_ cwd: String) {
        guard !looking.contains(cwd) else { return }
        looking.insert(cwd)
        q.async { [weak self] in
            let top = Git.linkedWorktree(cwd)
            let branch = top.flatMap(Git.branch)
            var pr: ArchiveHeuristics.PRState?
            var checked = false
            // Only a worktree on its own branch has a PR of its own; the main checkout's doesn't say much.
            if let top, let branch, !["main", "master", "HEAD", "develop", "trunk"].contains(branch), GH.path != nil {
                checked = true
                if let out = GH.run(["pr", "view", branch, "--json", "number,state"], in: top, timeout: 15),
                   let o = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
                   let n = o["number"] as? Int, let st = o["state"] as? String {
                    pr = .init(ref: "PR #\(n)", state: st)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                let now = Date()
                self.looking.remove(cwd)
                self.worktrees[cwd] = (now, top, branch)
                if checked, let top, let branch { self.prs[top + "|" + branch] = (now, pr) }
                if pr != nil { self.refresh() }
            }
        }
    }
}
