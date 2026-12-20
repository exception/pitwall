import AppKit

/// Every Pitwall window (or tab), each showing one workspace. A workspace is
/// shown in at most one window: asking for one that's open elsewhere brings
/// that window forward instead.
final class Windows {
    static let shared = Windows()

    private(set) var all: [MainWindowController] = []
    /// The window the user last worked in (key, or the last one that was).
    private weak var last: MainWindowController?

    /// Where menus, the CLI and notifications act when nothing says otherwise.
    var active: MainWindowController? {
        if let k = all.first(where: { $0.window?.isKeyWindow == true }) { return k }
        if let l = last, all.contains(where: { $0 === l }) { return l }
        return all.first
    }

    /// Runs the app-wide work (polling sessions, scanning screens) once.
    var hub: CanvasController? { all.first?.controller }

    func showing(_ boardID: String?) -> MainWindowController? {
        guard let boardID else { return nil }
        return all.first { $0.controller.board.id == boardID }
    }

    func isShown(_ boardID: String) -> Bool { showing(boardID) != nil }

    /// The controller to act on a board with: the window showing it, else the active one.
    func controller(forBoard id: String?) -> CanvasController? {
        showing(id)?.controller ?? active?.controller
    }

    func controller(forTile id: String) -> CanvasController? {
        controller(forBoard: Store.shared.findTile(id)?.board.id)
    }

    /// The model whose window should tell the user about a board: the one
    /// showing it if it's on screen (not a tab behind another), else the frontmost.
    func model(forBoard id: String?) -> AppModel? {
        if let w = showing(id), w.isOnScreen { return w.model }
        return active?.model
    }

    var models: [AppModel] { all.map(\.model) }

    func register(_ w: MainWindowController) {
        all.append(w)
        last = w
        Store.shared.objectWillChange.send()   // sidebars mark workspaces open in other tabs
    }

    func unregister(_ w: MainWindowController) {
        all.removeAll { $0 === w }
        if last === w { last = nil }
        Store.shared.objectWillChange.send()   // sidebars mark workspaces open in other tabs
        saveSoon()
    }

    func becameKey(_ w: MainWindowController) {
        last = w
        saveSoon()   // tabs dragged out or merged land here
        let id = w.controller.board.id
        if Store.shared.currentBoardID != id { Store.shared.currentBoardID = id; Store.shared.scheduleSave() }
    }

    /// Brings the window showing a board forward, or shows it in the active one.
    @discardableResult
    func reveal(_ boardID: String) -> MainWindowController? {
        if let w = showing(boardID) {
            w.bringForward()
            return w
        }
        guard let w = active else { return nil }
        w.controller.switchBoard(boardID)
        w.bringForward()
        return w
    }

    /// A new tab next to the active window, showing a workspace. If the
    /// workspace is already open, that tab comes forward instead.
    @discardableResult
    func openTab(_ boardID: String) -> MainWindowController? {
        if let w = showing(boardID) { w.bringForward(); return w }
        let w = MainWindowController(boardID: boardID)
        if let host = active?.window, let win = w.window, host.isVisible {
            host.addTabbedWindow(win, ordered: .above)
        }
        w.bringForward()
        saveSoon()
        return w
    }

    /// A workspace not open anywhere yet (for the tab bar's "+").
    func unopenedBoard() -> String? {
        Store.shared.boards.first { !isShown($0.id) }?.id
    }

    // MARK: Restore

    private struct Saved: Codable {
        /// Workspaces per window, in tab order.
        var groups: [[String]]
        /// The selected tab of each group.
        var selected: [String]
        var frames: [String]
    }

    private static let key = "openWindows"
    private var saveWork: DispatchWorkItem?

    func saveSoon() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    func save() {
        guard !AppDelegate.isTestHost else { return }
        var seen = Set<ObjectIdentifier>()
        var s = Saved(groups: [], selected: [], frames: [])
        for w in all {
            guard let win = w.window, win.isVisible || win.isMiniaturized, !seen.contains(ObjectIdentifier(win)) else { continue }
            let tabs = win.tabbedWindows ?? [win]
            tabs.forEach { seen.insert(ObjectIdentifier($0)) }
            let ids = tabs.compactMap { t in all.first { $0.window === t }?.controller.board.id }
            guard !ids.isEmpty else { continue }
            let sel = (win.tabGroup?.selectedWindow).flatMap { t in all.first { $0.window === t } }?.controller.board.id ?? ids[0]
            s.groups.append(ids)
            s.selected.append(sel)
            s.frames.append(NSStringFromRect(win.frame))
        }
        // Nothing visible (the last window was closed): keep what was saved.
        guard !s.groups.isEmpty, let data = try? JSONEncoder().encode(s) else { return }
        UserDefaults.pitwall.set(data, forKey: Self.key)
    }

    /// Opens the windows and tabs from last time; returns the one to show
    /// first (always at least one).
    func restore() -> MainWindowController {
        let store = Store.shared
        var saved = UserDefaults.pitwall.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        // Workspaces removed since: drop them; each one opens once.
        var used = Set<String>()
        if var s = saved {
            for i in s.groups.indices {
                s.groups[i] = s.groups[i].filter { store.board($0) != nil && used.insert($0).inserted }
            }
            saved = s
        }
        var first: MainWindowController?
        var frontmost: MainWindowController?
        if let s = saved {
            for (i, ids) in s.groups.enumerated() where !ids.isEmpty {
                let lead = MainWindowController(boardID: ids[0], restoreFrame: i == 0 ? nil : s.frames[safe: i].map(NSRectFromString))
                first = first ?? lead
                // A window of its own: AppKit would otherwise tab it into the last one.
                lead.window?.tabbingMode = .disallowed
                lead.showWindow(nil)
                lead.window?.tabbingMode = .preferred
                var tabs = [lead]
                for id in ids.dropFirst() {
                    let t = MainWindowController(boardID: id)
                    if let a = lead.window, let b = t.window { a.addTabbedWindow(b, ordered: .above) }
                    tabs.append(t)
                }
                let sel = s.selected[safe: i]
                if let w = tabs.first(where: { $0.controller.board.id == sel }) {
                    w.window?.makeKeyAndOrderFront(nil)
                    if ids.contains(store.currentBoardID) || frontmost == nil { frontmost = w }
                }
            }
        }
        if first == nil {
            let w = MainWindowController(boardID: store.current.id)
            first = w
        }
        return frontmost ?? first!
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

import SwiftUI

/// "Open in New Pitwall Tab" (or "Show Tab" when it's open elsewhere) for a
/// workspace's context menu (not for the one this window shows), and
/// "Remove Workspace…" while there's more than one.
struct WorkspaceTabItems: View {
    let model: AppModel
    let boardID: String

    var body: some View {
        if boardID != model.boardID {
            if Windows.shared.isShown(boardID) {
                Button("Show Its Tab") { Windows.shared.reveal(boardID) }
            } else {
                Button("Open in New Pitwall Tab") { Windows.shared.openTab(boardID) }
            }
            Divider()
        }
        if model.store.boards.count > 1 {
            Button("Remove Workspace…", role: .destructive) { Self.confirmRemove(boardID, model: model) }
        }
    }

    static func confirmRemove(_ id: String, model: AppModel) {
        guard let b = model.store.board(id) else { return }
        let chats = b.harness?.sessions.count ?? 0, terms = b.tiles.filter(\.isTerminalBacked).count
        var gone: [String] = []
        if chats > 0 { gone.append("\(chats) chat\(chats == 1 ? "" : "s")") }
        if terms > 0 { gone.append("\(terms) terminal\(terms == 1 ? "" : "s")") }
        let alert = NSAlert()
        alert.messageText = "Remove “\(b.name)”?"
        alert.informativeText = (gone.isEmpty ? "" : "Its \(gone.joined(separator: " and ")) stop and are deleted. ")
            + "Files in its folder stay. This can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        (model.controller ?? Windows.shared.hub)?.removeBoard(id)
    }
}
