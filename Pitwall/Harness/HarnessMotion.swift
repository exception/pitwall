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
                    .phaseAnimator([0.0, 0.2]) { ring, opacity in
                        ring.opacity(opacity)
                    } animation: { _ in .easeInOut(duration: 1.2) }
                    .allowsHitTesting(false)
            }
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

/// Tracks whether a scroll view sits at its bottom, so a streaming reply only
/// follows when you were already there (macOS 15; earlier always follows).
struct BottomTracker: ViewModifier {
    @Binding var atBottom: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 48
            } action: { _, now in
                atBottom = now
            }
        } else {
            content
        }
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
