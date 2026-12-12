import SwiftUI

/// The strip above the composer while an agent works: what it's doing in
/// words, for how long, and how much it has written.
struct ActivityBar: View {
    let activity: Activity
    let tint: Color
    let tokens: Int
    var onTapWaiting: (() -> Void)?

    var body: some View {
        let waiting = activity.phase == .waiting
        HStack(spacing: 9) {
            ActivityGlyph(phase: activity.phase, tint: waiting ? Color(ns: Theme.amber) : tint)
                .frame(width: 14, height: 14)
            ShimmerText(text: activity.verb, active: !waiting)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(waiting ? Color(ns: Theme.amberText) : .primary)
                .fixedSize()
                .contentTransition(.opacity)
            if let d = activity.detail {
                Text(d)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .transition(.opacity)
            }
            Spacer(minLength: 8)
            HStack(spacing: 10) {
                if let since = activity.since { ElapsedText(since: since) }
                if tokens > 0 {
                    Text("↓ " + Self.tokens(tokens)).contentTransition(.numericText())
                }
            }
            .font(.system(size: 11)).monospacedDigit()
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { if waiting { onTapWaiting?() } }
        .animation(.easeOut(duration: 0.2), value: activity.verb)
        .accessibilityElement(children: .combine)
    }

    static func tokens(_ n: Int) -> String {
        n < 1000 ? "\(n) tokens" : String(format: "%.1fk tokens", Double(n) / 1000)
    }
}

/// Seconds since a moment, ticking once a second: "8s", "1m 12s".
struct ElapsedText: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(Self.format(ctx.date.timeIntervalSince(since)))
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }
}

/// A comet circling a faint ring while the agent works; a slow ripple when
/// it's waiting on you. Still frames when Reduce Motion is on.
struct ActivityGlyph: View {
    let phase: Activity.Phase
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { ctx in
            Canvas { g, size in
                let t = reduceMotion ? 0.3 : ctx.date.timeIntervalSinceReferenceDate
                let r = min(size.width, size.height) / 2
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                if phase == .waiting {
                    // Ripple out from a steady dot.
                    let p = (t / 1.6).truncatingRemainder(dividingBy: 1)
                    let rr = r * (0.35 + 0.65 * p)
                    g.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                             with: .color(tint.opacity(0.7 * (1 - p))), lineWidth: 1.5)
                    let d = r * 0.42
                    g.fill(Path(ellipseIn: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2)), with: .color(tint))
                    return
                }
                let ringR = r - 1.25
                g.stroke(Path(ellipseIn: CGRect(x: c.x - ringR, y: c.y - ringR, width: ringR * 2, height: ringR * 2)),
                         with: .color(tint.opacity(0.18)), lineWidth: 1.5)
                // Writing runs a little faster than thinking; tools in between.
                let period: Double = switch phase { case .writing: 0.8; case .tool: 1.0; default: 1.25 }
                let head = (t / period).truncatingRemainder(dividingBy: 1) * 2 * .pi - .pi / 2
                let tail = 2.0 // radians of trail
                let steps = 14
                for i in 0..<steps {
                    let f = Double(i) / Double(steps)
                    let a0 = head - tail * (1 - f)
                    let a1 = head - tail * (1 - f - 1.0 / Double(steps))
                    var seg = Path()
                    seg.addArc(center: c, radius: ringR, startAngle: .radians(a0), endAngle: .radians(a1), clockwise: false)
                    g.stroke(seg, with: .color(tint.opacity(f * f)), style: StrokeStyle(lineWidth: 1.5 + f * 0.6, lineCap: .round))
                }
                let hp = CGPoint(x: c.x + ringR * cos(head), y: c.y + ringR * sin(head))
                g.fill(Path(ellipseIn: CGRect(x: hp.x - 1.6, y: hp.y - 1.6, width: 3.2, height: 3.2)), with: .color(tint))
                // A breathing core.
                let breathe = 0.5 + 0.5 * sin(t * 2 * .pi / 1.6)
                let d = r * (0.18 + 0.08 * breathe)
                g.fill(Path(ellipseIn: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2)),
                       with: .color(tint.opacity(0.35 + 0.4 * breathe)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Text with a soft highlight sweeping across it.
struct ShimmerText: View {
    let text: String
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !active || reduceMotion {
            Text(text)
        } else {
            Text(text)
                .opacity(0.55)
                .overlay {
                    TimelineView(.animation) { ctx in
                        let p = (ctx.date.timeIntervalSinceReferenceDate / 1.6).truncatingRemainder(dividingBy: 1)
                        GeometryReader { geo in
                            let w = geo.size.width
                            let band = max(36, w * 0.6)
                            Text(text)
                                .frame(width: w, alignment: .leading)
                                .mask(alignment: .leading) {
                                    LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: band)
                                        .offset(x: -band + (w + band * 2) * p)
                                }
                        }
                    }
                }
        }
    }
}
