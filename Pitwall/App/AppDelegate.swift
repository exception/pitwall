import AppKit
import UserNotifications

@main
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate {
    private var launched = false
    /// The window menus and notifications act on: the frontmost one.
    private var main: MainWindowController? { Windows.shared.active }
    private var goMenu: NSMenu?
    private var layoutsMenu: NSMenu?
    private let control = ControlServer()
    private var signalSources: [DispatchSourceSignal] = []

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    /// Running as the unit-test host: start nothing (no sockets, no
    /// daemon, no boards) so tests can't disturb a real Pitwall.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Self.isTestHost { return }
        // One Pitwall per home: if another is already serving, hand over to it.
        if ControlServer.anotherInstanceIsRunning() {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .filter { $0.processIdentifier != getpid() }
            others.first?.activate()
            NSApp.terminate(nil)
            return
        }
        PitwallPaths.ensure()
        DispatchQueue.global(qos: .utility).async { ImageAttachments.prune() }
        // SIGTERM/SIGINT (logout, kill, crash reporters): save and quit cleanly.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                Store.shared.saveNow()
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }
        ClaudeIntegration.writeFiles()
        Sessions.ensureDaemon()
        GhosttyRuntime.shared.start()
        applyAppearancePreference()
        NotificationCenter.default.addObserver(forName: .pitwallAppearance, object: nil, queue: .main) { [weak self] _ in
            self?.applyAppearancePreference()
        }
        NotificationCenter.default.addObserver(forName: .pitwallTerminalConfig, object: nil, queue: .main) { _ in
            GhosttyRuntime.shared.reloadConfig()
        }

        let first = Windows.shared.restore()
        launched = true
        control.start()
        AwayRelay.shared.start()
        Mesh.shared.start()
        MiniApp.shared.sync()
        Scheduler.shared.start()
        TeamRunner.shared.start()
        WorkflowInsights.shared.start()
        // Codex's current models (new ones, and each model's efforts and speeds).
        CodexModels.shared.refresh()   // quietly nothing if Codex isn't installed
        NSApp.mainMenu = buildMenu()
        _ = Updater.shared  // starts scheduled update checks (release builds)
        first.showWindow(nil)
        first.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Test/debug hook: open Settings on a section at launch.
        if let section = ProcessInfo.processInfo.environment["PITWALL_OPEN_SETTINGS"] {
            first.model.showSettings(SettingsView.Section(rawValue: section) ?? .appearance)
        }

        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        // Approvals can be answered from the notification itself.
        nc.setNotificationCategories([UNNotificationCategory(
            identifier: "pw.approval",
            actions: [UNNotificationAction(identifier: "pw.allow", title: "Allow once", options: []),
                      UNNotificationAction(identifier: "pw.deny", title: "Deny", options: [.destructive])],
            intentIdentifiers: [])])
        nc.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if Self.isTestHost || !launched { return }
        WorkflowInsights.shared.stop()
        Windows.shared.save()
        Store.shared.saveNow()
        MiniApp.shared.shutdown()
        AWSSignIn.shared.shutdown()
        Mesh.shared.shutdown()
        control.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { main?.showWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if response.actionIdentifier == "pw.allow" || response.actionIdentifier == "pw.deny" {
            let allow = response.actionIdentifier == "pw.allow"
            if let p = info["pending"] as? String {
                ApprovalCenter.shared.decide(p, allow ? .allow : .deny)
            } else if let sid = info["chatSession"] as? String, let b = info["chatBoard"] as? String, let r = info["request"] as? String,
                      let s = HarnessSessions.shared.session(sid, boardID: b) {
                s.answer(r, allow ? .allow : .deny)
            }
            done()
            return
        }
        if let sid = info["chatSession"] as? String, let b = info["chatBoard"] as? String {
            if let w = Windows.shared.reveal(b) {
                w.model.setMode(.harness)
                w.model.selectSession(sid)
            }
            done()
            return
        }
        if let id = response.notification.request.content.userInfo["tile"] as? String,
           let (b, _) = Store.shared.findTile(id), let w = Windows.shared.reveal(b.id) {
            w.controller.flyTo(tileID: id, fill: false)
        }
        done()
    }

    // MARK: Appearance

    enum AppearancePref: String { case system, light, dark }

    private func applyAppearancePreference() {
        let pref = AppearancePref(rawValue: Prefs.shared.appearance) ?? .system
        switch pref {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        GhosttyRuntime.shared.updateColorScheme()
    }

    @objc private func setAppearance(_ sender: NSMenuItem) {
        Prefs.shared.appearance = sender.representedObject as? String ?? "system"
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        // Menu items act on whichever window is in front when they're chosen.
        var ctl: CanvasController { Windows.shared.active!.controller }
        var model: AppModel { Windows.shared.active!.model }
        let bar = NSMenu()

        func menu(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = m
            bar.addItem(item)
        }
        func key(_ item: NSMenuItem, _ mods: NSEvent.ModifierFlags) -> NSMenuItem { item.keyEquivalentModifierMask = mods; return item }

        menu("Pitwall", [
            NSMenuItem(title: "About Pitwall", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""),
            MenuAction("Check for Updates…") { Updater.shared.checkForUpdates() },
            .separator(),
            MenuAction("Settings…", key: ",") {
                Windows.shared.active?.bringForward()
                model.showSettings()
            },
            MenuAction("Reload Terminal Settings") { GhosttyRuntime.shared.reloadConfig() },
            MenuAction("Install Command Line Tool…") { [weak self] in self?.installCLI() },
            .separator(),
            NSMenuItem(title: "Hide Pitwall", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            key(NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"), [.command, .option]),
            .separator(),
            NSMenuItem(title: "Quit Pitwall", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ])

        menu("File", [
            MenuAction("New Agent…", key: "n") { [weak self] in
                self?.main?.showWindow(nil)
                if model.board.currentMode == .harness { model.beginChat() } else { model.focusDispatch() }
            },
            MenuAction("New Terminal", key: "t") { _ = ctl.newTerminal() },
            key(MenuAction("New Note", key: "n") { ctl.newNote() }, [.command, .shift]),
            key(MenuAction("New Browser", key: "b") { ctl.open(target: "http://localhost:3000") }, [.command, .shift]),
            key(MenuAction("Show Diff", key: "d") { ctl.newDiff() }, [.command, .shift]),
            key(MenuAction("New Frame", key: "g") { ctl.newFrame() }, [.command, .shift]),
            MenuAction("Watch a Command…") { ctl.promptWatch() },
            MenuAction("Run Dev Server…") { ctl.promptServer() },
            MenuAction("Start Remote Control…") { ctl.promptRemoteControl() },
            MenuAction("Follow Pull Request") { ctl.newPR(repo: ctl.board.root ?? ctl.defaultCwd) },
            MenuAction("Open…", key: "o") { model.chooseFile { ctl.open(target: $0.path) } },
            .separator(),
            key(MenuAction("Add Workspace…", key: "o") { model.addBoard() }, [.command, .shift]),
            .separator(),
            MenuAction("Close Tile", key: "w") {
                if model.panel != nil { model.panel = nil }
                else if let id = ctl.focusedTileID { ctl.closeTile(id) }
            },
            key(MenuAction("Close Tab", key: "w") { Windows.shared.active?.window?.performClose(nil) }, [.command, .shift]),
            key(MenuAction("Rename Tile…", key: "r") { if let id = ctl.focusedTileID { ctl.renameTile(id) } }, [.command, .shift]),
            .separator(),
            // As in Mail. A chat that's still working stays put (its row's Archive asks first).
            key(MenuAction("Archive Chat", key: "a") {
                guard model.board.currentMode == .harness, let id = model.focusedChat,
                      model.archiveChat(id) else { NSSound.beep(); return }
            }, [.command, .control]),
        ])

        menu("Edit", [
            NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
            key(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z"), [.command, .shift]),
            .separator(),
            NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
            .separator(),
            MenuAction("Search Terminals…", key: "f") { [weak self] in
                if model.settingsSection != nil { model.settingsSearchToken += 1 }
                else { self?.main?.showWindow(nil); model.searchOpen = true }
            },
        ])

        let appearance = NSMenu(title: "Appearance")
        for (title, value) in [("System", "system"), ("Light", "light"), ("Dark", "dark")] {
            let i = NSMenuItem(title: title, action: #selector(setAppearance(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = value
            appearance.addItem(i)
        }
        let appearanceItem = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        appearanceItem.submenu = appearance

        // Layouts are rebuilt from the current board each time the menu opens.
        let layouts = NSMenu(title: "Layouts")
        layouts.delegate = self
        layoutsMenu = layouts
        let layoutsItem = NSMenuItem(title: "Layouts", action: nil, keyEquivalent: "")
        layoutsItem.submenu = layouts
        menuNeedsUpdate(layouts)

        // ⇧F6 too. With two panes, back is the same as forward.
        let otherPaneBack = key(MenuAction("Focus Previous Pane", key: "\u{F709}") { if !model.focusOtherPane() { NSSound.beep() } }, .shift)
        otherPaneBack.isHidden = true
        otherPaneBack.allowsKeyEquivalentWhenHidden = true
        menu("View", [
            MenuAction("Harness", key: "1") { model.setMode(.harness) },
            MenuAction("Code", key: "2") { model.setMode(.code) },
            MenuAction("Workflow Insights") { model.showInsights() },
            key(MenuAction("Focus Other Pane", key: "\u{F709}") { if !model.focusOtherPane() { NSSound.beep() } }, []),
            otherPaneBack,
            .separator(),
            MenuAction("Zoom In", key: "=") { ctl.setZoom(min(CanvasView.maxZoom, ctl.canvas.viewport.zoom * 1.25)) },
            MenuAction("Zoom Out", key: "-") { ctl.setZoom(max(CanvasView.minZoom, ctl.canvas.viewport.zoom / 1.25)) },
            MenuAction("Actual Size", key: "0") { ctl.setZoom(1) },
            key(MenuAction("Zoom to Fit", key: "0") { ctl.zoomToFit() }, [.command, .shift]),
            MenuAction("Overview", key: "\\") { ctl.setZoom(0.35) },
            .separator(),
            MenuAction("Center Stage", key: "\r") { if model.board.currentMode != .harness, let id = ctl.focusedTileID { ctl.flyTo(tileID: id, fill: true) } },
            key(MenuAction("Full Screen Tile", key: "f") { ctl.toggleFullScreen() }, [.command, .shift]),
            key(MenuAction("Tidy Up", key: "\\") { ctl.tidy() }, [.command, .shift]),
            layoutsItem,
            .separator(),
            appearanceItem,
            .separator(),
            key(MenuAction("Dev Mode", key: "d") { Prefs.shared.devMode.toggle() }, [.command, .option]),
        ])

        // Go is rebuilt from the real boards every time it opens.
        let go = NSMenu(title: "Go")
        go.delegate = self
        goMenu = go
        let goItem = NSMenuItem(title: "Go", action: nil, keyEquivalent: "")
        goItem.submenu = go
        bar.addItem(goItem)
        menuNeedsUpdate(go)

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(MenuAction("Show Pitwall", key: "1") { [weak self] in self?.main?.showWindow(nil) }.withMods([.command, .option]))
        let wi = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        wi.submenu = windowMenu
        bar.addItem(wi)
        NSApp.windowsMenu = windowMenu
        return bar
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === layoutsMenu, let ctl = main?.controller {
            menu.removeAllItems()
            menu.addItem(MenuAction("Save Layout…", key: "s") { Windows.shared.active?.controller.promptSaveLayout() }.withMods([.command, .option]))
            let list = ctl.board.layouts ?? []
            if !list.isEmpty { menu.addItem(.separator()) }
            for (i, l) in list.enumerated() {
                menu.addItem(MenuAction(l.name, key: i < 9 ? "\(i + 1)" : "") { Windows.shared.active?.controller.restoreLayout(l.id) }.withMods([.control]))
            }
            if !list.isEmpty {
                let del = NSMenu(title: "Delete Layout")
                for l in list { del.addItem(MenuAction(l.name) { Windows.shared.active?.controller.deleteLayout(l.id) }) }
                let di = NSMenuItem(title: "Delete Layout", action: nil, keyEquivalent: "")
                di.submenu = del
                menu.addItem(.separator())
                menu.addItem(di)
            }
            return
        }
        guard menu === goMenu, let ctl = main?.controller else { return }
        menu.removeAllItems()
        let waiting = Store.shared.boards.flatMap(\.tiles).filter { $0.state == .waiting }.count
        let next = MenuAction(waiting > 0 ? "Next Agent Needing You (\(waiting))" : "Next Agent Needing You", key: "j") { Windows.shared.active?.controller.nextAttention() }
        next.isEnabled = waiting > 0 || Store.shared.boards.flatMap(\.tiles).contains { $0.state == .done }
        menu.autoenablesItems = false
        menu.addItem(next)
        menu.addItem(MenuAction("Inbox", key: "i") { [weak self] in self?.main?.model.inboxOpen.toggle() })
        menu.addItem(.separator())
        for (i, b) in Store.shared.boards.enumerated() {
            let item = MenuAction(b.name, key: i < 9 ? "\(i + 1)" : "") { Windows.shared.active?.controller.switchBoard(b.id) }.withMods([.command, .control])
            // ✓ this window's workspace; – one open in another tab.
            item.state = b.id == ctl.board.id ? .on : (Windows.shared.isShown(b.id) ? .mixed : .off)
            let a = main?.model.activity(on: b) ?? BoardActivity()
            if a.waiting > 0 { item.badge = NSMenuItemBadge(count: a.waiting) }
            else if a.failing + a.done > 0 { item.badge = NSMenuItemBadge(string: a.summary) }
            item.image = Theme.swatch(b.colorIndex)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction("Add Workspace…") { [weak self] in self?.main?.model.addBoard() })
        let tabs = NSMenu(title: "Open in New Tab")
        for b in Store.shared.boards where !Windows.shared.isShown(b.id) {
            let i = MenuAction(b.name) { Windows.shared.openTab(b.id) }
            i.image = Theme.swatch(b.colorIndex)
            tabs.addItem(i)
        }
        let ti = NSMenuItem(title: "Open Workspace in New Tab", action: nil, keyEquivalent: "")
        ti.submenu = tabs
        ti.isEnabled = !tabs.items.isEmpty
        menu.addItem(ti)
    }

    /// Symlinks the bundled helper to /usr/local/bin/pitwall (asks for permission via osascript).
    private func installCLI() {
        let src = Sessions.helperPath
        let script = "do shell script \"mkdir -p /usr/local/bin && ln -sf '\(src)' /usr/local/bin/pitwall\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        let alert = NSAlert()
        alert.messageText = err == nil ? "Installed `pitwall`" : "Couldn't install the command line tool"
        alert.informativeText = err == nil ? "Run `pitwall help` in any terminal." : (err?[NSAppleScript.errorMessage] as? String ?? "")
        alert.runModal()
    }
}

extension NSMenuItem {
    func withMods(_ m: NSEvent.ModifierFlags) -> NSMenuItem { keyEquivalentModifierMask = m; return self }
}
