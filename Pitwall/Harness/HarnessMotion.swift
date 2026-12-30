import SwiftUI

/// The harness motion budget (spec, "Motion"): fast, physical, never on text
/// you're reading. Everything here is off under Reduce Motion or with
/// animations turned off in Settings.
enum Motion {
    static var on: Bool { Prefs.shared.motion }
    /// The spec's ease-out, cubic-bezier(.2, .8, .2, 1).
    static func ease(_ duration: Double) -> Animation { .timingCurve(0.2, 0.8, 0.2, 1, duration: duration) }
    /// `animation`, or nothing when motion is off.
    static func when(_ animation: Animation) -> Animation? { on ? animation : nil }
}

/// A chat item fades in and rises 8 pt (280 ms) the first time it shows,
/// unless it was already there when the chat opened.
struct Arrive: ViewModifier {
    let id: String
    let session: HarnessSession
    var eligible = true
    @State private var shown = true

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 8)
            .onAppear {
                // Remembered on the session, so scrolling a lazy list doesn't replay it.
                guard eligible, Motion.on, session.arrived.insert(id).inserted else { return }
                shown = false
                withAnimation(Motion.ease(0.28)) { shown = true }
            }
    }
}

/// The slow, soft amber halo around something waiting for you (2.4 s loop).
struct NeedsHalo: ViewModifier {
    let active: Bool
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        content.overlay {
            if active && Motion.on {
                RoundedRectangle(cornerRadius: cornerRadius + 4, style: .continuous)
                    .strokeBorder(Color(ns: Theme.amber), lineWidth: 4)
                    .padding(-4)
                    .modifier(Pulse())
                    .allowsHitTesting(false)
            }
        }
    }

    /// Animates the opacity alone. Anything wider would catch the card being
    /// resized too, and swing the ring between its old and new width.
    private struct Pulse: ViewModifier {
        @State private var lit = false
        func body(content: Content) -> some View {
            content
                .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { $0.opacity(lit ? 0.2 : 0) }
                .onAppear { lit = true }
        }
    }
}

/// A disclosure chevron that turns 90° as its section opens.
struct Chevron: View {
    let open: Bool
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9))
            .rotationEffect(.degrees(open ? 90 : 0))
    }
}

/// The streaming caret: a block that blinks once a second.
struct Caret: View {
    var body: some View {
        if Motion.on {
            TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                block.opacity(Int(ctx.date.timeIntervalSinceReferenceDate * 2) % 2 == 0 ? 1 : 0)
            }
        } else {
            block
        }
    }

    private var block: some View {
        RoundedRectangle(cornerRadius: 1).fill(Color.secondary).frame(width: 7, height: 15)
    }
}

/// Keeps a chat pinned to its bottom while it grows, until you scroll up
/// yourself; scrolling back down pins it again. Growth and your scrolling are
/// told apart by whether the content's height changed (macOS 15; earlier
/// always follows).
struct StickToBottom: ViewModifier {
    @Binding var stuck: Bool
    let follow: () -> Void

    struct Geo: Equatable {
        var offset: CGFloat
        var content: CGFloat
        var container: CGFloat
        var nearBottom: Bool { offset + container >= content - 48 }
    }

    /// What moved the chat: the user, or rows changing height.
    private final class Cause {
        var scrolling = false
        var laidOut = Date.distantPast
        /// The heights of rows not drawn yet are guesses, so for a moment after
        /// a change (opening, resizing) SwiftUI moves the chat to correct them.
        var isLayout: Bool { !scrolling && Date().timeIntervalSince(laidOut) < 0.5 }
    }
    @State private var cause = Cause()

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: Geo.self) { g in
                Geo(offset: g.contentOffset.y, content: g.contentSize.height, container: g.containerSize.height)
            } action: { old, new in
                if new.content != old.content || new.container != old.container {
                    cause.laidOut = Date()
                    // Something arrived or grew (or the composer did): follow if pinned.
                    if stuck, !new.nearBottom { follow() }
                } else if new.offset != old.offset {
                    if stuck, !new.nearBottom, cause.isLayout { follow() } else { stuck = new.nearBottom }
                }
            }
            .onScrollPhaseChange { _, phase in
                cause.scrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            }
        } else {
            content
        }
    }
}

/// Reads earlier turns as the user scrolls up to the first one shown, and
/// keeps what they were reading in place.
struct LoadEarlier: ViewModifier {
    @ObservedObject var session: HarnessSession
    /// Scrolled up from the latest message.
    let reading: Bool
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        watched(content).onChange(of: session.items.first { $0.parent == nil }?.id) { old, _ in
            guard session.loaded, reading, let old, session.position(of: old) != nil else { return }
            proxy.scrollTo(old, anchor: .top)
        }
    }

    @ViewBuilder private func watched(_ content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y < 40
            } action: { _, top in
                if top, reading, session.loaded { session.loadOlder() }
            }
        } else {
            content
        }
    }
}

/// Stands for the turns that haven't been read yet, at the top of the chat.
struct EarlierMessages: View {
    @ObservedObject var session: HarnessSession

    var body: some View {
        Button { session.loadOlder() } label: {
            HStack(spacing: 6) {
                if session.loadingOlder { ProgressView().controlSize(.small) }
                Text(session.loadingOlder ? "Loading earlier messages…" : "Show earlier messages")
            }
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(session.loadingOlder)
    }
}

extension View {
    func arrive(_ id: String, in session: HarnessSession, eligible: Bool = true) -> some View {
        modifier(Arrive(id: id, session: session, eligible: eligible))
    }

    func needsHalo(_ active: Bool, cornerRadius: CGFloat = 12) -> some View {
        modifier(NeedsHalo(active: active, cornerRadius: cornerRadius))
    }
}

extension ChatItem {
    /// Whether it animates in. Replies and thinking stream in already, so they don't.
    var arrives: Bool {
        switch kind {
        case .assistant, .thinking: false
        default: true
        }
    }
}
