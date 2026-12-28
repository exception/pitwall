import AppKit
import Combine
import GhosttyKit
import UserNotifications

/// Glue between the Store (model), the CanvasView and the tile views. Also the
/// agent-status state machine (hooks + terminal signals) and link messaging.
final class CanvasController: NSObject {
    let store = Store.shared
    let canvas: CanvasView
    weak var model: AppModel?

    private(set) var tileViews: [String: TileView] = [:]
    var frameViews: [String: FrameGroupView] = [:]
    private var renderedBoardID: String?
    private(set) var focusedTileID: String?
    private var tickTimer: Timer?
    private var pollTimer: Timer?
    /// Tiles where Claude Code hooks are active (precise status available).
    var hookedTiles: Set<String> { get { CanvasShared.s.hookedTiles } set { CanvasShared.s.hookedTiles = newValue } }
    /// Tiles being typed into without a terminal on screen: their view waits
    /// until that's done (a surface attaching would cut the paste off).
    var submitsInFlight: Set<String> { get { CanvasShared.s.submitsInFlight } set { CanvasShared.s.submitsInFlight = newValue } }
    /// Terminal tiles on boards not on screen whose session isn't running
    /// (from the last poll).
    var notRunning: Set<String> { get { CanvasShared.s.notRunning } set { CanvasShared.s.notRunning = newValue } }
    var markedNotRunning: Set<String> { get { CanvasShared.s.markedNotRunning } set { CanvasShared.s.markedNotRunning = newValue } }
    /// Portals: recent opens per source agent (rate limit), collapses to play
    /// when a survivor's board is next shown, and emerges already seen.
    var portalLog: [String: [Date]] { get { CanvasShared.s.portalLog } set { CanvasShared.s.portalLog = newValue } }
    var pendingCollapse: [String: Date] { get { CanvasShared.s.pendingCollapse } set { CanvasShared.s.pendingCollapse = newValue } }
    var portalSeen: [String: Date] { get { CanvasShared.s.portalSeen } set { CanvasShared.s.portalSeen = newValue } }
    /// While handling a request: the board new tiles go on (nil = current),
    /// and whether it came from an agent (never moves the camera or focus).
    private(set) var creationBoardID: String?
    private(set) var quietCreation = false

    /// The workspace this window shows.
    private(set) var boardID: String
    var board: Board { store.board(boardID) ?? store.current }
    /// The board new tiles land on right now.
    var targetBoard: Board { creationBoardID.flatMap { store.board($0) } ?? board }

    /// Runs `body` creating tiles on `boardID` (nil = the current board).
    /// `quiet`: an agent asked, so the user's camera and focus stay put.
    func creating<T>(on boardID: String?, quiet: Bool, _ body: () -> T) -> T {
        let (ob, oq) = (creationBoardID, quietCreation)
        creationBoardID = boardID
        quietCreation = quiet
        defer { creationBoardID = ob; quietCreation = oq }
        return body()
    }

    private var storeSub: AnyCancellable?
    private var renderedTiles: [Tile] = []
    private var renderedFrames: [FrameGroup] = []
    private var catchUpQueued = false

    init(canvas: CanvasView, boardID: String) {
        self.canvas = canvas
        self.boardID = boardID
        super.init()
        canvas.controller = self
        tickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.tileViews.values.forEach { $0.tick() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.poll() }
        // Another window (or the app) changed this board: catch up. Changes
        // made here already reconcile, so this is usually a no-op.
        storeSub = store.$boards.sink { [weak self] _ in self?.queueCatchUp() }
    }

    private func queueCatchUp() {
        guard !catchUpQueued else { return }
        catchUpQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.catchUpQueued = false
            guard self.renderedBoardID != nil, NSEvent.pressedMouseButtons == 0 else { return }
            let b = self.board
            if b.id != self.renderedBoardID || b.tiles != self.renderedTiles || b.frames != self.renderedFrames { self.reconcile() }
        }
    }

    /// The window closed: stop everything this controller drives. Sessions
    /// keep running in the daemon.
    func tearDown() {
        tickTimer?.invalidate(); pollTimer?.invalidate()
        tickTimer = nil; pollTimer = nil
        storeSub = nil
        fullScreenLink?.invalidate()
        fullScreenLink = nil
        canvas.cancelCamera()
        for (_, v) in tileViews { v.content.willClose(); v.removeFromSuperview() }
        tileViews.removeAll()
        frameViews.values.forEach { $0.removeFromSuperview() }
        frameViews.removeAll()
        renderedBoardID = nil
    }

    // MARK: Rendering

    /// Brings views in line with the current board.
    func reconcile() {
        reconcileQueued = false
        let b = board
        var restoreFullScreen: String?
        let justSwitched = renderedBoardID != b.id
        if renderedBoardID != b.id {
            // Full screen belongs to the board: park it, and pick up the new board's.
            if let old = renderedBoardID { fullScreenByBoard[old] = fullScreenTileID }
            let wasFull = fullScreenTileID != nil
            fullScreenTileID = nil
            restoreFullScreen = fullScreenByBoard.removeValue(forKey: b.id).flatMap { b.tile($0) != nil ? $0 : nil }
            if wasFull && restoreFullScreen == nil { model?.fullScreen = false }
            fullScreenTransition = nil
            fullScreenStep = nil
            fullScreenLink?.invalidate()
            fullScreenLink = nil
            // Switching boards: tear down views (sessions keep running in the daemon).
            for (_, v) in tileViews { v.content.willClose(); v.removeFromSuperview() }
            tileViews.removeAll()
            frameViews.values.forEach { $0.removeFromSuperview() }
            frameViews.removeAll()
            renderedBoardID = b.id
            focusedTileID = nil
            canvas.setViewport(b.viewport, persist: false)
        }
        let ids = Set(b.tiles.map(\.id))
        for (id, v) in tileViews where !ids.contains(id) {
            v.content.willClose()
            v.removeFromSuperview()
            tileViews[id] = nil
        }
        for t in b.tiles.sorted(by: { $0.z < $1.z }) {
            if let v = tileViews[t.id] {
                if v.tile != t { v.update(tile: t) }
            } else if !submitsInFlight.contains(t.id) {
                let v = TileView(tile: t, content: makeContent(for: t))
                v.canvas = canvas
                tileViews[t.id] = v
                canvas.tilesLayer.addSubview(v)
            }
        }
        // z-order
        let ordered = b.tiles.sorted { $0.z < $1.z }.compactMap { tileViews[$0.id] }
        if canvas.tilesLayer.subviews != ordered as [NSView] {
            canvas.tilesLayer.subviews = ordered
        }
        // frames
        let fids = Set(b.frames.map(\.id))
        for (id, v) in frameViews where !fids.contains(id) { v.removeFromSuperview(); frameViews[id] = nil }
        for f in b.frames {
            if let v = frameViews[f.id] { v.update(f) } else {
                let v = FrameGroupView(group: f)
                v.canvas = canvas
                frameViews[f.id] = v
                canvas.framesLayer.addSubview(v)
            }
            frameViews[f.id]?.summary = summary(of: f.id)
        }
        refreshPortalChrome(boardChanged: justSwitched)
        if let f = restoreFullScreen, let v = tileViews[f] {
            fullScreenTileID = f
            v.isFullScreen = true
            if model?.fullScreen != true { model?.fullScreen = true }
            focus(tileID: f, makeFirstResponder: true)
        }
        renderedTiles = b.tiles
        renderedFrames = b.frames
        layoutAll(live: false)
        updateAttentionBadge()
    }

    /// Recreates a tile's view (its content kind changed). Terminal sessions
    /// keep running in the daemon and reattach.
    func rebuildTileView(_ id: String) {
        if tileViews[id] == nil, let other = elsewhere(id) { other.rebuildTileView(id); return }
        guard let v = tileViews[id] else { return }
        let wasFocused = focusedTileID == id
        v.content.willClose()
        v.removeFromSuperview()
        tileViews[id] = nil
        reconcile()
        if wasFocused { focus(tileID: id, makeFirstResponder: false) }
    }

    func layoutAll(live: Bool) {
        DevStats.layoutPasses += 1
        if live { DevStats.liveLayoutPasses += 1 }
        let z = canvas.viewport.zoom
        let visible = canvas.bounds.insetBy(dx: -200, dy: -200)
        // Mid-animation, ride the frame's implicit transaction: an explicit
        // begin/commit here forces an extra synchronous commit (and waits on
        // the terminals' GPU work) on every frame.
        if !live { CATransaction.begin() }
        CATransaction.setDisableActions(true)
        let full = fullScreenTileID
        let transition = fullScreenTransition
        for t in board.tiles {
            guard let v = tileViews[t.id] else { continue }
            if let tr = transition {
                // Mid full-screen transition: the tile rides its interpolated
                // frame; the rest of the board fades out (or back in) beneath it.
                if t.id == tr.id {
                    v.frame = tr.rect
                    v.isHidden = false
                    v.apply(zoom: tr.zoom, live: true)
                    continue
                }
                v.alphaValue = tr.others
                if tr.others <= 0 { v.isHidden = true; continue }
            } else if v.alphaValue != 1 {
                v.alphaValue = 1
            }
            if let full, transition == nil {
                // One tile fills the window at 100%; everything else steps aside.
                if t.id == full {
                    v.frame = fullScreenRect
                    v.isHidden = false
                    v.apply(zoom: 1, live: false)
                } else {
                    v.isHidden = true
                    v.content.setVisible(false)
                }
                continue
            }
            let r = canvas.toView(t.frame)
            let onScreen = r.intersects(visible) && !isCollapsedAway(t, in: board)
            v.frame = r
            v.isHidden = !onScreen
            v.apply(zoom: z, live: live)
        }
        canvas.linksView.isHidden = full != nil
        canvas.framesLayer.isHidden = full != nil
        for f in board.frames {
            guard let v = frameViews[f.id] else { continue }
            v.frame = canvas.toView(f.visibleFrame)
            v.apply(zoom: z)
        }
        if !live { CATransaction.commit() }
        canvas.linksView.refresh()
        model?.zoom = z
    }

    func tileView(_ id: String) -> TileView? { tileViews[id] ?? elsewhere(id)?.tileViews[id] }

    /// The other window that shows a tile, if it isn't on this one.
    private func elsewhere(_ tileID: String) -> CanvasController? {
        guard let c = Windows.shared.showing(store.findTile(tileID)?.board.id)?.controller, c !== self else { return nil }
        return c
    }

    /// Re-renders tile headers after a preference that affects them changes.
    func refreshTileChrome() { tileViews.values.forEach { $0.tick() } }

    func tileID(at viewPoint: CGPoint) -> String? {
        board.tiles.sorted { $0.z > $1.z }.first { !isCollapsedAway($0, in: board) && canvas.toView($0.frame).contains(viewPoint) }?.id
    }

    func viewportChanged(_ v: Viewport) {
        store.update(board.id) { $0.viewport = v }
    }

    // MARK: Content

    private func makeContent(for t: Tile) -> TileContent {
        switch t.kind {
        case .terminal, .agent, .logs:
            Sessions.ensureDaemon()
            let sessionID = t.sessionID ?? t.id
            var cmd = "\(shellQuote(Sessions.helperPath)) attach --id \(sessionID)"
            if let cwd = t.cwd { cmd += " --cwd \(shellQuote(cwd))" }
            // The daemon runs this only if it has no such session. For an agent
            // that already started, that must not replay its first prompt.
            let script = AgentKind.launchCommand(for: t)
            if let c = script, !c.isEmpty { cmd += " --sh \(shellQuote(c))" }
            let env = [
                PitwallEnv.tileID: t.id,
                PitwallEnv.boardID: board.id,
                PitwallEnv.appSocket: PitwallPaths.appSocket.path,
                PitwallEnv.helper: Sessions.helperPath,
            ]
            let surface = TerminalSurfaceView(launch: .init(command: cmd, workingDirectory: t.cwd, env: env), zoom: 1)
            let session = TerminalSession(tileID: t.id, controller: self)
            surface.delegate = session
            surface.imagePasteSendsControlV = t.kind == .agent
            // A wait only reports back; typing into it would just get in the way.
            surface.readOnly = t.waitLabel != nil
            sessions[t.id] = session
            if pendingDelivery.contains(t.id) {
                let id = t.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.flushInbox(id) }
            }
            let term = TerminalTileContent(surface: surface)
            if t.rcSpawn != nil { return RemoteHostTileContent(tileID: t.id, terminal: term, controller: self) }
            return term
        case .browser:
            let b = BrowserTileContent(url: t.target ?? "http://localhost:3000")
            let id = t.id
            b.onURLChange = { [weak self] u in self?.store.updateTile(id) { $0.target = u } }
            return b
        case .note:
            return TextFileTileContent(path: t.target ?? "", markdown: true)
        case .code:
            return TextFileTileContent(path: t.target ?? "", markdown: false)
        case .image:
            return ImageTileContent(path: t.target ?? "")
        case .diff:
            let d = DiffTileContent(repo: t.target ?? t.cwd ?? NSHomeDirectory())
            let id = t.id
            d.onOpenPR = { [weak self] in self?.openPR(diffTile: id) }
            return d
        case .subagent:
            return SubagentTileContent()
        case .run:
            return RunTileContent(tileID: t.id, controller: self)
        case .remote:
            return RemoteTileContent(tileID: t.id, controller: self)
        case .pr:
            return PRTileContent(tileID: t.id, repo: t.target ?? t.cwd ?? NSHomeDirectory(), ref: t.prRef, controller: self)
        case .compare:
            let c = CompareTileContent(tileIDs: (t.target ?? "").split(separator: ",").map(String.init))
            c.controller = self
            return c
        }
    }

    private var sessions: [String: TerminalSession] = [:]

    func surface(for tileID: String) -> TerminalSurfaceView? {
        if tileViews[tileID] == nil, let other = elsewhere(tileID) { return other.surface(for: tileID) }
        let c = tileViews[tileID]?.content
        return ((c as? TerminalTileContent) ?? (c as? RemoteHostTileContent)?.terminal)?.surface
    }

    // MARK: Creating tiles

    static func defaultSize(_ k: TileKind) -> CGSize {
        switch k {
        case .terminal, .logs: return CGSize(width: 682, height: 462)
        case .agent: return CGSize(width: 726, height: 506)
        case .browser: return CGSize(width: 770, height: 528)
        case .note: return CGSize(width: 528, height: 638)
        case .code: return CGSize(width: 616, height: 528)
        case .image: return CGSize(width: 396, height: 308)
        case .diff: return CGSize(width: 682, height: 638)
        case .subagent: return CGSize(width: 286, height: 110)
        case .compare: return CGSize(width: 726, height: 330)
        case .pr: return CGSize(width: 528, height: 572)
        case .run: return CGSize(width: 528, height: 484)
        case .remote: return CGSize(width: 572, height: 616)
        }
    }

    /// Finds a free spot: next to the focused tile, else the visible center.
    func freeSpot(size: CGSize, near: CGPoint? = nil) -> CGPoint {
        let b = targetBoard
        var p: CGPoint
        if let near { p = near }
        else if b.id != board.id { p = Portals.spotStart(on: b, viewSize: canvas.bounds.size, size: size) }
        else if let f = focusedTileID.flatMap({ board.tile($0) }) { p = CGPoint(x: f.frame.maxX + 44, y: f.frame.minY) }
        else {
            let v = canvas.visibleWorldRect
            p = CGPoint(x: v.midX - size.width / 2, y: v.midY - size.height / 2 - 40)
        }
        return Self.freeSpot(in: b, size: size, near: p)
    }

    @discardableResult
    func addTile(_ t: Tile, at: CGPoint? = nil, focus: Bool = true, fly: Bool = true) -> String {
        var t = t
        if t.isTerminalBacked { t.awaitingLaunch = true }
        let size = t.frame.size == .zero ? Self.defaultSize(t.kind) : t.frame.size
        let b = targetBoard
        if b.id != board.id || quietCreation {
            // An agent asked, or another board: never touch the user's camera,
            // focus or pending placement.
            let origin = at ?? Self.freeSpot(in: b, size: size, near: Portals.spotStart(on: b, viewSize: canvas.bounds.size, size: size))
            t.frame = CGRect(origin: CanvasView.snap(origin), size: size)
            t.frameGroupID = b.frames.filter { !$0.collapsed && $0.frame.contains(t.frame) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.id
            t.z = b.maxZ + 1
            store.update(b.id) { $0.tiles.append(t) }
            if b.id == board.id {
                if let fid = t.frameGroupID { fitFrame(fid) }
                reconcile()
            } else if let other = Windows.shared.showing(b.id)?.controller {
                // Another window shows that board: it starts the terminal.
                if let fid = t.frameGroupID { other.fitFrame(fid) }
                other.reconcile()
            } else if t.isTerminalBacked {
                // Nothing will show it, so start its session now.
                if Sessions.startHeadless(t, boardID: b.id) {
                    markLaunched(t)
                } else {
                    store.updateTile(t.id) { $0.statusMessage = "Starts when you open \(b.name)" }
                }
            }
            model?.objectWillChange.send()
            return t.id
        }
        let place = placement(for: size, at: at)
        t.frame = CGRect(origin: place.origin, size: size)
        t.frameGroupID = place.frameID
        t.z = board.maxZ + 1
        store.update(board.id) { $0.tiles.append(t) }
        if let fid = place.frameID { fitFrame(fid) }
        reconcile()
        if focus { self.focus(tileID: t.id, makeFirstResponder: true) }
        if fly, !canvas.visibleWorldRect.insetBy(dx: 40, dy: 40).contains(t.frame) { flyTo(tileID: t.id, fill: false) }
        return t.id
    }

    func newTerminal(cwd: String? = nil, command: String? = nil, at: CGPoint? = nil, name: String? = nil, kind: TileKind = .terminal) -> String {
        var t = Tile(kind: kind, frame: .zero)
        t.cwd = cwd ?? defaultCwd
        t.command = command
        t.name = name
        t.sessionID = t.id
        return addTile(t, at: at)
    }

    var defaultCwd: String {
        let b = targetBoard
        if b.id == board.id, let f = focusedTileID.flatMap({ board.tile($0) }), let c = f.cwd { return c }
        return b.root ?? NSHomeDirectory()
    }

    /// Starts an agent on a task, optionally in a new worktree.
    @discardableResult
    func newAgent(task: String, repo: String?, worktree: Bool, agent: AgentKind, at: CGPoint? = nil, parent: String? = nil, name: String? = nil,
                  images: [URL] = [], prompt: String? = nil, model: String? = nil, effort: String? = nil) -> String? {
        var cwd = repo ?? defaultCwd
        var branch: String?
        if worktree, Git.toplevel(cwd) != nil {
            guard let wt = makeWorktree(task: task, in: cwd, options: targetBoard.options) else { return nil }
            cwd = wt.path
            branch = wt.branch
        } else if worktree && targetBoard.options.codeWorktree == true {
            self.model?.toast(.init(kind: .error, title: "Choose a Git repository", body: "This workspace requires a worktree for Code dispatches."))
            return nil
        }
        var t = Tile(kind: .agent, frame: .zero)
        t.cwd = cwd
        t.sessionID = t.id
        t.task = task.isEmpty ? nil : task
        t.autoName = task.isEmpty ? (images.isEmpty ? agent.title : "Image task") : ClaudeIntegration.name(fromTask: task)
        t.name = name
        t.worktree = branch == nil ? nil : cwd
        t.branch = branch
        t.agentKind = agent
        let defaults = EngineKind(rawValue: agent.rawValue).map { targetBoard.options.loadout($0, common: nil) }
        t.command = agent.command(task: prompt ?? task, images: images, model: model ?? defaults?.model, effort: effort ?? defaults?.effort)
        if !task.isEmpty || !images.isEmpty { t.state = .working; t.stateSince = Date() }
        if agent == .claude { hookedTiles.insert(t.id) }
        let id = addTile(t, at: at)
        WorkflowInsights.shared.record(.agents)
        if branch != nil { WorkflowInsights.shared.record(.worktrees) }
        if let parent { addLink(from: parent, to: id, kind: .spawned) }
        return id
    }

    /// A new `pw/<slug>-xxxx` worktree of the repo `dir` is in.
    func makeWorktree(task: String, in dir: String, options: WorkspaceOptions? = nil) -> (path: String, branch: String)? {
        guard let top = Git.toplevel(dir) else { return nil }
        let slug = ClaudeIntegration.name(fromTask: task).lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let words = slug.split(separator: "-").prefix(4).joined(separator: "-")
        let config = options ?? board.options
        let name = (config.prefix ?? "pw/") + String(words.prefix(28)) + "-" + String(UUID().uuidString.prefix(4)).lowercased()
        switch Git.addWorktree(repo: top, name: name, base: config.base) {
        case .success(let p): return (p, name)
        case .failure(let e):
            model?.toast(.init(kind: .error, title: "Couldn't create worktree", body: e.localizedDescription))
            return nil
        }
    }

    /// Opens a path or URL as the right kind of tile.
    @discardableResult
    func open(target: String, at: CGPoint? = nil) -> String? {
        if target.hasPrefix("http://") || target.hasPrefix("https://") || target.hasPrefix("localhost") {
            var t = Tile(kind: .browser, frame: .zero)
            t.target = target
            return addTile(t, at: at)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir) else {
            model?.toast(.init(kind: .error, title: "Not found", body: target))
            return nil
        }
        if isDir.boolValue { return newTerminal(cwd: target, at: at) }
        let ext = (target as NSString).pathExtension.lowercased()
        var t: Tile
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg", "pdf"].contains(ext) { t = Tile(kind: .image, frame: .zero) }
        else if ["md", "markdown", "mdx", "txt"].contains(ext) { t = Tile(kind: .note, frame: .zero) }
        else { t = Tile(kind: .code, frame: .zero) }
        t.target = target
        t.cwd = (target as NSString).deletingLastPathComponent
        return addTile(t, at: at)
    }

    func newNote(at: CGPoint? = nil) {
        let dir = board.root ?? NSHomeDirectory()
        var name = "Untitled.md"
        var i = 2
        while FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(name)) { name = "Untitled \(i).md"; i += 1 }
        let path = (dir as NSString).appendingPathComponent(name)
        try? "# \n".write(toFile: path, atomically: true, encoding: .utf8)
        open(target: path, at: at)
    }

    @discardableResult
    func newDiff(for tileID: String? = nil, at: CGPoint? = nil, repo: String? = nil) -> String? {
        let src = repo == nil ? (tileID ?? focusedTileID).flatMap { store.findTile($0)?.tile } : nil
        let dir = repo ?? src?.worktree ?? src?.cwd ?? defaultCwd
        guard let top = Git.toplevel(dir) else {
            model?.toast(.init(kind: .error, title: "Not a git repository", body: dir)); return nil
        }
        var t = Tile(kind: .diff, frame: .zero)
        t.target = top
        t.cwd = top
        t.branch = Git.branch(top)
        t.autoName = "Diff · " + (t.branch ?? (top as NSString).lastPathComponent)
        var near: CGPoint?
        if let s = src { near = CGPoint(x: s.frame.maxX + 44, y: s.frame.minY) }
        let id = addTile(t, at: at ?? near.map { freeSpot(size: Self.defaultSize(.diff), near: $0) })
        if let s = src { addLink(from: s.id, to: id, kind: .spawned) }
        return id
    }

    /// Asks for a command, then opens a watch tile running it.
    func promptWatch(at: CGPoint? = nil) {
        prompt(title: "Watch a command", value: Self.suggestedWatch(in: defaultCwd), button: "Watch") { [weak self] cmd in
            guard let self, !cmd.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            self.newWatch(command: cmd, at: at)
        }
    }

    /// A sensible default: the project's test script.
    static func suggestedWatch(in dir: String) -> String {
        let fm = FileManager.default
        func has(_ f: String) -> Bool { fm.fileExists(atPath: (dir as NSString).appendingPathComponent(f)) }
        if has("package.json") { return has("pnpm-lock.yaml") ? "pnpm test" : (has("bun.lockb") || has("bun.lock") ? "bun test" : "npm test") }
        if has("Cargo.toml") { return "cargo test" }
        if has("go.mod") { return "go test ./..." }
        if has("pyproject.toml") || has("pytest.ini") { return "pytest" }
        if has("Package.swift") { return "swift test" }
        return ""
    }

    @discardableResult
    func newFrame(around ids: [String]? = nil, prompt askName: Bool = true) -> String {
        let b = targetBoard
        let tiles = (ids ?? (b.id == board.id ? focusedTileID.map { [$0] } : nil) ?? []).compactMap { b.tile($0) }
        var rect: CGRect
        if tiles.isEmpty {
            if b.id == board.id {
                let v = canvas.visibleWorldRect
                rect = CGRect(x: v.midX - 400, y: v.midY - 300, width: 800, height: 600)
            } else {
                let o = Portals.spotStart(on: b, viewSize: canvas.bounds.size, size: CGSize(width: 800, height: 600))
                rect = CGRect(origin: o, size: CGSize(width: 800, height: 600))
            }
        } else {
            rect = tiles.map(\.frame).reduce(tiles[0].frame) { $0.union($1) }.insetBy(dx: -24, dy: -24)
            rect.origin.y -= 44; rect.size.height += 44
        }
        var f = FrameGroup(title: "New frame", frame: CanvasView.snap(rect))
        f.colorIndex = b.frames.count
        let members = Set(tiles.map(\.id))
        store.update(b.id) { b in
            b.frames.append(f)
            for i in b.tiles.indices where members.contains(b.tiles[i].id) { b.tiles[i].frameGroupID = f.id }
        }
        guard b.id == board.id else { return f.id }
        reconcile()
        if askName { renameFrame(f.id) }
        return f.id
    }

    // MARK: Moving, closing, focus

    func moveTile(_ id: String, to frame: CGRect, persist: Bool) {
        guard let owner = store.findTile(id)?.board else { return }
        store.update(owner.id) { b in if let i = b.tiles.firstIndex(where: { $0.id == id }) { b.tiles[i].frame = frame } }
        guard owner.id == board.id else { return }
        if let v = tileViews[id], let t = board.tile(id) {
            v.update(tile: t)
            v.frame = canvas.toView(frame)
            v.apply(zoom: canvas.viewport.zoom, live: !persist)
        }
        canvas.linksView.refresh()
        if persist { updateMembership(id) } else { highlightDropFrame(id) }
    }

    func moveFrame(_ id: String, to origin: CGPoint, persist: Bool) {
        guard let f = board.frames.first(where: { $0.id == id }) else { return }
        let dx = origin.x - f.frame.minX, dy = origin.y - f.frame.minY
        guard dx != 0 || dy != 0 || persist else { return }
        let inside = board.members(of: id).map(\.id)
        store.update(board.id) { b in
            if let i = b.frames.firstIndex(where: { $0.id == id }) { b.frames[i].frame.origin = origin }
            for j in b.tiles.indices where inside.contains(b.tiles[j].id) {
                b.tiles[j].frame.origin.x += dx; b.tiles[j].frame.origin.y += dy
            }
        }
        layoutSubagents()
        reconcile()
        frameViews[id]?.update(board.frames.first { $0.id == id }!)
    }

    func closeTile(_ id: String, by closer: PortalCloser = .user) {
        // Any board: waits close themselves while you're looking elsewhere.
        guard let (owner, t) = store.findTile(id) else { return }
        for p in store.portals(of: id) { closePortal(p.id, by: closer, closing: id) }
        if fullScreenTileID == id { fullScreenTileID = nil; model?.fullScreen = false }
        if t.isTerminalBacked, let sid = t.sessionID { Sessions.kill(sid) }
        sessions[id] = nil
        hookedTiles.remove(id)
        RunStore.shared.forget(id)
        // A closed Remote session stays closed even as its hooks keep coming.
        if let s = t.rcSession { dismissedRemote.insert(s) }
        store.update(owner.id) { b in
            // Its host keeps listing it while it runs, to open it again.
            if t.kind == .remote, let s = t.rcSession,
               let hostID = b.links.first(where: { $0.to == id && $0.kind == .spawned })?.from,
               let h = b.tiles.firstIndex(where: { $0.id == hostID }) {
                var closed = (b.tiles[h].rcClosed ?? []).filter { $0.session != s }
                closed.append(ClosedRemote(session: s, name: t.displayName, cwd: t.cwd, transcript: t.target, branch: t.branch))
                b.tiles[h].rcClosed = closed
            }
            b.tiles.removeAll { $0.id == id }
            // Sub-agents go with their parent.
            let kids = b.links.filter { $0.from == id && $0.kind == .spawned }.map(\.to)
            b.tiles.removeAll { kids.contains($0.id) && $0.kind == .subagent }
            let remaining = Set(b.tiles.map(\.id))
            b.links.removeAll { l in l.from == id || l.to == id || !remaining.contains(l.to) || !remaining.contains(l.from) }
        }
        store.inbox[id] = nil
        submitsInFlight.remove(id)
        notRunning.remove(id)
        if focusedTileID == id { focusedTileID = nil; model?.focusedTileID = nil }
        reconcile()
    }

    func focus(tileID: String, makeFirstResponder: Bool) {
        guard board.tile(tileID) != nil else { return }
        if focusedTileID != tileID {
            focusedTileID.flatMap { tileViews[$0] }?.isFocusedTile = false
            focusedTileID = tileID
            tileViews[tileID]?.isFocusedTile = true
            model?.focusedTileID = tileID
            if let t = board.tile(tileID), t.z < board.maxZ {
                let z = board.maxZ + 1
                store.update(board.id) { b in if let i = b.tiles.firstIndex(where: { $0.id == tileID }) { b.tiles[i].z = z } }
                reconcile()
            }
            // Looking at a finished agent acknowledges it.
            if let t = board.tile(tileID), t.state == .done { setState(tileID, .idle, message: t.statusMessage) }
        }
        if makeFirstResponder, let target = tileViews[tileID]?.content.focusTarget, !(tileViews[tileID]?.showsCard ?? true) {
            canvas.window?.makeFirstResponder(target)
        }
    }

    func clearFocus() {
        focusedTileID.flatMap { tileViews[$0] }?.isFocusedTile = false
        focusedTileID = nil
        model?.focusedTileID = nil
    }

    /// Center stage: fly to the tile and fit it, never above 100% so the
    /// terminal font stays at its normal size.
    func flyTo(tileID: String, fill: Bool) {
        revealTile(tileID)
        guard let t = board.tile(tileID) else { return }
        if fullScreenTileID != nil && fullScreenTileID != tileID { exitFullScreen() }
        let insets = model?.canvasInsets ?? NSEdgeInsets(top: 80, left: 300, bottom: 140, right: 40)
        var target = canvas.viewport(fitting: t.frame.insetBy(dx: -24, dy: -24), maxZoom: 1, insets: insets)
        if !fill {
            // Just bring it into view without zooming in further than now.
            target = canvas.viewport(fitting: t.frame.insetBy(dx: -24, dy: -24),
                                     maxZoom: min(1, max(canvas.viewport.zoom, 0.6)), insets: insets)
        }
        canvas.animate(to: target)
        focus(tileID: tileID, makeFirstResponder: true)
    }

    // MARK: Full screen

    private(set) var fullScreenTileID: String?
    /// Boards not on screen → their full-screen tile, restored on switching back.
    private var fullScreenByBoard: [String: String] = [:]

    func toggleFullScreen(_ id: String? = nil) {
        if let cur = fullScreenTileID, id == nil || id == cur { exitFullScreen(); return }
        guard let id = id ?? focusedTileID, board.tile(id) != nil else { return }
        if fullScreenTileID != nil { exitFullScreen(animated: false) }
        fullScreenTileID = id
        tileViews[id]?.isFullScreen = true
        model?.fullScreen = true
        focus(tileID: id, makeFirstResponder: true)
        animateFullScreen(id, entering: true)
    }

    func exitFullScreen(animated: Bool = true) {
        guard let id = fullScreenTileID else { return }
        fullScreenTileID = nil
        tileViews[id]?.isFullScreen = false
        model?.fullScreen = false
        if animated { animateFullScreen(id, entering: false) } else { finishFullScreenTransition() }
        focus(tileID: id, makeFirstResponder: true)
    }

    /// The tile's frame and zoom for this display frame, and how opaque the
    /// rest of the board is. Set only while a full-screen transition runs.
    private var fullScreenTransition: (id: String, rect: CGRect, zoom: CGFloat, others: CGFloat)?
    private var fullScreenLink: CADisplayLink?
    private var fullScreenStep: (() -> Bool)?

    /// Grows the tile from where it sits on the canvas to fill the window, or
    /// shrinks it back, instead of jumping. Starts from wherever the tile is
    /// right now, so toggling mid-flight reverses smoothly.
    private func animateFullScreen(_ id: String, entering: Bool) {
        guard Prefs.shared.motion, let v = tileViews[id], let t = board.tile(id), !v.isHidden || entering else {
            finishFullScreenTransition()
            return
        }
        let wasRunning = fullScreenTransition
        let fromRect = wasRunning?.id == id ? wasRunning!.rect : v.frame
        let fromZoom = wasRunning?.id == id ? wasRunning!.zoom : (v.zoom > 0 ? v.zoom : canvas.viewport.zoom)
        let fromOthers = wasRunning?.others ?? (entering ? 1 : 0)
        if let old = wasRunning, old.id != id { tileViews[old.id]?.content.freezeGrid(nil) }
        // Re-read the destination every frame: the camera may be flying
        // (flyTo exits full screen and moves at once) or the sidebar toggling.
        let tileFrame = t.frame
        let target: () -> (CGRect, CGFloat) = { [unowned self] in
            entering ? (self.fullScreenRect, 1) : (self.canvas.toView(tileFrame), self.canvas.viewport.zoom)
        }
        let toOthers: CGFloat = entering ? 0 : 1
        // Both ways, the grid sits at its full-screen size the whole time: it
        // reflows once as the tile starts growing (or once it has landed back
        // on the canvas), and the text only ever scales evenly with zoom.
        let full = fullScreenRect
        v.content.freezeGrid(CGSize(width: (full.width * 2).rounded() / 2,
                                    height: ((full.height - Theme.headerHeight) * 2).rounded() / 2))
        v.layer?.zPosition = 10
        let duration: CFTimeInterval = 0.26
        let t0 = CACurrentMediaTime()
        fullScreenTransition = (id, fromRect, fromZoom, fromOthers)
        fullScreenStep = { [weak self] in
            guard let self, self.fullScreenTransition?.id == id else { return true }
            let p = min(1, (CACurrentMediaTime() - t0) / duration)
            let e = 1 - pow(1 - p, 3)   // ease out: quick start, soft landing
            func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
            let (toRect, toZoom) = target()
            let rect = CGRect(x: lerp(fromRect.minX, toRect.minX), y: lerp(fromRect.minY, toRect.minY),
                              width: lerp(fromRect.width, toRect.width), height: lerp(fromRect.height, toRect.height))
            let zoom = fromZoom * pow(toZoom / max(fromZoom, 0.01), e)
            // The board fades faster than the tile moves so it never looks muddy.
            let others = fromOthers + (toOthers - fromOthers) * min(1, e * 1.4)
            self.fullScreenTransition = (id, rect, zoom, others)
            if p >= 1 { self.finishFullScreenTransition(); return true }
            self.layoutAll(live: true)
            return false
        }
        if fullScreenLink == nil {
            let link = canvas.displayLink(target: self, selector: #selector(fullScreenTick(_:)))
            link.add(to: .main, forMode: .common)
            fullScreenLink = link
        }
        layoutAll(live: true)
    }

    @objc private func fullScreenTick(_ link: CADisplayLink) {
        if fullScreenStep?() ?? true {
            link.invalidate()
            if fullScreenLink === link { fullScreenLink = nil; fullScreenStep = nil }
        }
    }

    private func finishFullScreenTransition() {
        if let tr = fullScreenTransition, let v = tileViews[tr.id] {
            v.layer?.zPosition = 0
            v.content.freezeGrid(nil)
        }
        fullScreenTransition = nil
        fullScreenStep = nil
        fullScreenLink?.invalidate()
        fullScreenLink = nil
        layoutAll(live: false)
    }

    /// The rect a full-screen tile fills: the canvas area beside the sidebar.
    private var fullScreenRect: CGRect {
        let left = (model?.sidebarWidth ?? AppModel.sidebarWidth(rail: false)) + 8
        return CGRect(x: left, y: 34, width: canvas.bounds.width - left - 10, height: canvas.bounds.height - 44)
    }

    func animateLayout() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Prefs.shared.motion ? 0.2 : 0
            ctx.allowsImplicitAnimation = true
            layoutAll(live: false)
        }
    }

    func zoomToFit() {
        // What's actually drawn: visible tiles plus frames (collapsed ones as their strip).
        let rects = board.tiles.filter { !isCollapsedAway($0, in: board) }.map(\.frame) + board.frames.map(\.visibleFrame)
        guard let first = rects.first else { return }
        let all = rects.reduce(first) { $0.union($1) }
        let insets = model?.canvasInsets ?? NSEdgeInsets(top: 80, left: 300, bottom: 140, right: 40)
        canvas.animate(to: canvas.viewport(fitting: all.insetBy(dx: -40, dy: -40), maxZoom: 1, insets: insets))
    }

    func setZoom(_ z: CGFloat) {
        canvas.zoom(by: z / canvas.viewport.zoom, around: CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY), live: true)
    }

    /// ⌘J: jump to the next tile (on any board) that needs the user.
    func nextAttention() {
        var all: [(Board, Tile)] = []
        for b in store.boards { for t in b.tiles where t.state.needsAttention || t.state == .done { all.append((b, t)) } }
        all.sort { ($0.1.state.priority, $0.1.stateSince) < ($1.1.state.priority, $1.1.stateSince) }
        guard let (b, t) = all.first(where: { $0.1.id != focusedTileID }) ?? all.first else { return }
        switchBoard(b.id).flyTo(tileID: t.id, fill: false)
    }

    /// Shows another workspace in this window. One that's open in another
    /// window or tab brings that one forward instead; returns the controller
    /// that now shows it, for callers that go on to act there.
    @discardableResult
    func switchBoard(_ id: String) -> CanvasController {
        guard store.board(id) != nil, !(id == boardID && renderedBoardID == id) else { return self }
        if id != boardID { WorkflowInsights.shared.record(.workspaceSwitches) }
        if let other = Windows.shared.showing(id), other.controller !== self {
            other.bringForward()
            return other.controller
        }
        // A tween still running would write this board's viewport into the next one.
        canvas.cancelCamera()
        // You stay in the mode you're in (Harness or Code); callers that want
        // the other one (opening a chat, showing a tile) set it after.
        let mode = board.currentMode
        boardID = id
        model?.boardID = id
        if canvas.window?.isKeyWindow ?? true || Windows.shared.all.count <= 1 { store.currentBoardID = id }
        if board.currentMode != mode {
            if mode == .harness { model?.ensureHarness() }
            store.update(id) { $0.mode = mode }
        }
        store.scheduleSave()
        Windows.shared.saveSoon()
        reconcile()   // parks this board's full-screen tile and restores the other's
        return self
    }

    /// Snap all tiles into a tidy grid (the "mosaic" layout command).
    func tidy() {
        let tiles = board.tiles.filter { $0.kind != .subagent }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        guard !tiles.isEmpty else { return }
        let cols = max(1, Int(Double(tiles.count).squareRoot().rounded(.up)))
        let origin = tiles.map(\.frame.origin).reduce(CGPoint(x: CGFloat.infinity, y: .infinity)) { CGPoint(x: min($0.x, $1.x), y: min($0.y, $1.y)) }
        var x = origin.x, y = origin.y, rowH: CGFloat = 0
        var frames: [String: CGRect] = [:]
        for (i, t) in tiles.enumerated() {
            if i > 0 && i % cols == 0 { x = origin.x; y += rowH + 44; rowH = 0 }
            frames[t.id] = CGRect(origin: CanvasView.snap(CGPoint(x: x, y: y)), size: t.frame.size)
            x += t.frame.width + 44
            rowH = max(rowH, t.frame.height)
        }
        store.update(board.id) { b in for i in b.tiles.indices { if let f = frames[b.tiles[i].id] { b.tiles[i].frame = f } } }
        reconcile()
        layoutSubagents()
        zoomToFit()
    }

    // MARK: Rename

    func renameTile(_ id: String) {
        guard let t = board.tile(id) else { return }
        prompt(title: "Rename tile", value: t.displayName) { [weak self] s in
            self?.store.updateTile(id) { $0.name = s.isEmpty ? nil : s }
            self?.reconcile()
        }
    }

    func renameFrame(_ id: String) {
        guard let f = board.frames.first(where: { $0.id == id }) else { return }
        prompt(title: "Name this frame", value: f.title) { [weak self] s in
            self?.store.update(self?.board.id ?? "") { b in if let i = b.frames.firstIndex(where: { $0.id == id }) { b.frames[i].title = s.isEmpty ? "Frame" : s } }
            self?.reconcile()
        }
    }

    func promptText(title: String, value: String, button: String, done: @escaping (String) -> Void) {
        prompt(title: title, value: value, button: button, done: done)
    }

    private func prompt(title: String, value: String, button: String = "Save", done: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        if let w = canvas.window {
            alert.beginSheetModal(for: w) { r in if r == .alertFirstButtonReturn { done(field.stringValue) } }
        }
    }

    // MARK: Menus

    func contextMenu(for id: String) -> NSMenu? {
        guard let t = board.tile(id) else { return nil }
        let m = NSMenu()
        m.addItem(MenuAction("Rename…") { [weak self] in self?.renameTile(id) })
        m.addItem(MenuAction("Focus") { [weak self] in self?.flyTo(tileID: id, fill: true) })
        if t.isTerminalBacked || t.kind == .diff {
            m.addItem(MenuAction("Show diff") { [weak self] in self?.newDiff(for: id) })
        }
        m.addItem(MenuAction("Put in a frame") { [weak self] in self?.newFrame(around: [id]) })
        if t.isTerminalBacked {
            m.addItem(MenuAction("Restart session") { [weak self] in self?.restartSession(id) })
        }
        if canMoveToChat(t) {
            m.addItem(MenuAction("Continue as a chat") { [weak self] in self?.moveToChat(id) })
        }
        if let name = t.follows, t.state == .working {
            m.addItem(MenuAction("Stop \(name)") { [weak self] in self?.stopFollowed(id) })
        }
        if t.kind == .logs, t.watchCommand != nil, t.follows == nil {
            m.addItem(MenuAction(t.keepAlive == true ? "Restart server" : "Run again") { [weak self] in self?.rerunWatch(id) })
            if t.keepAlive == true {
                m.addItem(MenuAction("Stop server") { [weak self] in self?.stopServer(id) })
            } else if t.state != .working {
                m.addItem(MenuAction("Keep running (restart on exit)") { [weak self] in
                    self?.store.updateTile(id) { $0.keepAlive = true }
                    self?.rerunWatch(id)
                })
            }
        }
        if t.kind == .logs || t.kind == .pr {
            m.addItem(MenuAction(t.kind == .pr ? "Send failures to agent" : "Send output to agent") { [weak self] in
                guard let self else { return }
                if t.kind == .pr, let info = (self.tileView(id)?.content as? PRTileContent)?.info { self.sendPRFailures(id, info) }
                else { self.sendFailure(id) }
            })
            let auto = MenuAction("Send failures automatically") { [weak self] in self?.toggleAutoSend(id) }
            auto.state = t.autoSend == true ? .on : .off
            m.addItem(auto)
        }
        if t.kind == .agent || t.kind == .diff {
            m.addItem(MenuAction("Follow pull request") { [weak self] in
                guard let self, let dir = t.worktree ?? t.target ?? t.cwd, let pr = self.newPR(repo: dir, from: id) else { return }
                if t.kind == .agent { self.addLink(from: pr, to: id) }
            })
        }
        if t.kind == .agent {
            m.addItem(MenuAction("Review with a new agent") { [weak self] in self?.startReview(of: id) })
        }
        if store.boards.count > 1 || !store.portals(of: id).isEmpty { addPortalItems(to: m, for: t) }
        let links = board.links.filter { $0.from == id || $0.to == id }
        if !links.isEmpty {
            m.addItem(.separator())
            for l in links where l.from == id {
                let name = board.tile(l.to)?.displayName ?? l.to
                let item = MenuAction("Hand off to \(name) when done") { [weak self] in self?.toggleHandoff(l.id) }
                item.state = l.isHandoff ? .on : .off
                m.addItem(item)
            }
            for l in links {
                let other = l.from == id ? l.to : l.from
                let name = board.tile(other)?.displayName ?? other
                m.addItem(MenuAction("Unlink \(name)") { [weak self] in self?.removeLink(l.id) })
            }
        }
        m.addItem(.separator())
        m.addItem(MenuAction("Close tile") { [weak self] in self?.closeTile(id) })
        return m
    }

    func canvasMenu(at p: CGPoint) -> NSMenu? {
        let w = canvas.toWorld(p)
        let m = NSMenu()
        m.addItem(MenuAction("New agent…") { [weak self] in
            guard let self else { return }
            self.pendingPlacement = (w, self.frame(at: w)?.id, Date().addingTimeInterval(120))
            self.model?.focusDispatch()
        })
        m.addItem(MenuAction("New terminal") { [weak self] in _ = self?.newTerminal(at: w) })
        m.addItem(MenuAction("New note") { [weak self] in self?.newNote(at: w) })
        m.addItem(MenuAction("New browser") { [weak self] in self?.open(target: "http://localhost:3000", at: w) })
        m.addItem(MenuAction("Watch a command…") { [weak self] in self?.promptWatch(at: w) })
        m.addItem(MenuAction("Run dev server…") { [weak self] in self?.promptServer(at: w) })
        m.addItem(MenuAction("Start Remote Control…") { [weak self] in self?.promptRemoteControl(at: w) })
        m.addItem(MenuAction("Follow pull request") { [weak self] in
            guard let self else { return }
            self.newPR(repo: self.board.root ?? self.defaultCwd, at: w)
        })
        m.addItem(MenuAction("New frame") { [weak self] in self?.newFrame() })
        m.addItem(.separator())
        m.addItem(MenuAction("Tidy up") { [weak self] in self?.tidy() })
        m.addItem(MenuAction("Save layout…") { [weak self] in self?.promptSaveLayout() })
        m.addItem(MenuAction("Zoom to fit") { [weak self] in self?.zoomToFit() })
        return m
    }

    func frameMenu(_ id: String) -> NSMenu {
        let m = NSMenu()
        let collapsed = board.frames.first { $0.id == id }?.collapsed ?? false
        m.addItem(MenuAction("New agent here…") { [weak self] in self?.newAgentInFrame(id) })
        m.addItem(MenuAction("New terminal here") { [weak self] in self?.newTerminalInFrame(id) })
        m.addItem(.separator())
        m.addItem(MenuAction(collapsed ? "Expand" : "Collapse") { [weak self] in self?.toggleCollapsed(id) })
        m.addItem(MenuAction("Zoom to frame") { [weak self] in self?.zoomToFrame(id) })
        m.addItem(MenuAction("Tidy tiles") { [weak self] in self?.tidyFrame(id) })
        m.addItem(MenuAction("Rename…") { [weak self] in self?.renameFrame(id) })
        m.addItem(.separator())
        m.addItem(MenuAction("Close all tiles in frame…") { [weak self] in self?.closeTilesInFrame(id) })
        m.addItem(MenuAction("Delete frame (keep tiles)") { [weak self] in self?.deleteFrame(id) })
        return m
    }

    // MARK: Picker

    func showPicker(at viewPoint: CGPoint) { model?.showPicker(world: canvas.toWorld(viewPoint), view: viewPoint) }
    func dismissPicker() { model?.pickerPoint = nil }

    // MARK: Links & messaging

    /// Links two tiles on the same board (cross-board pairs need a portal).
    @discardableResult
    func addLink(from: String, to: String, kind: Link.Kind = .manual) -> Bool {
        guard from != to, let owner = store.findTile(from)?.board, owner.tile(to) != nil else { return false }
        guard !owner.links.contains(where: { ($0.from == from && $0.to == to) || ($0.from == to && $0.to == from) }) else { return true }
        store.update(owner.id) { $0.links.append(Link(from: from, to: to, kind: kind)) }
        canvas.linksView.refresh()
        return true
    }

    private func boardWithLink(_ id: String) -> String? { store.boards.first { $0.links.contains { $0.id == id } }?.id }

    func removeLink(_ id: String) {
        guard let b = boardWithLink(id) else { return }
        store.update(b) { $0.links.removeAll { $0.id == id } }
        canvas.linksView.refresh()
    }

    func linkedTiles(of id: String) -> [(Link, Tile)] {
        guard let (b, _) = store.findTile(id) else { return [] }
        return b.links.compactMap { l in
            let other = l.from == id ? l.to : (l.to == id ? l.from : nil)
            return other.flatMap { b.tile($0) }.map { (l, $0) }
        }
    }

    enum Delivery: Equatable {
        case delivered
        case queued(String)
        var text: String {
            switch self { case .delivered: return "delivered"; case .queued(let r): return "queued: " + r }
        }
    }

    /// Delivers a message from one tile's agent to a linked (or portaled) tile's agent.
    @discardableResult
    func sendMessage(from: String, to: String, text: String, remoteName: String? = nil, reportID: String? = nil, noReply: Bool = false) -> Result<Delivery, PortalError> {
        // To a remote agent (Codex elsewhere, through /mcp): agents it messaged or
        // started may answer; it picks the message up with read_messages.
        if let rc = RemoteMCP.shared.client(to) {
            guard RemoteMCP.shared.mayReply(from: from, to: to) else {
                return .failure(PortalError("\(rc.name) hasn't messaged you; only agents it talked to can message it."))
            }
            let name = store.findTile(from)?.tile.displayName ?? from
            store.inbox[to, default: []].append(AgentMessage(from: from, fromName: name, text: text))
            return .success(.delivered)
        }
        // To a harness chat: from another chat of its workspace, or a tile it
        // started; it reads it as a new message.
        if let c = store.findChat(to) {
            if let err = Self.chatMessageRefusal(from: from, to: to, boards: store.boards) { return .failure(PortalError(err)) }
            guard let s = HarnessSessions.shared.session(to, boardID: c.board.id) else { return .failure(PortalError("That chat is gone.")) }
            var msg: AgentMessage
            if let peer = store.findChat(from) {
                let key = "chatmsg:\(from)>\(to)"
                let recent = (handoffLog[key] ?? []).filter { Date().timeIntervalSince($0) < 600 }
                guard recent.count < 20 else { return .failure(PortalError("Paused: 20 messages to that chat in 10 minutes. Wait for the user.")) }
                handoffLog[key] = recent + [Date()]
                msg = AgentMessage(from: from, fromName: (peer.agent?.name ?? "Harness agent") + " (harness chat)", text: text)
            } else {
                let src = store.findTile(from)!.tile
                msg = AgentMessage(from: from, fromName: src.displayName, text: text)
                if [.logs, .pr, .run].contains(src.kind) { msg.noReply = true }
            }
            // A Codex question consumes the next user answer. A report from
            // another agent should wait for the turn, never answer for them.
            let formatted = Self.format(msg, reportID: reportID)
            if s.state == .waiting || !s.openAsks.isEmpty { s.queued.append(formatted) }
            else { s.send(formatted) }
            return .success(.delivered)
        }
        guard let (b, target) = store.findTile(to) else { return .failure(PortalError("No such tile")) }
        let chatSource = remoteName == nil ? store.findChat(from) : nil
        if chatSource != nil, target.delegatedBy != from {
            return .failure(PortalError("You can message only the wall agents you started (see list_links)."))
        }
        let route = chatSource == nil && remoteName == nil ? Portals.route(from: from, to: to, boards: store.boards, portals: store.portals) : nil
        guard chatSource != nil || route != nil || remoteName != nil else {
            return .failure(PortalError("Those tiles aren't linked. Ask the user to connect them on the canvas, or use open_portal for an agent on another board."))
        }
        guard target.kind == .agent || hookedTiles.contains(to) else { return .failure(PortalError("\(target.displayName) isn't running an agent.")) }
        let srcInfo = store.findTile(from)
        let source = srcInfo?.tile
        var fromName = remoteName ?? chatSource.map { ($0.agent?.name ?? "Harness agent") + " (harness)" } ?? source?.displayName ?? from
        switch route {
        case .link(let link, let lb)?:
            store.update(lb.id) { bb in if let i = bb.links.firstIndex(where: { $0.id == link.id }) { bb.links[i].lastActivity = Date() } }
            if lb.id == board.id { canvas.linksView.pulse(link: link, fromTile: from, text: text) }
        case .portal(let p)?:
            if let sb = srcInfo?.board { fromName += " (\(sb.name))" }
            portalTransit(p, from: from, to: to)
        case nil: break
        }
        var msg = AgentMessage(from: from, fromName: fromName, text: text)
        if noReply || [.logs, .pr, .run].contains(source?.kind) { msg.noReply = true }
        if target.state == .working || target.state == .waiting {
            store.inbox[to, default: []].append(msg) // delivered by the Stop hook
            return .success(.delivered)
        }
        if let s = surface(for: to) {
            s.submit(Self.format(msg))
            setState(to, .working, message: "Message from \(fromName)")
            return .success(.delivered)
        }
        let queuedReason = "\(target.displayName) isn't running; it gets the message when board \(b.name) is opened"
        guard let sid = target.sessionID, !notRunning.contains(to) else {
            store.inbox[to, default: []].append(msg)
            pendingDelivery.insert(to)
            return .success(.queued(queuedReason))
        }
        // Its board isn't open: type it into the session directly. Its view
        // waits until the paste is done.
        submitsInFlight.insert(to)
        setState(to, .working, message: "Message from \(fromName)")
        Sessions.submit(sid, text: Self.format(msg)) { [weak self] ok in
            guard let self else { return }
            self.inputFinished(to)
            guard !ok else { return }
            // Couldn't reach it: hand it over when it's next shown or finishes a turn.
            self.store.inbox[to, default: []].append(msg)
            self.pendingDelivery.insert(to)
            self.setState(to, .idle, message: "Message waiting: \(fromName)")
        }
        return .success(.delivered)
    }

    /// Why a message to harness chat `to` isn't allowed (nil = allowed): the
    /// other chats of its workspace, and tiles it started, can message it.
    static func chatMessageRefusal(from: String, to: String, boards: [Board]) -> String? {
        let chat = { (id: String) in boards.first { $0.harness?.session(id) != nil } }
        guard let tb = chat(to) else { return "No such chat." }
        if from == to { return "That's this chat." }
        if let fb = chat(from) { return fb.id == tb.id ? nil : "That chat is in another workspace." }
        if boards.lazy.compactMap({ $0.tile(from) }).first?.delegatedBy == to { return nil }
        return "Only tiles that harness agent started can message it."
    }

    /// `sendMessage` for callers that only care whether it failed.
    func messageError(from: String, to: String, text: String) -> String? {
        if case .failure(let e) = sendMessage(from: from, to: to, text: text) { return e.message }
        return nil
    }

    /// A background paste into a tile finished: its view may be created now.
    func inputFinished(_ id: String) {
        submitsInFlight.remove(id)
        if board.tile(id) != nil { reconcile() }
    }

    /// Types into a terminal whether or not it's on screen.
    func typeInto(_ id: String, chunks: [(Data, UInt32)]) -> String? {
        guard let t = store.findTile(id)?.tile, t.isTerminalBacked, let sid = t.sessionID else { return "no terminal with that id" }
        if notRunning.contains(id) { return "\(t.displayName) isn't running" }
        submitsInFlight.insert(id)
        Sessions.sendInput(sid, chunks: chunks) { [weak self] _ in self?.inputFinished(id) }
        return nil
    }

    /// Delivers the next queued message to an idle agent whose terminal is up.
    func flushInbox(_ id: String) {
        pendingDelivery.remove(id)
        guard let t = store.findTile(id)?.tile, t.state != .working, t.state != .waiting,
              var queue = store.inbox[id], !queue.isEmpty, let s = surface(for: id) else { return }
        let m = queue.removeFirst()
        store.inbox[id] = queue.isEmpty ? nil : queue
        s.submit(Self.format(m))
        setState(id, .working, message: "Message from \(m.fromName)")
    }

    static func format(_ m: AgentMessage, reportID: String? = nil) -> String {
        let receipt = reportID.map { "; report " + $0 } ?? ""
        let kind = m.from.hasPrefix("h-") ? "chat" : "tile"
        let reply = m.noReply == true ? "" : "; reply with the pitwall send_message tool"
        return "[Pitwall message from \"\(m.fromName)\" (\(kind) \(m.from))\(reply)\(receipt)] \(m.text)"
    }

    // MARK: Agent status

    func setState(_ id: String, _ s: AgentState, message: String? = nil) {
        guard let (_, t) = store.findTile(id) else { return }
        let changed = t.state != s
        // Hooks repeat the state they already reported (every tool call is
        // "working"); nothing to store or lay out.
        if !changed, message == nil || message == t.statusMessage { return }
        store.updateTile(id) {
            if changed { $0.stateSince = Date() }
            $0.state = s
            if let message { $0.statusMessage = message }
        }
        if changed, s == .error, t.kind == .agent { WorkflowInsights.shared.record(.errors) }
        if changed && s == .waiting { notifyAttention(id) }
        // Agents without hooks (Codex) report to their harness chat when they stop.
        if changed, s == .done || s == .error, t.delegatedBy != nil, t.kind == .agent, !hookedTiles.contains(id),
           t.state == .working {
            let tail = t.sessionID.flatMap { Sessions.scrollback($0, bytes: 6000) }.map(Sessions.plain) ?? ""
            reportToChat(id, result: String(tail.suffix(2500)), failed: s == .error)
        }
        // It no longer needs you: drop its "needs you" toasts.
        if changed && t.state == .waiting && s != .waiting {
            for m in Windows.shared.models { m.toasts.removeAll { $0.tileID == id && $0.kind == .attention } }
        }
        if changed { model?.objectWillChange.send(); updateAttentionBadge() }
        if board.id == store.findTile(id)?.board.id { setNeedsReconcile() }
    }

    private func updateAttentionBadge() {
        let n = store.boards.flatMap(\.tiles).filter { $0.state == .waiting }.count
        NSApp.dockTile.badgeLabel = n > 0 && Prefs.shared.dockBadge ? "\(n)" : nil
        for m in Windows.shared.models { m.refreshAttention() }
        if Windows.shared.all.isEmpty { model?.refreshAttention() }
    }

    private func notifyAttention(_ id: String) {
        guard let (b, t) = store.findTile(id) else { return }
        // Told in the window showing its workspace, else the frontmost one.
        let shower = Windows.shared.showing(b.id)?.controller
        let visibleAndFocused = NSApp.isActive && shower?.focusedTileID == id && shower?.canvas.window?.isKeyWindow == true
        if visibleAndFocused { return }
        let prefs = Prefs.shared
        if prefs.toasts {
            (Windows.shared.model(forBoard: b.id) ?? model)?.toast(.init(kind: .attention, title: t.displayName, body: t.statusMessage ?? "Needs your input", tileID: id))
        }
        if prefs.sound { NSSound(named: "Glass")?.play() }
        if !NSApp.isActive && prefs.systemNotifications {
            let c = UNMutableNotificationContent()
            c.title = t.displayName
            c.body = t.statusMessage ?? "Needs your input"
            c.userInfo = ["tile": id]
            if let p = ApprovalCenter.shared.pending(for: id) {
                c.userInfo["pending"] = p.id
                c.categoryIdentifier = "pw.approval"
            }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pw-\(id)-\(Date().timeIntervalSince1970)", content: c, trigger: nil))
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    /// Claude Code hook events → status. Returns optional hook output JSON.
    func handleHook(tileID: String, args: [String: String]) -> String? {
        guard let tile = store.findTile(tileID)?.tile else { return nil }
        markLaunched(tile)
        rememberConversation(tile, args: args)
        hookedTiles.insert(tileID)
        screenWaiting.remove(tileID)
        backgroundEndedAt[tileID] = nil
        let event = args["event"] ?? ""
        let tool = args["tool_name"] ?? ""
        DevStats.hookEvents += 1
        DevStats.lastHook = (event, Date())
        // Any progress means a pending permission was answered in the terminal.
        if ["PostToolUse", "UserPromptSubmit", "Stop", "SessionEnd"].contains(event) {
            ApprovalCenter.shared.passThrough(tileID: tileID)
        }
        switch event {
        case "UserPromptSubmit":
            if let p = args["prompt"], !p.isEmpty {
                Timelines.shared.add(tileID, p.hasPrefix("[Pitwall message") || p.hasPrefix(Portals.promptMarker) ? .message : .prompt, p)
            }
        case "PreToolUse":
            if let d = describe(tool: tool, args: args) { Timelines.shared.add(tileID, tool == "Task" || tool == "Agent" ? .subagent : .tool, d) }
        case "Notification":
            if let m = args["message"] { Timelines.shared.add(tileID, .notification, m) }
        case "Stop":
            Timelines.shared.add(tileID, .done, args["last_assistant_message"].map { String($0.prefix(200)) } ?? "Finished its turn")
            // It was fixing a watch's failure: run the watch again to check.
            // (Not yet if a queued message, maybe that failure, is about to be delivered.)
            if (store.inbox[tileID] ?? []).isEmpty, let w = fixRequests.removeValue(forKey: tileID), store.findTile(w) != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.rerunWatch(w) }
            }
        default: break
        }
        switch event {
        case "SessionStart":
            store.updateTile(tileID) { if $0.kind == .terminal { $0.kind = .agent } }
            setState(tileID, .idle)
            if let ctx = promptContext(for: tileID) {
                return Self.hookJSON(["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": ctx]])
            }
        case "UserPromptSubmit":
            setWaitingOn(tileID, nil)
            let prompt = args["prompt"] ?? ""
            store.updateTile(tileID) { t in
                if t.kind == .terminal { t.kind = .agent }
                if !prompt.isEmpty && !prompt.hasPrefix("[Pitwall message") && !prompt.hasPrefix(Portals.promptMarker) {
                    t.task = prompt
                    if t.name == nil && (t.autoName == nil || t.autoName == AgentKind.claude.title) { t.autoName = ClaudeIntegration.name(fromTask: prompt) }
                }
            }
            clearFinishedSubagents(of: tileID)
            setState(tileID, .working, message: nil)
            if let ctx = promptContext(for: tileID) {
                return Self.hookJSON(["hookSpecificOutput": ["hookEventName": "UserPromptSubmit", "additionalContext": ctx]])
            }
        case "PreToolUse":
            if tool == "Task" || tool == "Agent" {
                let bg = ["1", "true"].contains(args["input.run_in_background"] ?? "")
                if bg, let u = args["tool_use_id"] { backgroundToolUses.insert(u) }
                spawnSubagent(parent: tileID, toolUseID: args["tool_use_id"],
                              description: args["input.description"] ?? "Sub-agent", type: args["input.subagent_type"])
            }
            setState(tileID, .working, message: describe(tool: tool, args: args))
            let bgShell = ["1", "true"].contains(args["input.run_in_background"] ?? "")
            setWaitingOn(tileID, tool == "Bash" && !bgShell ? Self.blockingWait(args["input.command"] ?? "") : nil)
        case "PostToolUse":
            setWaitingOn(tileID, nil)
            if tool == "Task" || tool == "Agent" {
                let u = args["tool_use_id"]
                let launched = u.map { backgroundToolUses.remove($0) != nil } ?? false
                if launched || args["response.status"] == "async_launched" {
                    // It returned right away and keeps running: SubagentStop ends it.
                    if let aid = args["response.agentId"], let k = subagentTile(parent: tileID, toolUseID: u) { backgroundSubagents[aid] = k }
                } else {
                    finishSubagent(parent: tileID, toolUseID: u)
                }
                refreshBackground(tileID)
            }
            if store.findTile(tileID)?.tile.state == .waiting { setState(tileID, .working) }
        case "SubagentStop":
            if let aid = args["agent_id"], let k = backgroundSubagents.removeValue(forKey: aid) {
                if store.findTile(k)?.tile.state == .working { setState(k, .done) }
                refreshBackground(tileID)
                noteBackgroundEnded(tileID)
            }
        case "Notification":
            let msg = args["message"] ?? "Needs your input"
            // "Waiting for your input" is an idle reminder after a finished
            // turn, not a blocking question: that's Done, not Needs you.
            if args["notification_type"] == "idle_prompt" || msg.localizedCaseInsensitiveContains("waiting for your input") {
                // Still waiting on CI or background work: not done yet.
                if !refreshBackground(tileID, turnEnded: true).isEmpty { break }
                if store.findTile(tileID)?.tile.state != .waiting { setState(tileID, focusedTileID == tileID ? .idle : .done) }
                break
            }
            setState(tileID, .waiting, message: msg)
        case "Stop":
            setWaitingOn(tileID, nil)
            if var queue = store.inbox[tileID], !queue.isEmpty {
                let m = queue.removeFirst()
                store.inbox[tileID] = queue.isEmpty ? nil : queue
                setState(tileID, .working, message: "Message from \(m.fromName)")
                let out: [String: Any] = ["decision": "block", "reason": Self.format(m)]
                return (try? JSONSerialization.data(withJSONObject: out)).map { String(decoding: $0, as: UTF8.self) }
            }
            let summary = args["last_assistant_message"].map { String($0.prefix(160)) }
            // Background work still running: the agent picks up again when it
            // ends, so this turn isn't the finish (no Done, no hand-off yet).
            if !refreshBackground(tileID, turnEnded: true).isEmpty {
                setState(tileID, .idle, message: summary)
                break
            }
            setState(tileID, focusedTileID == tileID && NSApp.isActive ? .idle : .done, message: summary)
            handOff(from: tileID, result: args["last_assistant_message"] ?? "")
        case "SessionEnd":
            endBackground(of: tileID)
            // A remote session that finished its work stays Done when its process goes away.
            if let t = store.findTile(tileID)?.tile, t.kind == .remote, t.state == .done || t.state == .error { break }
            setState(tileID, .idle, message: nil)
        default:
            break
        }
        return nil
    }

    private func markLaunched(_ t: Tile) {
        if t.awaitingLaunch != nil { store.updateTile(t.id) { $0.awaitingLaunch = nil } }
    }

    /// Follows the tile's conversation through /clear and /resume.
    private func rememberConversation(_ t: Tile, args: [String: String]) {
        // SessionEnd names the conversation being left, not the current one.
        guard t.kind != .remote, t.rcSpawn == nil, args["event"] != "SessionEnd",
              let id = args["session_id"], !id.isEmpty else { return }
        let path = args["transcript_path"]
        guard t.claudeSession != id || t.claudeTranscript != path else { return }
        store.updateTile(t.id) { $0.claudeSession = id; $0.claudeTranscript = path }
    }

    static func hookJSON(_ obj: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: obj)).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Workflows (stage D)

    /// Recent hand-offs per link, to stop runaway ping-pong between agents.
    private var handoffLog: [String: [Date]] { get { CanvasShared.s.handoffLog } set { CanvasShared.s.handoffLog = newValue } }

    /// Pipeline links: send a finished turn's result downstream.
    func handOff(from tileID: String, result: String) {
        guard let (b, src) = store.findTile(tileID) else { return }
        if src.delegatedBy != nil { reportToChat(tileID, result: result) }
        for link in b.links where link.from == tileID && link.isHandoff {
            let recent = (handoffLog[link.id] ?? []).filter { Date().timeIntervalSince($0) < 600 }
            guard recent.count < 4 else {
                model?.toast(.init(kind: .info, title: "Hand-off paused", body: "\(src.displayName) handed off 4 times in 10 minutes. Check the pipeline.", tileID: tileID))
                continue
            }
            handoffLog[link.id] = recent + [Date()]
            var text = "\(src.displayName) finished its step. Its result:\n\n" + String(result.prefix(4000))
            if let br = src.branch { text += "\n\n(Its work is on branch \(br)\(src.worktree.map { " in \($0)" } ?? "").)" }
            if case .failure(let err) = sendMessage(from: tileID, to: link.to, text: text) {
                model?.toast(.init(kind: .error, title: "Couldn't hand off", body: err.message, tileID: link.to))
            }
        }
    }

    /// A wall agent a harness chat started finished a turn: send the chat its result.
    func reportToChat(_ tileID: String, result: String, failed: Bool = false) {
        guard let src = store.findTile(tileID)?.tile, let chatID = src.delegatedBy, store.findChat(chatID) != nil else { return }
        let key = "chat:" + tileID
        let recent = (handoffLog[key] ?? []).filter { Date().timeIntervalSince($0) < 600 }
        guard recent.count < 6 else {
            model?.toast(.init(kind: .info, title: "Reports paused", body: "\(src.displayName) reported back 6 times in 10 minutes.", tileID: tileID))
            return
        }
        handoffLog[key] = recent + [Date()]
        var text = "Wall agent \"\(src.displayName)\" (tile \(tileID)) \(failed ? "stopped with an error" : "finished its turn")."
        if let br = src.branch { text += " Its work is on branch \(br)\(src.worktree.map { " in \($0)" } ?? "")." }
        let r = result.trimmingCharacters(in: .whitespacesAndNewlines)
        text += r.isEmpty ? " It left no final message; read_tile shows its output." : " Its result:\n\n" + String(r.suffix(4000))
        if case .failure(let err) = sendMessage(from: tileID, to: chatID, text: text) {
            model?.toast(.init(kind: .error, title: "Couldn't report back", body: err.message, tileID: tileID))
        }
    }

    func toggleHandoff(_ linkID: String) {
        guard let bid = boardWithLink(linkID) else { return }
        store.update(bid) { b in
            if let i = b.links.firstIndex(where: { $0.id == linkID }) {
                b.links[i].handoff = !(b.links[i].handoff ?? false)
                b.links[i].kind = .manual
            }
        }
        canvas.linksView.refresh()
    }

    /// Linked notes plus portal peers, given to the agent on every prompt.
    func promptContext(for tileID: String) -> String? {
        let parts = [sharedNotesContext(for: tileID), Portals.context(for: tileID, boards: store.boards, portals: store.portals)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Notes linked to an agent are given to it as context on every prompt.
    func sharedNotesContext(for tileID: String) -> String? {
        let notes = linkedTiles(of: tileID).map(\.1).filter { $0.kind == .note || $0.kind == .code }
        guard !notes.isEmpty else { return nil }
        var out = "Shared notes from Pitwall (linked to you on the canvas; you may edit these files to update them):\n"
        for n in notes {
            guard let path = n.target, let s = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            out += "\n--- \(path) ---\n" + String(s.prefix(6000)) + "\n"
        }
        return out
    }

    /// Starts a reviewer agent on the same checkout, linked to the worker.
    func startReview(of tileID: String) {
        guard let t = board.tile(tileID) else { return }
        let dir = t.worktree ?? t.cwd ?? defaultCwd
        let task = """
        You are reviewing the work of another agent: Pitwall tile \(tileID) ("\(t.displayName)")\(t.branch.map { " on branch \($0)" } ?? ""). \
        Read its changes (git diff against the base branch, plus uncommitted changes). Look for bugs, missing tests, \
        risky changes and anything that doesn't match the task\(t.task.map { " (\"\(String($0.prefix(300)))\")" } ?? ""). \
        Do not edit files yourself. When done, use the pitwall send_message tool to send concise, actionable findings to tile \(tileID).
        """
        let near = CGPoint(x: t.frame.maxX + 66, y: t.frame.minY)
        guard let id = newAgent(task: task, repo: dir, worktree: false, agent: .claude,
                          at: freeSpot(size: Self.defaultSize(.agent), near: near), name: "Review  " + t.displayName) else { return }
        addLink(from: tileID, to: id, kind: .manual)
    }

    /// Fan-out: the same task in N worktrees, framed, with a Compare tile.
    @discardableResult
    func fanOut(task: String, repo: String?, agent: AgentKind, count: Int, images: [URL] = []) -> [String] {
        let size = Self.defaultSize(.agent)
        let tb = targetBoard
        let onScreen = tb.id == board.id
        var origin: CGPoint
        if onScreen {
            let v = canvas.visibleWorldRect
            origin = CanvasView.snap(CGPoint(x: v.minX + 120, y: v.minY + 140))
        } else {
            origin = Portals.spotStart(on: tb, viewSize: canvas.bounds.size, size: CGSize(width: (size.width + 44) * CGFloat(count), height: size.height))
        }
        origin = freeSpot(size: CGSize(width: (size.width + 44) * CGFloat(count), height: size.height + 300), near: origin)
        var ids: [String] = []
        for i in 0..<count {
            let at = CGPoint(x: origin.x + CGFloat(i) * (size.width + 44), y: origin.y)
            guard let id = newAgent(task: task, repo: repo, worktree: true, agent: agent, at: at,
                                    name: "Attempt \(i + 1)  " + ClaudeIntegration.name(fromTask: task), images: images) else { break }
            ids.append(id)
        }
        guard ids.count > 1 else { return ids }
        var cmp = Tile(kind: .compare, frame: .zero)
        cmp.target = ids.joined(separator: ",")
        cmp.cwd = repo
        cmp.autoName = "Compare attempts"
        cmp.frame.size = CGSize(width: 726, height: 330)
        let cmpID = addTile(cmp, at: CGPoint(x: origin.x, y: origin.y + size.height + 44), focus: false)
        for id in ids { addLink(from: id, to: cmpID, kind: .spawned) }
        var rect = CGRect(x: origin.x - 24, y: origin.y - 68, width: (size.width + 44) * CGFloat(count) - 20, height: size.height + 330 + 44 + 92)
        rect = CanvasView.snap(rect)
        var f = FrameGroup(title: "Fan-out · " + ClaudeIntegration.name(fromTask: task), frame: rect)
        f.colorIndex = tb.frames.count
        let members = Set(ids + [cmpID])
        store.update(tb.id) { b in
            b.frames.append(f)
            for i in b.tiles.indices where members.contains(b.tiles[i].id) { b.tiles[i].frameGroupID = f.id }
        }
        if onScreen {
            fitFrame(f.id)
            reconcile()
            if !quietCreation { zoomToFit() }
        }
        return ids + [cmpID]
    }

    /// Merges a winning attempt into its repo (in a terminal so you see it).
    func pickAttempt(_ tileID: String) {
        guard let t = store.findTile(tileID)?.tile, let branch = t.branch, let wt = t.worktree,
              let top = Git.toplevel((wt as NSString).deletingLastPathComponent + "/../..") ?? Git.toplevel(wt) else { return }
        let alert = NSAlert()
        alert.messageText = "Merge \(branch)?"
        alert.informativeText = "Commits the attempt's changes on its branch and merges it into the checked-out branch of \((top as NSString).lastPathComponent). You'll see every step in a terminal tile."
        alert.addButton(withTitle: "Merge")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let cmd = "git -C \(shellQuote(wt)) add -A && (git -C \(shellQuote(wt)) diff --cached --quiet || git -C \(shellQuote(wt)) commit -m \(shellQuote("Attempt: " + (t.task ?? branch)))) && git merge --no-ff \(shellQuote(branch))"
        _ = newTerminal(cwd: top, command: cmd, name: "Merge " + branch)
    }

    private func describe(tool: String, args: [String: String]) -> String? {
        if let c = args["input.command"] { return "$ " + String(c.prefix(120)) }
        if let f = args["input.file_path"] { return "\(tool) \((f as NSString).lastPathComponent)" }
        if let d = args["input.description"] { return d }
        return tool.isEmpty ? nil : tool
    }

    // MARK: Sub-agents

    private func spawnSubagent(parent: String, toolUseID: String?, description: String, type: String?) {
        guard Prefs.shared.showSubagents, let (b, p) = store.findTile(parent) else { return }
        var t = Tile(kind: .subagent, frame: .zero)
        t.autoName = type.map { "\($0) · \(description)" } ?? description
        t.statusMessage = description
        t.state = .working
        t.sessionID = toolUseID // remember which Task call this is
        t.frame.size = Self.defaultSize(.subagent)
        t.z = b.maxZ + 1
        store.update(b.id) { $0.tiles.append(t); $0.links.append(Link(from: p.id, to: t.id, kind: .spawned)) }
        layoutSubagents()
        if b.id == board.id { reconcile() }
    }

    private func subagentTile(parent: String, toolUseID: String?) -> String? {
        guard let (b, _) = store.findTile(parent) else { return nil }
        let kids = b.links.filter { $0.from == parent && $0.kind == .spawned }.map(\.to)
        return b.tiles.first { kids.contains($0.id) && $0.kind == .subagent && $0.sessionID == toolUseID }?.id
    }

    // MARK: Waiting on something external

    private func setWaitingOn(_ tileID: String, _ label: String?) {
        guard let t = store.findTile(tileID)?.tile, t.waitingOn != label else { return }
        store.updateTile(tileID) {
            $0.waitingOn = label
            $0.waitingSince = label == nil ? nil : ($0.waitingSince ?? Date())
        }
        model?.objectWillChange.send()
        reconcileIfCurrent(tileID)
    }

    /// What a shell command is blocked waiting on, if that's all it does:
    /// CI runs, PR checks, rollouts, sleeps and poll loops.
    static func blockingWait(_ command: String) -> String? {
        let c = command
        func first(_ pattern: String) -> String? {
            guard let r = c.range(of: pattern, options: .regularExpression) else { return nil }
            return String(c[r])
        }
        if c.contains("gh run watch") {
            if let id = first(#"gh run watch\s+(\d+)"#)?.split(separator: " ").last { return "CI run \(id)" }
            return "a CI run"
        }
        if c.range(of: #"gh pr checks\b.*--watch"#, options: .regularExpression) != nil { return "PR checks" }
        if c.range(of: #"kubectl\b.*\brollout status"#, options: .regularExpression) != nil { return "a rollout" }
        if c.range(of: #"kubectl\b.*\bwait\b"#, options: .regularExpression) != nil { return "Kubernetes" }
        if c.range(of: #"\b(until|while)\b[\s\S]*\bsleep\b"#, options: .regularExpression) != nil { return "a poll loop" }
        if let s = first(#"^\s*sleep\s+\d+"#), let n = Int(s.split(separator: " ").last ?? ""), n >= 20 { return "a \(n)s timer" }
        return nil
    }

    // MARK: Background work

    /// Re-reads what the agent has running in the background and stores it on
    /// the tile. Shell commands only count once a turn has ended (mid-turn the
    /// tool call in flight looks the same); background sub-agents always count.
    @discardableResult
    func refreshBackground(_ tileID: String, turnEnded: Bool? = nil) -> [String] {
        guard let t = store.findTile(tileID)?.tile else { return [] }
        let between = turnEnded ?? (t.state != .working && t.state != .waiting)
        var work: [String] = []
        if between, let pid = agentPID[tileID] { work = Processes.toolCommands(under: pid) }
        let kids = Set(backgroundSubagents.values)
        if let b = store.findTile(tileID)?.board {
            let mine = Set(b.links.filter { $0.from == tileID && $0.kind == .spawned }.map(\.to))
            work += b.tiles.filter { mine.contains($0.id) && kids.contains($0.id) && $0.state == .working }
                .map { $0.statusMessage ?? "Sub-agent" }
            // Waits started with wait_for: the agent is woken when they end.
            work += b.tiles.filter { mine.contains($0.id) && $0.waitLabel != nil && $0.state == .working }
                .map { "waiting on " + ($0.waitLabel ?? "") }
        }
        let value: [String]? = work.isEmpty ? nil : work
        if t.background != value {
            store.updateTile(tileID) { $0.background = value }
            reconcileIfCurrent(tileID)
            model?.objectWillChange.send()
        }
        return work
    }

    /// Background work ran out between turns: the agent normally wakes up to
    /// read the results. If it doesn't, the turn it already finished stands.
    private func noteBackgroundEnded(_ tileID: String) {
        guard let t = store.findTile(tileID)?.tile, t.kind == .agent, t.state == .idle, (t.background ?? []).isEmpty else { return }
        backgroundEndedAt[tileID] = Date()
    }

    private func endBackground(of tileID: String) {
        for (aid, k) in backgroundSubagents where subagentParent(k) == tileID {
            backgroundSubagents[aid] = nil
            if store.findTile(k)?.tile.state == .working { setState(k, .done) }
        }
        backgroundEndedAt[tileID] = nil
        if store.findTile(tileID)?.tile.background != nil {
            store.updateTile(tileID) { $0.background = nil }
            reconcileIfCurrent(tileID)
        }
    }

    private func subagentParent(_ id: String) -> String? {
        store.findTile(id)?.board.links.first { $0.to == id && $0.kind == .spawned }?.from
    }

    private func finishSubagent(parent: String, toolUseID: String?) {
        guard let (b, _) = store.findTile(parent) else { return }
        let kids = b.links.filter { $0.from == parent && $0.kind == .spawned }.map(\.to)
        if let k = b.tiles.first(where: { kids.contains($0.id) && $0.kind == .subagent && ($0.sessionID == toolUseID || toolUseID == nil) && $0.state == .working }) {
            setState(k.id, .done)
        }
    }

    private func clearFinishedSubagents(of parent: String) {
        guard let (b, _) = store.findTile(parent) else { return }
        let kids = Set(b.links.filter { $0.from == parent && $0.kind == .spawned }.map(\.to))
        let done = b.tiles.filter { kids.contains($0.id) && $0.kind == .subagent && $0.state != .working }.map(\.id)
        guard !done.isEmpty else { return }
        store.update(b.id) { bb in
            bb.tiles.removeAll { done.contains($0.id) }
            bb.links.removeAll { done.contains($0.to) }
        }
        if b.id == board.id { reconcile() }
    }

    /// Stacks sub-agent chips in a column to the right of their parent.
    func layoutSubagents() {
        for b in store.boards {
            var updates: [String: CGRect] = [:]
            for p in b.tiles where p.kind != .subagent {
                let kids = b.links.filter { $0.from == p.id && $0.kind == .spawned }.compactMap { b.tile($0.to) }.filter { $0.kind == .subagent }
                for (i, k) in kids.enumerated() {
                    let size = Self.defaultSize(.subagent)
                    updates[k.id] = CGRect(x: p.frame.maxX + 66, y: p.frame.minY + CGFloat(i) * (size.height + 22), width: size.width, height: size.height)
                }
            }
            if !updates.isEmpty {
                store.update(b.id) { bb in for i in bb.tiles.indices { if let f = updates[bb.tiles[i].id] { bb.tiles[i].frame = f } } }
            }
        }
    }

    // MARK: Terminal signals (fallback when hooks aren't present)

    func terminalSignal(_ id: String, _ signal: TerminalSession.Signal) {
        let hooked = hookedTiles.contains(id)
        switch signal {
        case .title(let title):
            // Claude Code puts a spinner glyph before the task summary.
            // Drop any leading spinner/status glyphs (they change every frame).
            let cleaned = String(title.drop { !$0.isLetter && !$0.isNumber }).trimmingCharacters(in: .whitespaces)
            // The spinner changes many times a second; the words rarely do.
            guard store.findTile(id)?.tile.terminalTitle != cleaned else { return }
            store.updateTile(id) { $0.terminalTitle = cleaned }
            if let (_, t) = store.findTile(id), t.kind == .agent, t.name == nil, !cleaned.isEmpty,
               !["claude", "Claude Code", "zsh", "bash"].contains(cleaned) {
                store.updateTile(id) { $0.autoName = cleaned }
            }
            reconcileIfCurrent(id)
        case .pwd(let p):
            store.updateTile(id) { $0.cwd = p }
            refreshGit(id)
        case .notification(_, let body):
            // With hooks, Claude Code's own events are authoritative.
            if hooked { return }
            if body.localizedCaseInsensitiveContains("waiting for your input") {
                if store.findTile(id)?.tile.state != .waiting { setState(id, focusedTileID == id ? .idle : .done) }
                return
            }
            setState(id, .waiting, message: body.isEmpty ? nil : body)
        case .bell:
            if !hooked, let t = store.findTile(id)?.tile, t.kind == .agent, focusedTileID != id { setState(id, .waiting) }
        case .progress(let s):
            guard !hooked else { return }
            if s == GHOSTTY_PROGRESS_STATE_REMOVE {
                if store.findTile(id)?.tile.state == .working { setState(id, focusedTileID == id ? .idle : .done) }
            } else if s == GHOSTTY_PROGRESS_STATE_ERROR {
                setState(id, .error)
            } else {
                setState(id, .working)
            }
        case .commandFinished(let code):
            if !hooked, code > 0, let t = store.findTile(id)?.tile, t.kind == .logs, t.watchCommand == nil { setState(id, .error, message: "exit \(code)") }
        case .exited:
            sessionEnded(id)
        case .focused:
            focus(tileID: id, makeFirstResponder: false)
        }
    }

    /// The terminal's attach client exited. Close the tile only if the
    /// session itself ended (the user typed `exit`); if the session was lost
    /// (daemon gone), keep the tile so it can be restarted.
    private func sessionEnded(_ id: String) {
        guard let t = store.findTile(id)?.tile, let sid = t.sessionID else { closeTile(id, by: .auto); return }
        let info = try? UnixSocket.roundTrip(PitwallPaths.daemonSocket.path, DaemonRequest(op: .info, id: sid), as: DaemonResponse.self)
        if let s = info?.session, !s.alive {
            closeTile(id, by: .auto)
        } else if let s = info?.session, s.alive {
            return // detached by another client; nothing to do
        } else {
            setState(id, .error, message: "Session lost. Right-click → Restart session.")
        }
    }

    /// Recreates a tile's terminal (a fresh session if the old one is gone).
    func restartSession(_ id: String) {
        guard let v = tileViews[id] else {
            // Not on screen: start the (new) session without a terminal.
            sessions[id] = nil
            setState(id, .idle, message: nil)
            if let (b, t) = store.findTile(id), t.isTerminalBacked, !Windows.shared.isShown(b.id) {
                notRunning.remove(id)
                Sessions.startHeadless(t, boardID: b.id)
            }
            return
        }
        v.content.willClose()
        v.removeFromSuperview()
        tileViews[id] = nil
        sessions[id] = nil
        setState(id, .idle, message: nil)
        reconcile()
    }

    func reconcileIfVisible(_ id: String) { reconcileIfCurrent(id) }

    // MARK: Permission requests

    func permissionRequested(_ tileID: String, _ p: ApprovalCenter.Pending) {
        Timelines.shared.add(tileID, .permission, p.summary)
        setState(tileID, .waiting, message: "Wants to run: " + p.summary)
    }

    func permissionResolved(_ tileID: String, _ p: ApprovalCenter.Pending, _ d: ApprovalCenter.Decision?) {
        if let d { WorkflowInsights.shared.approval(start: p.createdAt, denied: d == .deny) }
        switch d {
        case .allow?, .allowAlways?:
            Timelines.shared.add(tileID, .approved, (d == .allowAlways ? "Always allowed: " : "Allowed: ") + p.summary)
            setState(tileID, .working, message: p.summary)
        case .deny?:
            Timelines.shared.add(tileID, .denied, "Denied: " + p.summary)
            setState(tileID, .working, message: "Denied " + p.summary)
        case nil:
            break
        }
        for m in Windows.shared.models { m.toasts.removeAll { $0.tileID == tileID } }
    }

    private func reconcileIfCurrent(_ id: String) {
        if board.tile(id) != nil { setNeedsReconcile() }
    }

    private var reconcileQueued = false
    /// One reconcile at the end of this runloop turn, however many hooks,
    /// titles and state changes asked for one. Each pass lays out every tile.
    func setNeedsReconcile() {
        guard !reconcileQueued else { return }
        reconcileQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.reconcileQueued else { return }
            self.reconcileQueued = false
            self.reconcile()
        }
    }

    // MARK: Polling: git + foreground process

    /// Agent CLIs by process name. Claude Code's native build runs as its
    /// version number (e.g. "2.1.325").
    static func isAgentProcess(_ name: String) -> Bool {
        if ["claude", "codex", "gemini", "aider", "opencode", "amp"].contains(name) { return true }
        return name.range(of: "^\\d+\\.\\d+\\.\\d+$", options: .regularExpression) != nil
    }

    private func poll() {
        // Every window keeps its own board's git and layout fresh; the
        // app-wide work (sessions, screens, runs) is done by one of them.
        guard Windows.shared.all.isEmpty || Windows.shared.hub === self else {
            for t in board.tiles where t.isTerminalBacked || t.kind == .diff { refreshGit(t.id) }
            layoutSubagents()
            reconcile()
            return
        }
        let pollStart = CACurrentMediaTime()
        defer { DevStats.pollMillis = (CACurrentMediaTime() - pollStart) * 1000 }
        pollRuns()
        // This waits on the main thread: a stalled daemon must not freeze the
        // app. No answer in time counts as "didn't hear back".
        let listed = Sessions.listResult(timeout: 1)
        let infos = listed ?? []
        DevStats.daemonSessions = infos.count
        var byID: [String: SessionInfo] = [:]
        for i in infos { byID[i.id] = i }
        // Only trust "not running" when the daemon actually answered.
        if listed != nil { updateNotRunning(byID) }
        for b in store.boards {
            for t in b.tiles where t.isTerminalBacked {
                guard let sid = t.sessionID, let info = byID[sid] else { continue }
                markLaunched(t)
                let fg = info.foregroundName ?? ""
                let isAgent = Self.isAgentProcess(fg)
                pollRemoteHost(t, info: info, isAgent: isAgent)
                if isAgent { agentSeen.insert(t.id) }
                agentPID[t.id] = isAgent ? info.foregroundPid : nil
                if t.kind == .agent {
                    let had = !(t.background ?? []).isEmpty
                    if !refreshBackground(t.id).isEmpty { backgroundEndedAt[t.id] = nil } else if had { noteBackgroundEnded(t.id) }
                    if let ended = backgroundEndedAt[t.id], Date().timeIntervalSince(ended) > 10 {
                        backgroundEndedAt[t.id] = nil
                        if store.findTile(t.id)?.tile.state == .idle {
                            setState(t.id, focusedTileID == t.id && NSApp.isActive ? .idle : .done, message: store.findTile(t.id)?.tile.statusMessage)
                        }
                    }
                }
                // A Remote Control host runs claude too, but it's a terminal, not an agent.
                if isAgent && t.kind == .terminal && store.findTile(t.id)?.tile.rcSpawn == nil {
                    store.updateTile(t.id) {
                        $0.kind = .agent
                        $0.agentKind = fg.first?.isNumber == true ? .claude : AgentKind(rawValue: fg)
                        if $0.autoName == nil { $0.autoName = fg.first?.isNumber == true ? "Claude" : fg.capitalized }
                    }
                }
                if let cwd = info.foregroundCwd, cwd != t.cwd { store.updateTile(t.id) { $0.cwd = cwd } }
                // The agent quit back to the shell: it is no longer working.
                let shells: Set<String> = ["zsh", "bash", "fish", "sh", "nu", "login"]
                // Only once we've seen it running: right after launch the shell
                // is still in front while the agent starts up.
                if t.kind == .agent, shells.contains(fg), agentSeen.contains(t.id), t.state == .working || t.state == .waiting {
                    agentSeen.remove(t.id)
                    endBackground(of: t.id)
                    setState(t.id, .idle, message: "Agent exited")
                }
            }
        }
        for t in board.tiles where t.isTerminalBacked || t.kind == .diff { refreshGit(t.id) }
        scanScreens(byID: byID)
        layoutSubagents()
        reconcile()
    }

    /// Terminal tiles on hidden boards whose session isn't alive. Portal ends
    /// among them (Pitwall or the Mac restarted) are marked, not restarted:
    /// starting them unseen would re-run their task.
    private func updateNotRunning(_ byID: [String: SessionInfo]) {
        var nr = Set<String>()
        for b in store.boards where b.id != board.id && !Windows.shared.isShown(b.id) {
            for t in b.tiles where t.isTerminalBacked && tileViews[t.id] == nil && !submitsInFlight.contains(t.id) {
                if let sid = t.sessionID, byID[sid]?.alive == true { continue }
                nr.insert(t.id)
            }
        }
        notRunning = nr
        markedNotRunning.formIntersection(nr)
        for id in nr where !markedNotRunning.contains(id) && !store.portals(of: id).isEmpty {
            markedNotRunning.insert(id)
            guard let t = store.findTile(id)?.tile, !(t.statusMessage?.hasPrefix("Starts when you open") ?? false) else { continue }
            store.updateTile(id) { $0.state = .idle; $0.statusMessage = "Not running (Pitwall restarted). Open its workspace to restart it." }
            model?.objectWillChange.send()
        }
    }

    // MARK: Screen scanning: blocking prompts + image paths

    /// Prompts that block on the user, recognized from the end of the output.
    /// These appear before (or without) hooks, e.g. Claude's folder-trust check.
    static let blockingPrompts: [(pattern: String, message: String)] = [
        ("trust this folder|trust the files in this folder|trust the contents of this (directory|folder)|trust this (directory|project)|Quick safety check", "Asking you to trust this folder"),
        ("Do you want to proceed\\?|Do you want to make this edit|Do you want to create|Do you want to allow", "Waiting for your permission"),
        ("Allow command\\?|Approve this command|\\[y/N\\]|\\(y/n\\)", "Waiting for your approval"),
    ]
    private var screenWaiting: Set<String> { get { CanvasShared.s.screenWaiting } set { CanvasShared.s.screenWaiting = newValue } }
    /// Watch tiles: the failure line currently shown (so it isn't re-reported).
    var watchFailingLine: [String: String] { get { CanvasShared.s.watchFailingLine } set { CanvasShared.s.watchFailingLine = newValue } }
    /// PR tiles: comment ids already seen.
    var prSeenComments: [String: Set<String>] { get { CanvasShared.s.prSeenComments } set { CanvasShared.s.prSeenComments = newValue } }
    /// Dev servers: recent automatic restarts (for crash-loop backoff).
    var serverRestarts: [String: [Date]] { get { CanvasShared.s.serverRestarts } set { CanvasShared.s.serverRestarts = newValue } }
    /// Where the next new tile goes (set by "New agent here" and the canvas menu).
    /// Agent tiles whose agent process we've seen in the foreground.
    var agentSeen: Set<String> { get { CanvasShared.s.agentSeen } set { CanvasShared.s.agentSeen = newValue } }
    /// Agent tiles → the agent CLI's process (group leader), from the last poll.
    var agentPID: [String: pid_t] { get { CanvasShared.s.agentPID } set { CanvasShared.s.agentPID = newValue } }
    /// Background sub-agents: Task tool_use_ids launched with run_in_background,
    /// and Claude's agent ids → their sub-agent tile (SubagentStop finishes them).
    var backgroundToolUses: Set<String> { get { CanvasShared.s.backgroundToolUses } set { CanvasShared.s.backgroundToolUses = newValue } }
    var backgroundSubagents: [String: String] { get { CanvasShared.s.backgroundSubagents } set { CanvasShared.s.backgroundSubagents = newValue } }
    /// Agents whose background work ended without the agent picking up again yet.
    var backgroundEndedAt: [String: Date] { get { CanvasShared.s.backgroundEndedAt } set { CanvasShared.s.backgroundEndedAt = newValue } }
    /// Agents with a queued message that couldn't be typed in yet: delivered
    /// as soon as their terminal is on screen again.
    var pendingDelivery: Set<String> { get { CanvasShared.s.pendingDelivery } set { CanvasShared.s.pendingDelivery = newValue } }
    /// Run tiles: last poll, and polls in flight.
    var runPolledAt: [String: Date] { get { CanvasShared.s.runPolledAt } set { CanvasShared.s.runPolledAt = newValue } }
    var runLoading: Set<String> { get { CanvasShared.s.runLoading } set { CanvasShared.s.runLoading = newValue } }
    /// Run waits re-armed after a finished attempt: that attempt, and when.
    /// Until GitHub reports the rerun, its stale result isn't the answer.
    var runRearmed: [String: (attempt: Int, at: Date)] { get { CanvasShared.s.runRearmed } set { CanvasShared.s.runRearmed = newValue } }
    /// Remote Control sessions whose tile was closed.
    var dismissedRemote: Set<String> { get { CanvasShared.s.dismissedRemote } set { CanvasShared.s.dismissedRemote = newValue } }
    /// Foreground pids already checked for `claude rc`, per tile.
    var rcCheckedPID: [String: Int32] { get { CanvasShared.s.rcCheckedPID } set { CanvasShared.s.rcCheckedPID = newValue } }
    /// Hosts being restarted under Pitwall's settings.
    var rcRestart: [String: RemoteRestart] { get { CanvasShared.s.rcRestart } set { CanvasShared.s.rcRestart = newValue } }
    /// Agent → watch tile whose failure it was sent; rerun the watch when it finishes.
    var fixRequests: [String: String] { get { CanvasShared.s.fixRequests } set { CanvasShared.s.fixRequests = newValue } }
    var pendingPlacement: (point: CGPoint?, frameID: String?, expires: Date)?
    private var scanInFlight: Set<String> { get { CanvasShared.s.scanInFlight } set { CanvasShared.s.scanInFlight = newValue } }

    static let imagePattern = try! NSRegularExpression(
        pattern: "(?:~|/)[^\\s'\"`<>|()\\[\\]]+?\\.(?:png|jpe?g|gif|webp|heic|tiff?)\\b", options: [.caseInsensitive])

    private func scanScreens(byID: [String: SessionInfo]) {
        for b in store.boards {
            for t in b.tiles where t.isTerminalBacked {
                guard let sid = t.sessionID, byID[sid]?.alive == true, !scanInFlight.contains(t.id) else { continue }
                let isWatch = t.kind == .logs
                let watchPrompts = Prefs.shared.detectPrompts && t.kind == .agent && (t.state == .working || screenWaiting.contains(t.id))
                let collectImages = Prefs.shared.imageGallery
                scanInFlight.insert(t.id)
                let id = t.id
                let known = Set(t.images ?? [])
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let raw = Sessions.scrollback(sid, bytes: 48_000) ?? ""
                    let text = Sessions.plain(raw)
                    // Prompts: only the last screenful matters.
                    var prompt: String?
                    if watchPrompts {
                        let tail = String(text.suffix(2500))
                        prompt = Self.blockingPrompts.first { tail.range(of: $0.pattern, options: [.regularExpression, .caseInsensitive]) != nil }?.message
                    }
                    // Images: existing files mentioned anywhere in recent output.
                    var found: [String] = []
                    let ns = text as NSString
                    for m in (collectImages ? Self.imagePattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) : []) {
                        var path = ns.substring(with: m.range)
                        path = (path as NSString).expandingTildeInPath
                        if !known.contains(path), !found.contains(path), FileManager.default.fileExists(atPath: path) { found.append(path) }
                    }
                    let watchTail = isWatch ? String(text.suffix(4000)) : nil
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.scanInFlight.remove(id)
                        if let watchTail { self.watchScan(id, tail: watchTail) }
                        guard let cur = self.store.findTile(id)?.tile else { return }
                        if let prompt, cur.state != .waiting {
                            self.screenWaiting.insert(id)
                            self.setState(id, .waiting, message: prompt)
                        } else if prompt == nil, self.screenWaiting.contains(id), cur.state == .waiting {
                            self.screenWaiting.remove(id)
                            self.setState(id, .working, message: nil)
                        }
                        if !found.isEmpty {
                            self.store.updateTile(id) { t in t.images = Array(((t.images ?? []) + found).suffix(40)) }
                            self.reconcileIfCurrent(id)
                        }
                    }
                }
            }
        }
    }

    /// Opens an image from a tile's gallery as a linked image tile.
    func openImage(_ path: String, from tileID: String) {
        guard let src = board.tile(tileID) else { open(target: path); return }
        let near = CGPoint(x: src.frame.maxX + 44, y: src.frame.minY)
        if let id = open(target: path, at: freeSpot(size: Self.defaultSize(.image), near: near)) {
            addLink(from: tileID, to: id, kind: .spawned)
        }
    }

    private var gitInFlight = Set<String>()

    func refreshGit(_ id: String) {
        guard let (_, t) = store.findTile(id), let dir = t.worktree ?? t.cwd, !gitInFlight.contains(id) else { return }
        gitInFlight.insert(id)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let branch = Git.branch(dir)
            let stat = branch == nil ? nil : Git.diffStat(dir)
            let linked = branch == nil ? nil : Git.linkedWorktree(dir)
            DispatchQueue.main.async {
                guard let self else { return }
                self.gitInFlight.remove(id)
                guard let cur = self.store.findTile(id)?.tile else { return }
                if cur.branch != branch || cur.diffAdded != stat?.0 || cur.diffRemoved != stat?.1 || cur.detectedWorktree != linked {
                    self.store.updateTile(id) { $0.branch = branch; $0.diffAdded = stat?.0; $0.diffRemoved = stat?.1; $0.detectedWorktree = linked }
                    self.reconcileIfCurrent(id)
                }
            }
        }
    }

    // MARK: PRs

    private func openPR(diffTile id: String) {
        guard let t = board.tile(id), let repo = t.target else { return }
        let cmd = "git push -u origin HEAD && gh pr create --fill"
        let term = newTerminal(cwd: repo, command: cmd, name: "Open PR")
        addLink(from: id, to: term, kind: .spawned)
        // Follow the PR once it exists; the tile retries until gh finds it.
        if let pr = newPR(repo: repo, from: id), let agent = linkedTiles(of: id).first(where: { $0.1.kind == .agent })?.1.id {
            addLink(from: pr, to: agent)
        }
    }
}

/// Which CLI agent to start from the dispatch bar.
enum AgentKind: String, Codable, CaseIterable, Identifiable {
    case claude, codex, shell
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .shell: return "Shell command"
        }
    }
    /// The command line that starts this agent. Images (pasted into the
    /// dispatch bar) go to Codex as `--image`, and to Claude Code as paths
    /// in the prompt plus `--add-dir` so it can read them without asking.
    func command(task: String, images: [URL] = [], model: String? = nil, effort: String? = nil) -> String? {
        switch self {
        case .claude: return ClaudeIntegration.command(task: task, images: images, model: model, effort: effort)
        case .codex:
            var cmd = CodexEngine.terminalCommand
            if let model, !model.isEmpty { cmd += " -m " + shellQuote(model) }
            if let effort, !effort.isEmpty { cmd += " -c " + shellQuote("model_reasoning_effort=" + effort) }
            for i in images { cmd += " --image " + shellQuote(i.path) }
            if !task.isEmpty { cmd += (images.isEmpty ? " " : " -- ") + shellQuote(task) }
            return cmd
        case .shell: return task.isEmpty ? nil : task
        }
    }

    /// What the daemon runs if it has no session for this tile. Every way of
    /// starting a session (on screen or headless) must go through this.
    static func launchCommand(for t: Tile) -> String? {
        t.awaitingLaunch == true ? t.command : relaunchCommand(for: t)
    }

    /// What to run when a tile that already started needs a new session.
    /// Agents pick their conversation back up and never get the first prompt
    /// again; anything else that isn't resumable comes back as a shell.
    static func relaunchCommand(for t: Tile) -> String? {
        guard t.kind == .agent else { return t.command }
        let program = t.command?.split(separator: " ").first
        if t.claudeSession != nil || program == "claude" {
            return ClaudeIntegration.resumeCommand(launchedWith: t.command, session: t.claudeSession, transcript: t.claudeTranscript)
        }
        return program == "codex" ? CodexEngine.terminalCommand + " resume" : nil
    }
}

/// Which optional agent CLIs the user's shell can actually run, so pickers
/// don't offer one that would just fail with "command not found". Agents
/// start in a login shell, so that's where we look (Codex usually lives under
/// an npm or Homebrew prefix the app's own PATH doesn't have). Until the first
/// check answers, everything counts as installed.
final class AgentAvailability: ObservableObject {
    static let shared = AgentAvailability()
    @Published private(set) var missing: Set<AgentKind> = []
    private var lastCheck: Date?
    private var checking = false

    private init() {
        refresh()
        // Pick up a CLI installed while Pitwall is running.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    func isInstalled(_ kind: AgentKind) -> Bool { !missing.contains(kind) }

    func refresh() {
        if checking { return }
        if let last = lastCheck, Date().timeIntervalSince(last) < 60 { return }
        checking = true
        lastCheck = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = Self.lookup("codex")
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false
                guard let found else { return }   // couldn't tell: keep what we had
                var m = self.missing
                if found { m.remove(.codex) } else { m.insert(.codex) }
                if m != self.missing { self.missing = m }
            }
        }
    }

    /// true/false if the login shell answered, nil if it didn't in time.
    private static func lookup(_ name: String) -> Bool? {
        let env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        // Interactive too: nvm and friends often only set PATH in the rc file.
        p.arguments = ["-l", "-i", "-c", "printf '\\n__PW__%s\\n' \"$(command -v \(name))\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(8)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix("__PW__") }) else { return nil }
        return !line.dropFirst("__PW__".count).trimmingCharacters(in: .whitespaces).isEmpty
    }
}

/// Per-terminal delegate translating Ghostty callbacks into controller signals.
final class TerminalSession: TerminalSurfaceDelegate {
    enum Signal {
        case title(String), pwd(String), notification(String, String), bell
        case progress(ghostty_action_progress_report_state_e)
        case commandFinished(Int), exited, focused
    }
    let tileID: String
    weak var controller: CanvasController?

    init(tileID: String, controller: CanvasController) {
        self.tileID = tileID
        self.controller = controller
    }

    func surface(_ view: TerminalSurfaceView, titleChanged title: String) { controller?.terminalSignal(tileID, .title(title)) }
    func surface(_ view: TerminalSurfaceView, pwdChanged pwd: String) { controller?.terminalSignal(tileID, .pwd(pwd)) }
    func surface(_ view: TerminalSurfaceView, notification title: String, body: String) { controller?.terminalSignal(tileID, .notification(title, body)) }
    func surfaceDidRingBell(_ view: TerminalSurfaceView) { controller?.terminalSignal(tileID, .bell) }
    func surface(_ view: TerminalSurfaceView, progress: ghostty_action_progress_report_state_e, percent: Int) { controller?.terminalSignal(tileID, .progress(progress)) }
    func surface(_ view: TerminalSurfaceView, commandFinished exitCode: Int, duration: UInt64) { controller?.terminalSignal(tileID, .commandFinished(exitCode)) }
    func surface(_ view: TerminalSurfaceView, childExited exitCode: Int) { controller?.terminalSignal(tileID, .exited) }
    func surface(_ view: TerminalSurfaceView, openURL url: String) {
        if url.contains("localhost") || url.contains("127.0.0.1") { controller?.open(target: url) }
        else if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }
    func surfaceDidRequestClose(_ view: TerminalSurfaceView, processAlive: Bool) { controller?.terminalSignal(tileID, .exited) }
    func surfaceDidFocus(_ view: TerminalSurfaceView) { controller?.terminalSignal(tileID, .focused) }
}

/// NSMenuItem with a closure.
final class MenuAction: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, key: String = "", _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// Agent and tile bookkeeping that belongs to the app, not to a window: every
/// window's controller reads and writes the same state, so a hook or a poll
/// handled by one window is seen by all of them.
final class CanvasShared {
    static let s = CanvasShared()
    var hookedTiles: Set<String> = []
    var submitsInFlight: Set<String> = []
    var notRunning: Set<String> = []
    var markedNotRunning: Set<String> = []
    var portalLog: [String: [Date]] = [:]
    var pendingCollapse: [String: Date] = [:]
    var portalSeen: [String: Date] = [:]
    var handoffLog: [String: [Date]] = [:]
    var screenWaiting: Set<String> = []
    var watchFailingLine: [String: String] = [:]
    var prSeenComments: [String: Set<String>] = [:]
    var serverRestarts: [String: [Date]] = [:]
    var agentSeen: Set<String> = []
    var agentPID: [String: pid_t] = [:]
    var backgroundToolUses: Set<String> = []
    var backgroundSubagents: [String: String] = [:]
    var backgroundEndedAt: [String: Date] = [:]
    var pendingDelivery: Set<String> = []
    var runPolledAt: [String: Date] = [:]
    var runLoading: Set<String> = []
    var runRearmed: [String: (attempt: Int, at: Date)] = [:]
    var dismissedRemote: Set<String> = []
    var rcCheckedPID: [String: Int32] = [:]
    var rcRestart: [String: RemoteRestart] = [:]
    var fixRequests: [String: String] = [:]
    var scanInFlight: Set<String> = []
}
