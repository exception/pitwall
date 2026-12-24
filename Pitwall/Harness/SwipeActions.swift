import SwiftUI
import AppKit

/// An action behind a sidebar row, revealed by sliding the row left.
struct SwipeAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    let tint: Color
    let run: () -> Void
}

extension Notification.Name {
    /// UI tests: slide a row as a trackpad would (object: row id, userInfo["dx"]).
    static let pitwallTestSwipe = Notification.Name("pitwall.testSwipe")
}

/// Two fingers sliding left on the trackpad move the row and show its
/// actions, like Mail: let go past halfway to keep them showing, or slide
/// most of the way to run the first one. Sliding right, a click on the row,
/// or another row opening puts it back. One row is open at a time (`open`).
struct SwipeActions: ViewModifier {
    let id: String
    @Binding var open: String?
    let actions: [SwipeAction]
    var cornerRadius: CGFloat = 9

    @State private var offset: CGFloat = 0
    @State private var width: CGFloat = 240
    @State private var tracking = false
    private let slot: CGFloat = 64
    private var reveal: CGFloat { slot * CGFloat(actions.count) }
    /// Past this the first action takes the whole row and runs on release.
    private var full: CGFloat { max(reveal + 44, width * 0.62) }
    private var committing: Bool { -offset > full }

    func body(content: Content) -> some View {
        content
            // While open, a click on the row closes it instead of opening the chat.
            .overlay {
                if offset < 0 && !tracking {
                    Color.clear.contentShape(Rectangle()).onTapGesture { settle(0) }
                }
            }
            .offset(x: offset)
            .background(alignment: .trailing) {
                if offset < 0 { buttons.frame(width: -offset) }
            }
            // Open, the row stays inside its own bounds; closed, nothing is clipped (badges hang over).
            .clipShape(offset < 0 ? AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)) : AnyShape(Rectangle().inset(by: -40)))
            .background(GeometryReader { g in
                Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, w in width = w }
            })
            .background(ScrollSwipeCatcher(onChange: changed, onEnd: ended))
            .onChange(of: open) { _, v in if v != id && offset != 0 && !tracking { settle(0) } }
            .onReceive(NotificationCenter.default.publisher(for: .pitwallTestSwipe)) { n in
                guard n.object as? String == id, let dx = n.userInfo?["dx"] as? CGFloat else { return }
                changed(dx)
                ended()
            }
            .accessibilityActions {
                ForEach(actions) { a in Button(a.title) { a.run() } }
            }
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.element.id) { i, a in
                if !committing || i == 0 {
                    Button { perform(a) } label: {
                        VStack(spacing: 2) {
                            Image(systemName: a.icon).font(.system(size: 12, weight: .semibold))
                            Text(a.title).font(.system(size: 10, weight: .medium)).lineLimit(1)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: committing ? .trailing : .center)
                        .padding(.trailing, committing ? 18 : 0)
                        .background(a.tint)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(a.title)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .animation(Motion.when(.snappy(duration: 0.18)), value: committing)
    }

    /// The fingers moved `dx` points (negative is left).
    private func changed(_ dx: CGFloat) {
        if !tracking {
            tracking = true
            open = id
        }
        let wasCommitting = committing
        offset = min(0, max(-width, offset + dx))
        if committing != wasCommitting {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func ended() {
        tracking = false
        if committing, let first = actions.first {
            perform(first)
        } else if -offset > reveal / 2 {
            settle(-reveal)
        } else {
            settle(0)
        }
    }

    private func perform(_ a: SwipeAction) {
        settle(0, animated: false)
        if open == id { open = nil }
        a.run()
    }

    private func settle(_ to: CGFloat, animated: Bool = true) {
        withAnimation(animated ? Motion.when(.snappy(duration: 0.25)) : nil) { offset = to }
        if to == 0, open == id { open = nil }
    }
}

extension View {
    func slideActions(id: String, open: Binding<String?>, _ actions: [SwipeAction]) -> some View {
        modifier(SwipeActions(id: id, open: open, actions: actions))
    }
}

/// Watches the window's scroll events for a horizontal trackpad slide that
/// starts over this view, and takes those (vertical scrolls go on to the list).
/// It never takes clicks.
struct ScrollSwipeCatcher: NSViewRepresentable {
    let onChange: (CGFloat) -> Void
    let onEnd: () -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ v: CatcherView, context: Context) {
        v.onChange = onChange
        v.onEnd = onEnd
    }
    static func dismantleNSView(_ v: CatcherView, coordinator: ()) { v.uninstall() }

    final class CatcherView: NSView {
        var onChange: (CGFloat) -> Void = { _ in }
        var onEnd: () -> Void = {}
        private var monitor: Any?
        private enum Axis { case undecided, horizontal, vertical }
        private var axis = Axis.undecided
        private var inside = false
        private var held = CGSize.zero

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { uninstall(); return }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in self?.handle(e) ?? e }
        }

        func uninstall() {
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
        }

        private func handle(_ e: NSEvent) -> NSEvent? {
            guard e.window === window, e.hasPreciseScrollingDeltas else { return e }
            // After a slide, the trackpad's coasting belongs to it too.
            if e.momentumPhase != [] { return axis == .horizontal ? nil : e }
            if e.phase.contains(.began) {
                inside = bounds.contains(convert(e.locationInWindow, from: nil))
                axis = .undecided
                held = .zero
            }
            guard inside else { return e }
            // Natural scrolling moves content with the fingers: the deltas are the fingers'.
            let dx = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
            let dy = e.scrollingDeltaY
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) {
                inside = false
                if axis == .horizontal { onEnd(); return nil }
                return e
            }
            switch axis {
            case .vertical:
                return e
            case .horizontal:
                onChange(dx)
                return nil
            case .undecided:
                held.width += dx
                held.height += abs(dy)
                guard abs(held.width) > 6 || held.height > 6 else { return e }
                if abs(held.width) > held.height * 1.5 {
                    axis = .horizontal
                    onChange(held.width)
                    return nil
                }
                axis = .vertical
                return e
            }
        }
    }
}
