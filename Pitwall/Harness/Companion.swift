import SwiftUI

/// What can sit beside a chat: something it (or a chat it started) runs in its
/// engine, or a chat it started.
enum Companion: Hashable {
    case tool(SubagentRef)
    case chat(String)

    /// The chat whose engine it runs in, or the chat itself.
    var chatID: String {
        switch self {
        case .tool(let ref): ref.chat
        case .chat(let id): id
        }
    }
}

enum ChatSide { case main, side }

/// The agent open beside a chat, and whether it covers the chat for now.
struct SidePane: Equatable {
    var target: Companion
    var full = false
}

/// Where a pane is, as the split laid it out.
struct ChatPlace: Equatable {
    var side = ChatSide.main
    /// A chat and an agent share the window, side by side or as tabs.
    var paired = false
    /// Hidden behind the other pane.
    var covered = false
    /// What shows beside this chat right now. Its requests are answered there.
    var beside: Companion?
    /// Too narrow for two: tabs switch between them.
    var narrow = false
}

/// How wide each side of a split is.
struct SplitRule {
    /// Under this only one side shows.
    let breakpoint: CGFloat
    let left: CGFloat
    let right: CGFloat

    static let review = SplitRule(breakpoint: 660, left: 334, right: 310)
    static let agent = SplitRule(breakpoint: 720, left: 350, right: 350)

    /// The right side, leaving a point for the divider.
    func trailing(_ width: CGFloat, fraction: CGFloat, delta: CGFloat = 0) -> CGFloat {
        min(width - 1 - left, max(right, ((width - 1) * fraction - delta).rounded()))
    }

    /// The fraction a drag ends on.
    func fraction(_ width: CGFloat, from fraction: CGFloat, delta: CGFloat) -> CGFloat {
        trailing(width, fraction: fraction, delta: delta) / (width - 1)
    }
}

extension HarnessData {
    /// The chat that started this one, if it can still be opened with it.
    func parent(of id: String) -> String? {
        guard let p = session(id)?.delegation?.parentID, session(p)?.isArchived == false else { return nil }
        return p
    }

    /// Whether `top` started this chat, directly or through others.
    func isBelow(_ id: String, _ top: String) -> Bool {
        var seen: Set<String> = [id]
        var next = session(id)?.delegation?.parentID
        while let at = next, seen.insert(at).inserted {
            if at == top { return true }
            next = session(at)?.delegation?.parentID
        }
        return false
    }

    /// Whether it can still be shown beside that chat.
    func canPair(_ c: Companion, with main: String) -> Bool {
        guard let r = session(c.chatID), !r.isArchived || r.id == main else { return false }
        if case .tool = c, r.id == main { return true }
        return isBelow(r.id, main)
    }

    /// Where opening something puts it. The chat on the left stays when it's of
    /// the same family; otherwise the one that started it takes its place.
    func placement(of c: Companion, main: String?) -> (main: String, side: Companion?)? {
        guard let r = session(c.chatID) else { return nil }
        if case .chat(let id) = c, id == main { return (id, nil) }
        if let main, canPair(c, with: main) { return (main, c) }
        switch c {
        case .tool: return (r.id, c)
        case .chat(let id):
            guard !r.isArchived, let p = parent(of: id) else { return (id, nil) }
            return (p, c)
        }
    }
}

extension HarnessSession {
    /// Whether a step of this subagent is what's asking.
    func asks(_ ask: PermissionAsk, under id: String) -> Bool {
        var at = ask.toolUseID.flatMap { item($0)?.parent }
        var steps = 0
        while let p = at, steps < 20 {
            if p == id { return true }
            at = item(p)?.parent
            steps += 1
        }
        return false
    }
}

extension AppModel {
    /// What's open beside the selected chat.
    var sidePane: SidePane? {
        guard let id = harness.selectedSessionID, let p = sidePanes[id], harness.canPair(p.target, with: id) else { return nil }
        return p
    }

    /// Review borrows the right side; the agent comes back when it closes.
    var reviewing: Bool { panel == nil && inspection != nil && inspection?.owner == harness.selectedSessionID }

    /// The side typing and shortcuts go to.
    var activeSide: ChatSide { sidePane == nil || reviewing ? .main : focusedSide }

    /// Opens an agent beside the chat that started it, or focuses it if it's there.
    func openBeside(_ c: Companion) {
        guard let at = harness.placement(of: c, main: harness.selectedSessionID) else { return }
        guard let side = at.side else { selectSession(at.main); return }
        inspection = nil
        if harness.selectedSessionID != at.main { selectSession(at.main) }
        if sidePanes[at.main]?.target != side { sidePanes[at.main] = SidePane(target: side) }
        focusedSide = .side
        if case .chat(let id) = side { markSeen(id) }
        // Its row shows which one is open.
        var up: String? = at.side?.chatID
        if case .chat(let id) = side { up = harness.session(id)?.delegation?.parentID }
        while let id = up {
            if harness.collapsed?.contains(id) == true { toggleCollapsed(id) }
            if id == at.main { break }
            up = harness.session(id)?.delegation?.parentID
        }
        harnessFocusToken += 1
    }

    /// A chat's row, title or report: beside its parent when it has one.
    func revealChat(_ id: String) { openBeside(.chat(id)) }

    func showSubagent(_ id: String, in chat: String) { openBeside(.tool(SubagentRef(chat: chat, id: id))) }

    /// Closes the pane. What it showed carries on.
    func closeSide() {
        guard let id = harness.selectedSessionID, sidePanes[id] != nil else { return }
        sidePanes[id] = nil
        focusedSide = .main
        harnessFocusToken += 1
    }

    func setSideFull(_ full: Bool) {
        guard let id = harness.selectedSessionID, sidePane != nil else { return }
        sidePanes[id]?.full = full
        focusedSide = .side
        harnessFocusToken += 1
    }

    func focusSide(_ side: ChatSide) {
        guard let id = harness.selectedSessionID, sidePane != nil else { return }
        if reviewing { inspection = nil }
        if side == .main, sidePanes[id]?.full == true { sidePanes[id]?.full = false }
        focusedSide = side
        harnessFocusToken += 1
    }

    /// F6.
    func focusOtherPane() -> Bool {
        guard board.currentMode == .harness, settingsSection == nil, sidePane != nil else { return false }
        focusSide(activeSide == .main ? .side : .main)
        return true
    }

    /// Esc with nothing else to close: back from full width, then to one chat.
    func escapeSide() -> Bool {
        guard board.currentMode == .harness, panel == nil, !inboxOpen, !searchOpen, !reviewing, let p = sidePane else { return false }
        if p.full && !splitNarrow { setSideFull(false) } else { closeSide() }
        return true
    }

    /// A click in a pane makes it the active one. If the click didn't put the
    /// cursor anywhere, it goes to that pane's message box.
    func activate(_ side: ChatSide) {
        guard sidePane != nil, !reviewing, focusedSide != side else { return }
        focusedSide = side
        let window = controller?.canvas.window
        let before = window?.firstResponder
        // Text clicked or dragged over to select it takes the focus itself, so
        // wait for the button to come up before deciding.
        func settle() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, window?.firstResponder === before, self.focusedSide == side else { return }
                if NSEvent.pressedMouseButtons & 1 != 0 { return settle() }
                self.harnessFocusToken += 1
            }
        }
        settle()
    }

    /// The chat commands like Archive act on. Nil while a subagent has the focus.
    var focusedChat: String? {
        guard activeSide == .side, let p = sidePane else { return harness.selectedSessionID }
        if case .chat(let id) = p.target { return id }
        return nil
    }

    /// Chats whose messages and requests can be seen now.
    var chatsOnScreen: Set<String> {
        guard let main = harness.selectedSessionID else { return [] }
        var out: Set<String> = coveredSide == .main ? [] : [main]
        if coveredSide != .side, !reviewing, case .chat(let id)? = sidePane?.target { out.insert(id) }
        return out
    }

    // MARK: Requests

    private func isShown(_ ask: PermissionAsk, of chat: HarnessSession, in c: Companion) -> Bool {
        switch c {
        case .chat(let id): chat.id == id || harness.isBelow(chat.id, id)
        case .tool(let ref): chat.id == ref.chat && chat.asks(ask, under: ref.id)
        }
    }

    /// A chat's requests that this pane shows itself, not the one beside it.
    func asks(of chat: HarnessSession, besides c: Companion?) -> [PermissionAsk] {
        guard let c else { return chat.openAsks }
        return chat.openAsks.filter { !isShown($0, of: chat, in: c) }
    }

    /// Whether something on that side waits for an answer.
    func hasRequest(_ side: ChatSide) -> Bool {
        guard let main = harness.selectedSessionID, let target = sidePane?.target else { return false }
        let chats = [harness.session(main)].compactMap { $0 } + harness.descendants(main)
        return chats.contains { r in
            guard r.needsYou == true || r.state == .waiting || r.id == target.chatID || r.id == main,
                  let live = HarnessSessions.shared.existing(r.id), live.state == .waiting else { return false }
            return live.openAsks.contains { isShown($0, of: live, in: target) == (side == .side) }
        }
    }

    /// Whether this pane's cards get ⌘⇧⏎ and ⌘⏎. While both sides wait for an
    /// answer only the active one does, so the keys can't answer the wrong one.
    func takesAnswerKeys(_ place: ChatPlace) -> Bool {
        if place.covered { return false }
        guard place.paired, !place.narrow, activeSide != place.side else { return true }
        return !hasRequest(activeSide)
    }
}

// MARK: Environment

private struct AnswerKeys: EnvironmentKey { static let defaultValue = true }
private struct Beside: EnvironmentKey { static let defaultValue: Companion? = nil }

extension EnvironmentValues {
    /// Whether approval and question cards here take their shortcuts.
    var answerKeys: Bool { get { self[AnswerKeys.self] } set { self[AnswerKeys.self] = newValue } }
    /// What's open beside this transcript.
    var beside: Companion? { get { self[Beside.self] } set { self[Beside.self] = newValue } }
}

// MARK: Views

/// The right side: a subagent or command, or a whole chat.
struct SideContent: View {
    @ObservedObject var model: AppModel
    let target: Companion
    let boardID: String
    let width: CGFloat
    let place: ChatPlace
    @State private var shown = false

    var body: some View {
        Group {
            if let s = HarnessSessions.shared.session(target.chatID, boardID: boardID) {
                switch target {
                case .tool(let ref): SubagentPane(model: model, session: s, id: ref.id, width: width, place: place)
                case .chat: ChatPane(model: model, session: s, width: width, compactLoadout: true, place: place)
                }
            }
        }
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(Motion.when(.easeOut(duration: 0.16))) { shown = true } }
    }
}

/// Full width and close, at the end of the right pane's header.
struct SideButtons: View {
    @ObservedObject var model: AppModel
    let narrow: Bool

    var body: some View {
        let full = model.sidePane?.full == true
        HStack(spacing: 2) {
            if !narrow {
                button(full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       full ? "Back to split" : "Full width") { model.setSideFull(!full) }
            }
            button("xmark", "Close (esc). It carries on.", label: "Close pane") { model.closeSide() }
        }
    }

    private func button(_ icon: String, _ help: String, label: String? = nil, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(label ?? help)
    }
}

/// Main chat / agent, when there's no room for both.
struct PaneSwitcher: View {
    @ObservedObject var model: AppModel
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            tab("Main chat", .main)
            tab(title, .side)
        }
        .padding(.horizontal, 10).frame(height: 38)
        .accessibilityElement(children: .contain).accessibilityLabel("Open chats")
    }

    private func tab(_ title: String, _ side: ChatSide) -> some View {
        let on = model.activeSide == side
        return Button { model.focusSide(side) } label: {
            HStack(spacing: 6) {
                if !on && model.hasRequest(side) {
                    Circle().fill(Color(ns: Theme.amber)).frame(width: 7, height: 7).accessibilityLabel("Needs you")
                }
                Text(title).font(.system(size: 12, weight: on ? .semibold : .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity).frame(height: 26)
            .foregroundStyle(on ? Color.primary : Color.secondary)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(on ? 0.09 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Switch (F6)").accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Knows when a pane is clicked, whatever in it takes the click.
struct PaneSensor: NSViewRepresentable {
    let model: AppModel
    let side: ChatSide

    func makeNSView(context: Context) -> Sensor { Sensor() }
    func updateNSView(_ v: Sensor, context: Context) {
        v.clicked = { [weak model] in model?.activate(side) }
    }

    final class Sensor: NSView {
        var clicked: () -> Void = {}
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                if let self, e.window === self.window, !self.isHiddenOrHasHiddenAncestor,
                   self.visibleRect.contains(self.convert(e.locationInWindow, from: nil)) { self.clicked() }
                return e
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

/// How a sidebar row stands out: the active pane's, or the one beside it.
enum RowMark { case none, companion, active }

extension AppModel {
    func mark(_ c: Companion) -> RowMark {
        if case .chat(let id) = c, id == harness.selectedSessionID { return activeSide == .main ? .active : .companion }
        guard sidePane?.target == c else { return .none }
        return activeSide == .side ? .active : .companion
    }
}

struct RowHighlight: View {
    let mark: RowMark
    let paired: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        shape.fill(Color.primary.opacity(mark == .active ? (paired ? 0.11 : 0.08) : mark == .companion ? 0.035 : 0))
            .overlay(shape.strokeBorder(Color.primary.opacity(mark == .companion ? 0.09 : 0)))
            .overlay(alignment: .leading) {
                if paired && mark == .active {
                    Capsule().fill(Color(ns: Theme.blue)).frame(width: 3, height: 16).padding(.leading, 2)
                }
            }
    }
}

// MARK: Keeping your place

/// Where the rows on screen are, so a chat scrolled up keeps showing the same
/// text when its width changes and every line wraps differently.
final class ReadingPlace {
    private(set) var rows: [String: CGRect] = [:]
    /// When each row was last measured, as a count.
    private var measured: [String: Int] = [:]
    private var count = 0
    var height: CGFloat = 0
    private var held: (id: String, point: UnitPoint)?
    private var tries = 0
    private var steady = 0
    private var running = false
    private var until = Date.distantPast

    func measure(_ id: String, _ frame: CGRect?) {
        count += 1
        rows[id] = frame
        measured[id] = frame == nil ? nil : count
    }

    /// The rows really there. A lazy stack can keep a row it no longer lays
    /// out, with the frame it had; it gives way to newer ones in its place.
    var current: [String: CGRect] {
        var out: [String: CGRect] = [:]
        for (id, r) in rows.sorted(by: { measured[$0.key, default: 0] > measured[$1.key, default: 0] })
        where !out.values.contains(where: { min($0.maxY, r.maxY) - max($0.minY, r.minY) > 1 }) { out[id] = r }
        return out
    }

    /// The row to hold still, and the point of it that lines up with the same
    /// point of the viewport: scrollTo's anchor, solved for where it is now.
    static func anchor(_ rows: [String: CGRect], height: CGFloat) -> (id: String, point: UnitPoint)? {
        let seen = rows.filter { $0.value.maxY > 0 && $0.value.minY < height }
        // One that starts on screen, else the one that fills it.
        guard let row = seen.filter({ $0.value.minY >= 0 }).min(by: { $0.value.minY < $1.value.minY })
                ?? seen.max(by: { $0.value.maxY < $1.value.maxY }) else { return nil }
        let room = height - row.value.height
        let y = abs(room) < 1 ? 0 : row.value.minY / room
        return (row.key, UnitPoint(x: 0.5, y: min(1, max(0, y))))
    }

    /// How far the held row is from where it belongs, once it's laid out.
    private func offset(_ held: (id: String, point: UnitPoint)) -> CGFloat? {
        guard let r = rows[held.id] else { return nil }
        // An anchor at an edge stays there even where the row can't reach it.
        return r.minY - held.point.y * (height - r.height)
    }

    /// Holds one row through a whole drag, instead of drifting from step to
    /// step. Rows around it get their real heights over several passes (more
    /// of them on a busy Mac), so it's put back until it stays.
    func hold(_ proxy: ScrollViewProxy) {
        if held == nil { held = Self.anchor(current, height: height) }
        tries = 0
        steady = 0
        until = Date().addingTimeInterval(0.8)
        guard !running, held != nil else { return }
        running = true
        step(proxy)
    }

    private func step(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 0 ? 0 : 0.03)) { [weak self] in
            guard let self, let held = self.held else { return }
            if self.tries > 0, let off = self.offset(held), abs(off) < 2 { self.steady += 1 } else {
                self.steady = 0
                proxy.scrollTo(held.id, anchor: held.point)
            }
            self.tries += 1
            if self.steady >= 6 || Date() > self.until {
                self.held = nil
                self.running = false
            } else { self.step(proxy) }
        }
    }

    /// The user scrolled, or something took them elsewhere: that move wins.
    func letGo() {
        held = nil
        running = false
    }
}

/// Tells when the wheel or trackpad scrolls over this view.
struct ScrollWatch: NSViewRepresentable {
    let scrolled: () -> Void

    func makeNSView(context: Context) -> Watch { Watch() }
    func updateNSView(_ v: Watch, context: Context) { v.scrolled = scrolled }

    final class Watch: NSView {
        var scrolled: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                if let self, e.window === self.window, self.visibleRect.contains(self.convert(e.locationInWindow, from: nil)) { self.scrolled() }
                return e
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
