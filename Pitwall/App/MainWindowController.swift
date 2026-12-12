import AppKit
import SwiftUI
import Combine

/// A Pitwall window (or tab) showing one workspace: canvas underneath,
/// glass overlays on top. See `Windows` for the set of them.
final class MainWindowController: NSWindowController, NSWindowDelegate {
    let model = AppModel()
    let canvas = CanvasView(frame: .zero)
    private(set) var controller: CanvasController!
    private var picker: NSHostingView<PickerView>?
    private var sidebarHost: NSView!
    private var toolbarHost: NSView?
    private var inboxHost: NSView?
    private var inboxMonitor: Any?
    private var searchHost: NSView?
    private var scrollMonitor: Any?
    private var pasteMonitor: Any?
    private var scrollLatch = ScrollLatch<NSView>()
    private var trailingHost: NSView?
    private var dispatchHost: NSView?
    private var devHost: NSView?
    private var harnessHost: NSView?
    private var modeBarHost: NSView?
    private var shownMode: WorkspaceMode?
    let devStats = DevStats()
    private var dispatchCenter: NSLayoutConstraint!
    private var bag = Set<AnyCancellable>()
    /// Constraints that move down by the tab bar's height when it shows.
    private var tabTop: [(c: NSLayoutConstraint, base: CGFloat)] = []
    /// Space between the tab bar and the mode switch's row.
    static let tabClearance: CGFloat = 20
    private var layoutObservers: [NSKeyValueObservation] = []
    /// The title bar's height without a tab bar (any window that measured it).
    private static var plainTitlebar: CGFloat?

    init(boardID: String, restoreFrame: NSRect? = nil) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Pitwall"
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 760, height: 520)
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "Pitwall"
        // Restore the saved frame if there is one and it's still on a screen;
        // otherwise center. (AppKit nudges a (0,0) window up past the Dock, so
        // checking for a zero origin never caught the first launch.) Only the
        // first window autosaves; others come back from `Windows.restore`.
        let first = Windows.shared.all.isEmpty
        let autosave = UserDefaults.pitwall === UserDefaults.standard && first
        if let f = restoreFrame, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(f) }) {
            window.setFrame(f, display: false)
        } else {
            let restored = autosave && window.setFrameUsingName("PitwallMain")
                && NSScreen.screens.contains { $0.visibleFrame.intersects(window.frame) }
            if !restored { window.center() }
        }
        if autosave { window.setFrameAutosaveName("PitwallMain") }
        super.init(window: window)
        window.delegate = self

        model.boardID = boardID
        controller = CanvasController(canvas: canvas, boardID: boardID)
        controller.model = model
        model.controller = controller
        Windows.shared.register(self)
        updateTitle()
        // The tab bar shows with two or more tabs: chrome moves below it.
        layoutObservers = [
            window.observe(\.contentLayoutRect) { [weak self] _, _ in DispatchQueue.main.async { self?.updateTabInset() } },
            window.observe(\.tabGroup?.isTabBarVisible) { [weak self] _, _ in DispatchQueue.main.async { self?.updateTabInset() } },
        ]
        buildViews()
        controller.reconcile()
        model.refreshAttention()

        model.onPickerChange = { [weak self] in self?.updatePicker() }
        Prefs.shared.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.canvas.grid.needsDisplay = true
                self.controller.layoutAll(live: false)
                self.controller.reconcile()
                self.controller.refreshTileChrome()
            }
        }.store(in: &bag)
        devStats.controller = controller
        Prefs.shared.$devMode.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] on in
            self?.setDevMode(on)
        }.store(in: &bag)
        // "New agent": give the dispatch bar real keyboard focus.
        model.$dispatchFocusToken.dropFirst().sink { [weak self] _ in
            guard let self, let host = self.dispatchHost else { return }
            if self.controller.fullScreenTileID != nil { self.controller.exitFullScreen() }
            self.window?.makeKeyAndOrderFront(nil)
            self.window?.makeFirstResponder(host)
            DispatchQueue.main.async { self.model.dispatchFocused = true }
        }.store(in: &bag)
        model.$inboxOpen.sink { [weak self] open in
            guard let self, let h = self.inboxHost else { return }
            h.isHidden = !open
            if open {
                self.model.inboxSelection = nil
                self.inboxMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                    guard let self, self.model.inboxOpen, e.window === self.window else { return e }
                    return InboxView.handleKey(e, model: self.model) ? nil : e
                }
            } else if let m = self.inboxMonitor {
                NSEvent.removeMonitor(m)
                self.inboxMonitor = nil
            }
        }.store(in: &bag)
        model.search.controller = controller
        NotificationCenter.default.publisher(for: HarnessSession.needsYou)
            .compactMap { $0.object as? HarnessSession }
            // Told once: in the window showing that workspace, else the frontmost.
            .filter { [weak self] s in Windows.shared.model(forBoard: s.boardID) === self?.model }
            .sink { [weak self] s in self?.model.chatNeedsYou(s) }
            .store(in: &bag)
        DispatchQueue.main.async { HarnessSessions.shared.connectActive() }
        // Harness or Code, per workspace.
        Store.shared.$boards.combineLatest(model.$boardID)
            .map { boards, id in boards.first { $0.id == id }?.currentMode ?? .code }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in self?.showMode(mode) }
            .store(in: &bag)
        // The tab's title is its workspace's name, with a dot when it needs you.
        Store.shared.$boards.combineLatest(model.$boardID)
            .map { boards, id -> String in
                let b = boards.first { $0.id == id }
                let waiting = (b?.tiles.contains { $0.state == .waiting } ?? false)
                    || (b?.harness?.sessions.contains { $0.needsYou == true || $0.state == .waiting } ?? false)
                return (b?.name ?? "Pitwall") + (waiting ? "\u{1}" : "")
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] key in self?.updateTitle(needsYou: key.hasSuffix("\u{1}")) }
            .store(in: &bag)
        // ⌘V with an image while typing in the dispatch bar attaches it.
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.window,
                  e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  e.charactersIgnoringModifiers == "v",
                  let host = self.dispatchHost,
                  let editor = self.window?.firstResponder as? NSView, editor.isDescendant(of: host) else { return e }
            return self.model.pasteImagesIntoDispatch() ? nil : e
        }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, e.window === self.window else { return e }
            return self.routeScroll(e)
        }
        model.$searchOpen.dropFirst().sink { [weak self] open in
            guard let self, let content = self.window?.contentView else { return }
            self.searchHost?.removeFromSuperview()
            self.searchHost = nil
            guard open else {
                if let id = self.controller.focusedTileID { self.controller.focus(tileID: id, makeFirstResponder: true) }
                return
            }
            if self.controller.fullScreenTileID != nil { self.controller.exitFullScreen() }
            let h = self.host(SearchPanel(model: self.model, search: self.model.search))
            content.addSubview(h)
            NSLayoutConstraint.activate([
                h.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                h.topAnchor.constraint(equalTo: content.topAnchor, constant: 90),
            ])
            self.searchHost = h
            self.window?.makeKeyAndOrderFront(nil)
            self.window?.makeFirstResponder(h)
        }.store(in: &bag)
        model.$fullScreen.dropFirst().sink { [weak self] full in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                for v in [self.toolbarHost, self.trailingHost, self.dispatchHost, self.modeBarHost] { v?.animator().alphaValue = full ? 0 : 1 }
            }
            for v in [self.toolbarHost, self.trailingHost, self.dispatchHost, self.modeBarHost] { v?.isHidden = false }
            if full { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                if self.model.fullScreen { [self.toolbarHost, self.trailingHost, self.dispatchHost, self.modeBarHost].forEach { $0?.isHidden = true } }
            } }
        }.store(in: &bag)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildViews() {
        guard let content = window?.contentView else { return }
        canvas.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(canvas)

        let sidebar = host(SidebarView(model: model))
        let toolbar = host(ToolbarPill(model: model))
        let trailing = host(TrailingControls(model: model, zoomLevel: model.zoomLevel))
        let dispatch = host(DispatchBar(model: model, draft: model.draft))
        let toasts = host(ToastStack(model: model))
        let inbox = host(InboxView(model: model))
        inboxHost = inbox
        inbox.isHidden = true
        sidebarHost = sidebar
        toolbarHost = toolbar
        trailingHost = trailing
        dispatchHost = dispatch
        let modeBar = host(ModeBar(model: model))
        modeBarHost = modeBar
        [sidebar, toolbar, trailing, dispatch, toasts, inbox, modeBar].forEach(content.addSubview)

        dispatchCenter = dispatch.centerXAnchor.constraint(equalTo: canvas.centerXAnchor, constant: 128).withPriority(.defaultHigh)
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: content.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            // Flush to the window's edges, like Harness mode's sidebar.
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            toolbar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 20).withPriority(.defaultHigh),
            toolbar.leadingAnchor.constraint(greaterThanOrEqualTo: modeBar.trailingAnchor, constant: 16),

            // Level with the traffic lights, just past them.
            modeBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 80),
            modeBar.centerYAnchor.constraint(equalTo: content.topAnchor, constant: 31).tracksTabBar(in: &tabTop),
            toolbar.topAnchor.constraint(equalTo: content.topAnchor, constant: 32).tracksTabBar(in: &tabTop),

            trailing.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            trailing.topAnchor.constraint(equalTo: content.topAnchor, constant: 32).tracksTabBar(in: &tabTop),

            inbox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            inbox.topAnchor.constraint(equalTo: trailing.bottomAnchor, constant: 12),
            toasts.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            toasts.topAnchor.constraint(equalTo: trailing.bottomAnchor, constant: 14),

            dispatch.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            dispatchCenter,
            dispatch.leadingAnchor.constraint(greaterThanOrEqualTo: sidebar.trailingAnchor, constant: 16).withPriority(.defaultHigh),
            dispatch.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 16),
        ])
    }

    private func showMode(_ mode: WorkspaceMode) {
        guard let content = window?.contentView else { return }
        let harness = mode == .harness
        if harness, harnessHost == nil {
            let h = NSHostingView(rootView: HarnessView(model: model))
            h.translatesAutoresizingMaskIntoConstraints = false
            // The window sizes Harness, never the other way round: by default the
            // host reports the chat's full height as its own and the window grows to fit.
            if #available(macOS 13.0, *) { h.sizingOptions = [] }
            content.addSubview(h, positioned: .above, relativeTo: canvas)
            NSLayoutConstraint.activate([
                h.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                h.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                h.topAnchor.constraint(equalTo: content.topAnchor),  // pads itself under a tab bar
                h.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
            harnessHost = h
            applyTabInset()
        }
        // Crossfade: the incoming mode fades in over the outgoing one, which
        // hides when it's covered. The first show (launch) doesn't animate.
        let codeViews = [canvas, sidebarHost, toolbarHost, trailingHost, dispatchHost] as [NSView?]
        let animate = shownMode != nil && shownMode != mode && Prefs.shared.motion
        shownMode = mode
        let hideCode = { for v in codeViews { v?.isHidden = true } }
        let showCode = { for v in codeViews { v?.isHidden = false } }
        if !animate {
            harnessHost?.isHidden = !harness
            harnessHost?.alphaValue = 1
            if harness { hideCode() } else { showCode() }
        } else if harness, let h = harnessHost {
            // Harness comes in over the wall from 96%; the wall eases forward and fades.
            h.isHidden = false
            h.alphaValue = 1
            Self.modeMotion(h, scale: (0.96, 1), opacity: (0, 1))
            Self.modeMotion(canvas, scale: (1, 1.05), opacity: (1, 0), keep: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.modeDuration) { [weak self] in
                guard let self, self.shownMode == .harness else { return }
                hideCode()
                self.canvas.layer?.removeAnimation(forKey: "pw.mode.transform")
                self.canvas.layer?.removeAnimation(forKey: "pw.mode.opacity")
            }
        } else if let h = harnessHost {
            // The wall zooms back in from 105% as the chat fades and settles back.
            showCode()
            Self.modeMotion(canvas, scale: (1.05, 1), opacity: (0, 1))
            for v in [sidebarHost, toolbarHost, trailingHost, dispatchHost] as [NSView?] {
                if let v { Self.modeMotion(v, scale: nil, opacity: (0, 1)) }
            }
            Self.modeMotion(h, scale: (1, 0.96), opacity: (1, 0), keep: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.modeDuration) { [weak self] in
                guard self?.shownMode == .code else { return }
                h.isHidden = true
                h.layer?.removeAnimation(forKey: "pw.mode.transform")
                h.layer?.removeAnimation(forKey: "pw.mode.opacity")
            }
        }
        if harness {
            if controller.fullScreenTileID != nil { controller.exitFullScreen() }
            model.harnessFocusToken += 1
        } else if let id = controller.focusedTileID {
            controller.focus(tileID: id, makeFirstResponder: true)
        }
    }

    /// Spec motion for Harness ⇄ Code: opacity 320 ms ease, scale 420 ms ease-out.
    static let modeDuration = 0.42

    /// Animates a view's layer between scales (about its centre) and opacities. Only
    /// the presentation moves; `keep` holds the end state until the caller removes it.
    private static func modeMotion(_ v: NSView, scale: (CGFloat, CGFloat)?, opacity: (Float, Float), keep: Bool = false) {
        v.wantsLayer = true
        guard let layer = v.layer else { return }
        func scaled(_ k: CGFloat) -> CATransform3D {
            let b = layer.bounds
            let dx = b.width * (0.5 - layer.anchorPoint.x), dy = b.height * (0.5 - layer.anchorPoint.y)
            var t = CATransform3DMakeTranslation(dx, dy, 0)
            t = CATransform3DScale(t, k, k, 1)
            return CATransform3DTranslate(t, -dx, -dy, 0)
        }
        if let scale {
            let a = CABasicAnimation(keyPath: "transform")
            a.fromValue = scaled(scale.0)
            a.toValue = scaled(scale.1)
            a.duration = modeDuration
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            if keep { a.fillMode = .forwards; a.isRemovedOnCompletion = false }
            layer.add(a, forKey: "pw.mode.transform")
        }
        let o = CABasicAnimation(keyPath: "opacity")
        o.fromValue = opacity.0
        o.toValue = opacity.1
        o.duration = 0.32
        o.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
        if keep { o.fillMode = .forwards; o.isRemovedOnCompletion = false }
        layer.add(o, forKey: "pw.mode.opacity")
    }

    private func setDevMode(_ on: Bool) {
        guard let content = window?.contentView else { return }
        devHost?.removeFromSuperview()
        devHost = nil
        devStats.stop()
        guard on else { return }
        let h = host(DevHUD(stats: devStats))
        content.addSubview(h)
        NSLayoutConstraint.activate([
            h.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            h.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        // Nudge the dispatch bar left rather than sit under the HUD.
        if let d = dispatchHost {
            d.trailingAnchor.constraint(lessThanOrEqualTo: h.leadingAnchor, constant: -12).withPriority(.init(760)).isActive = true
        }
        devHost = h
        devStats.start(on: canvas)
    }

    private func host<V: View>(_ view: V) -> NSHostingView<V> {
        let h = NSHostingView(rootView: view)
        h.translatesAutoresizingMaskIntoConstraints = false
        if #available(macOS 13.0, *) { h.sizingOptions = [.intrinsicContentSize] }
        // Placed by constraints alone: the title bar's safe area (which grows
        // with the tab bar) would push each overlay down by a different amount.
        h.safeAreaRegions = []
        return h
    }

    private func updatePicker() {
        picker?.removeFromSuperview()
        picker = nil
        guard let p = model.pickerPoint, let content = window?.contentView else { return }
        let h = NSHostingView(rootView: PickerView(model: model))
        let size = h.fittingSize
        // Canvas is flipped; content view is not.
        var origin = NSPoint(x: p.view.x + 12, y: content.bounds.height - p.view.y - 24 - size.height + 24)
        origin.x = min(max(origin.x, 16), content.bounds.width - size.width - 16)
        origin.y = min(max(origin.y, 16), content.bounds.height - size.height - 16)
        h.frame = NSRect(origin: origin, size: size)
        content.addSubview(h)
        picker = h
        h.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; h.animator().alphaValue = 1 }
    }

    // MARK: Scroll latching

    /// AppKit sends every scroll event to whatever is under the cursor, so a
    /// canvas pan that drifts over a tile would suddenly scroll the tile.
    /// Instead, whoever is under the cursor when a gesture begins keeps it
    /// until it ends (momentum included). Mouse wheels have no gestures, so
    /// ticks less than 0.3 s apart count as one scroll.
    private func routeScroll(_ e: NSEvent) -> NSEvent? {
        guard let content = window?.contentView else { return e }
        let p = content.superview.map { $0.convert(e.locationInWindow, from: nil) } ?? e.locationInWindow
        let under = content.hitTest(p)
        let owner = scrollLatch.owner(for: .init(precise: e.hasPreciseScrollingDeltas, phase: e.phase, momentum: e.momentumPhase),
                                      under: under, now: Date())
        if let owner, owner !== under, owner.window === window {
            owner.scrollWheel(with: e)
            return nil
        }
        return e
    }

    // MARK: Window

    func windowDidBecomeKey(_ notification: Notification) {
        Windows.shared.becameKey(self)
        if let id = controller.focusedTileID { controller.focus(tileID: id, makeFirstResponder: true) }
    }

    func windowDidMove(_ notification: Notification) { Windows.shared.saveSoon() }
    func windowDidResize(_ notification: Notification) { Windows.shared.saveSoon() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The last window hides (agents keep running); other tabs and windows close.
        if Windows.shared.all.count <= 1 {
            sender.orderOut(nil)
            return false
        }
        Windows.shared.save()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard Windows.shared.all.count > 1 else { return }
        for m in [inboxMonitor, pasteMonitor, scrollMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(m) }
        inboxMonitor = nil; pasteMonitor = nil; scrollMonitor = nil
        bag.removeAll()
        devStats.stop()
        controller.tearDown()
        Windows.shared.unregister(self)
    }

    /// The tab bar's "+": a tab on a workspace that isn't open yet.
    override func newWindowForTab(_ sender: Any?) {
        guard let id = Windows.shared.unopenedBoard() else { NSSound.beep(); return }
        Windows.shared.openTab(id)
    }

    /// Visible on screen: not a tab behind another, minimized or hidden.
    var isOnScreen: Bool {
        guard let w = window, w.isVisible, !w.isMiniaturized else { return false }
        if let g = w.tabGroup, g.windows.count > 1, g.selectedWindow !== w { return false }
        return true
    }

    func bringForward() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func updateTabInset() {
        guard let w = window, let content = w.contentView else { return }
        let top = content.bounds.height - w.contentLayoutRect.maxY
        let shown = w.tabGroup?.isTabBarVisible == true
        if !shown { Self.plainTitlebar = top }
        let plain = Self.plainTitlebar ?? NSWindow.frameRect(forContentRect: .zero, styleMask: [.titled]).height
        let inset = shown ? max(0, top - plain) : 0
        guard inset != model.tabInset else { return }
        model.tabInset = inset
        applyTabInset()
        Windows.shared.saveSoon()
    }

    private func applyTabInset() {
        for t in tabTop { t.c.constant = t.base + model.topShift }
    }

    private func updateTitle(needsYou: Bool = false) {
        window?.title = controller.map { $0.board.name } ?? "Pitwall"
        guard let tab = window?.tab else { return }
        if needsYou, tab.accessoryView == nil {
            let dot = NSView(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 4
            dot.layer?.backgroundColor = Theme.amber.cgColor
            dot.setAccessibilityLabel("Needs you")
            NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 8), dot.heightAnchor.constraint(equalToConstant: 8)])
            tab.accessoryView = dot
        } else if !needsYou {
            tab.accessoryView = nil
        }
    }
}

/// Decides who gets a scroll event. AppKit sends each one to whatever is
/// under the cursor, so a canvas pan that drifts over a tile would suddenly
/// scroll the tile. Instead, whatever is under the cursor when a gesture
/// begins keeps it until the gesture (and its momentum) ends. Mouse wheels
/// have no gestures: ticks less than 0.3 s apart count as one scroll.
struct ScrollLatch<Target: AnyObject> {
    struct Event {
        var precise: Bool
        var phase: NSEvent.Phase
        var momentum: NSEvent.Phase
    }
    private weak var current: Target?
    private var wheelUntil = Date.distantPast

    /// The target that should receive this event.
    mutating func owner(for e: Event, under: Target?, now: Date) -> Target? {
        let starts = e.precise ? (e.phase.contains(.began) || e.phase.contains(.mayBegin)) : now > wheelUntil
        if !e.precise { wheelUntil = now.addingTimeInterval(0.3) }
        if starts || current == nil { current = under }
        let owner = current
        if e.momentum.contains(.ended) || e.momentum.contains(.cancelled) || e.phase.contains(.cancelled) { current = nil }
        return owner
    }
}

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}

private extension NSLayoutConstraint {
    /// Registers a top constraint to move down by `AppModel.topShift` while
    /// the tab bar shows. Keeps its own constant as the base.
    func tracksTabBar(in list: inout [(c: NSLayoutConstraint, base: CGFloat)]) -> NSLayoutConstraint {
        list.append((self, constant))
        return self
    }
}
