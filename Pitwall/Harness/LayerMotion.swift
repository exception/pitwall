import AppKit
import QuartzCore
import SwiftUI

// Continuous motion as Core Animation. A SwiftUI TimelineView(.animation)
// re-runs its body and lays out the whole hosting view every display frame,
// which kept the main thread ~90% busy with a few spinners on screen. Layer
// animations run in the render server and cost the main thread nothing.

/// Base for small animated layer views: flipped (y down, like SwiftUI),
/// re-resolves colors on appearance changes and restarts its animations
/// whenever it's put back in a window.
class MotionLayerView: NSView {
    var reduceMotion = false { didSet { if reduceMotion != oldValue { rebuild() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var builtSize = CGSize.zero
    // SwiftUI resizes this without always asking for layout; only a new size
    // needs new layers.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sizeChanged()
    }
    override func layout() {
        super.layout()
        sizeChanged()
    }
    private func sizeChanged() {
        if bounds.size != builtSize { builtSize = bounds.size; rebuild() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { rebuild() }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    /// Lays out sublayers for the current bounds and (re)adds the animations.
    func rebuild() {}

    func cg(_ c: NSColor, alpha: CGFloat = 1) -> CGColor {
        var out = c.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { out = c.withAlphaComponent(c.alphaComponent * alpha).cgColor }
        return out
    }

    static func forever(_ key: String, from: Any, to: Any, duration: Double, autoreverses: Bool = false,
                        timing: CAMediaTimingFunctionName = .linear) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.repeatCount = .infinity
        a.autoreverses = autoreverses
        a.timingFunction = CAMediaTimingFunction(name: timing)
        a.isRemovedOnCompletion = false
        // Start mid-cycle so neighbors don't all tick in lockstep.
        a.beginTime = CACurrentMediaTime() - Double.random(in: 0..<duration)
        return a
    }
}

// MARK: Activity glyph

/// A comet circling a faint ring while the agent works; a slow ripple when it's waiting on you.
final class ActivityGlyphView: MotionLayerView {
    var phase: Activity.Phase = .thinking { didSet { if phase != oldValue { rebuild() } } }
    var tint: NSColor = .systemBlue { didSet { if tint != oldValue { rebuild() } } }

    override func rebuild() {
        guard let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let r = min(size.width, size.height) / 2
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let circle = { (rad: CGFloat) in CGPath(ellipseIn: CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2), transform: nil) }

        if phase == .waiting {
            // Ripple out from a steady dot.
            let ripple = CAShapeLayer()
            ripple.fillColor = nil
            ripple.strokeColor = cg(tint, alpha: 0.7)
            ripple.lineWidth = 1.5
            ripple.path = circle(r * 0.75)
            ripple.opacity = 0.35
            root.addSublayer(ripple)
            let dot = CAShapeLayer()
            dot.fillColor = cg(tint)
            dot.path = circle(r * 0.42)
            root.addSublayer(dot)
            if !reduceMotion {
                let grow = Self.forever("path", from: circle(r * 0.35), to: circle(r), duration: 1.6)
                let fade = Self.forever("opacity", from: 1, to: 0, duration: 1.6)
                fade.beginTime = grow.beginTime
                ripple.add(grow, forKey: "grow")
                ripple.add(fade, forKey: "fade")
            }
            return
        }

        let ringR = r - 1.25
        let ring = CAShapeLayer()
        ring.fillColor = nil
        ring.strokeColor = cg(tint, alpha: 0.18)
        ring.lineWidth = 1.5
        ring.path = circle(ringR)
        root.addSublayer(ring)

        // The comet: head at angle 0 of a layer that spins. Its trail is
        // static segments fading in behind it.
        let comet = CALayer()
        comet.frame = CGRect(origin: .zero, size: size)
        root.addSublayer(comet)
        let tail = 2.0, steps = 14
        for i in 0..<steps {
            let f = Double(i) / Double(steps)
            let a0 = -tail * (1 - f)
            let a1 = -tail * (1 - f - 1.0 / Double(steps))
            let seg = CGMutablePath()
            seg.addArc(center: c, radius: ringR, startAngle: a0, endAngle: a1, clockwise: false)
            let s = CAShapeLayer()
            s.path = seg
            s.fillColor = nil
            s.strokeColor = cg(tint, alpha: f * f)
            s.lineWidth = 1.5 + f * 0.6
            s.lineCap = .round
            comet.addSublayer(s)
        }
        let head = CAShapeLayer()
        head.fillColor = cg(tint)
        head.path = CGPath(ellipseIn: CGRect(x: c.x + ringR - 1.6, y: c.y - 1.6, width: 3.2, height: 3.2), transform: nil)
        comet.addSublayer(head)

        // A breathing core.
        let core = CAShapeLayer()
        core.frame = CGRect(origin: .zero, size: size)
        core.fillColor = cg(tint)
        core.path = circle(r * 0.26)
        core.opacity = 0.6
        root.addSublayer(core)

        // Writing runs a little faster than thinking; tools in between.
        let period: Double = switch phase { case .writing: 0.8; case .tool: 1.0; default: 1.25 }
        let start = -Double.pi / 2
        if reduceMotion {
            comet.setAffineTransform(CGAffineTransform(rotationAngle: start + 0.3 / period * 2 * .pi))
        } else {
            comet.add(Self.forever("transform.rotation.z", from: start, to: start + 2 * .pi, duration: period), forKey: "spin")
            let breathe = Self.forever("transform.scale", from: 0.18 / 0.26, to: 1, duration: 0.8, autoreverses: true, timing: .easeInEaseOut)
            let glow = Self.forever("opacity", from: 0.35, to: 0.75, duration: 0.8, autoreverses: true, timing: .easeInEaseOut)
            glow.beginTime = breathe.beginTime
            core.add(breathe, forKey: "breathe")
            core.add(glow, forKey: "glow")
        }
    }
}

struct ActivityGlyphLayer: NSViewRepresentable {
    let phase: Activity.Phase
    let tint: NSColor
    let reduceMotion: Bool

    func makeNSView(context: Context) -> ActivityGlyphView { update(ActivityGlyphView()) }
    func updateNSView(_ v: ActivityGlyphView, context: Context) { _ = update(v) }
    private func update(_ v: ActivityGlyphView) -> ActivityGlyphView {
        v.phase = phase
        v.tint = tint
        v.reduceMotion = reduceMotion
        return v
    }
}

// MARK: Shimmer

/// Text drawn twice: dimmed, and full strength under a soft band that sweeps across.
final class ShimmerTextView: MotionLayerView {
    var text = "" { didSet { if text != oldValue { rebuild() } } }
    var font: NSFont = .systemFont(ofSize: 12) { didSet { if font != oldValue { rebuild() } } }
    var color: NSColor = .labelColor { didSet { if color != oldValue { rebuild() } } }

    /// The text drawn by AppKit into a layer: same metrics as SwiftUI's Text
    /// (CATextLayer sets the system font a touch wider and truncates early).
    private func textLayer(alpha: CGFloat) -> CALayer {
        let t = CALayer()
        t.frame = bounds
        let scale = window?.backingScaleFactor ?? 2
        t.contentsScale = scale
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        // Resolve the color now: the image draws lazily, outside this appearance.
        let ink = NSColor(cgColor: cg(color, alpha: alpha)) ?? color
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink, .paragraphStyle: para]
        let text = text
        let image = NSImage(size: bounds.size, flipped: true) { r in
            (text as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
            return true
        }
        t.contents = image.layerContents(forContentsScale: scale)
        return t
    }

    override func rebuild() {
        guard let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        guard bounds.width > 0, bounds.height > 0 else { return }
        root.addSublayer(textLayer(alpha: 0.55))
        guard !reduceMotion else { return }
        let bright = textLayer(alpha: 1)
        let w = bounds.width
        let band = max(36, w * 0.6)
        let mask = CAGradientLayer()
        mask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.frame = CGRect(x: -band, y: 0, width: band, height: bounds.height)
        mask.add(Self.forever("position.x", from: -band / 2, to: w + band * 1.5, duration: 1.6), forKey: "sweep")
        bright.mask = mask
        root.addSublayer(bright)
    }
}

struct ShimmerTextLayer: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: NSColor
    let reduceMotion: Bool

    func makeNSView(context: Context) -> ShimmerTextView { update(ShimmerTextView()) }
    func updateNSView(_ v: ShimmerTextView, context: Context) { _ = update(v) }
    private func update(_ v: ShimmerTextView) -> ShimmerTextView {
        v.text = text
        v.font = font
        v.color = color
        v.reduceMotion = reduceMotion
        return v
    }
}
