import SwiftUI

/// Keys a composer handles itself, before they edit the text.
enum ComposerKey { case enter, commandEnter, tab, escape, up, down, dictate, dictateEnd }

/// The composer's text: a plain string that draws "@Astra" as a chip with its
/// logo. SwiftUI's TextField can't draw inside its text, so this is an NSTextView.
struct ComposerField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var lines: ClosedRange<Int> = 1...10
    var font: NSFont = .systemFont(ofSize: 14)
    var color: NSColor = .labelColor
    var label: String
    var caret: (Int) -> Void = { _ in }
    /// Returns whether it took the key.
    var onKey: (ComposerKey) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage(), layout = ChipLayout()
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.delegate = context.coordinator
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        let tv = ComposerTextView(frame: .zero, textContainer: container)
        tv.textContainerInset = NSSize(width: 0, height: ComposerTextView.inset)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.delegate = context.coordinator
        tv.coordinator = context.coordinator
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.documentView = tv
        tv.string = text
        context.coordinator.restyle(tv)
        tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        guard let tv = scroll.documentView as? ComposerTextView else { return }
        let restyle = c.parent.font != font || c.parent.color != color
        c.parent = self
        tv.setAccessibilityLabel(label)
        if tv.string != text, !tv.hasMarkedText() { c.replace(text, in: tv) } else if restyle { c.restyle(tv) }
        // Only a change to true moves focus: a stale true must not steal it back.
        if focused != c.wanted {
            c.wanted = focused
            if focused { tv.takeFocus() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite, let tv = scroll.documentView as? ComposerTextView else { return nil }
        let line = tv.layoutManager!.defaultLineHeight(for: font) + Coordinator.lineSpacing
        let pad = ComposerTextView.inset * 2
        return CGSize(width: width, height: min(max(tv.height(width: width), line * CGFloat(lines.lowerBound) + pad),
                                                line * CGFloat(lines.upperBound) + pad))
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSLayoutManagerDelegate {
        static let lineSpacing: CGFloat = 2
        var parent: ComposerField
        var wanted = false
        private(set) var mentions: [(range: NSRange, mention: ModelMention)] = []
        private let undo = UndoManager()

        init(_ p: ComposerField) { parent = p }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        /// Text set from outside (a completion, dictation, an earlier prompt, a sent
        /// draft): change only what differs, so undo and the caret stay right.
        func replace(_ new: String, in tv: NSTextView) {
            let a = tv.string as NSString, b = new as NSString
            let atEnd = NSMaxRange(tv.selectedRange()) >= a.length
            var head = 0
            while head < min(a.length, b.length), a.character(at: head) == b.character(at: head) { head += 1 }
            var tail = 0
            while tail < min(a.length, b.length) - head, a.character(at: a.length - 1 - tail) == b.character(at: b.length - 1 - tail) { tail += 1 }
            // Never cut an emoji in half.
            if head > 0, UTF16.isLeadSurrogate(a.character(at: head - 1)) { head -= 1 }
            if tail > 0, UTF16.isTrailSurrogate(a.character(at: a.length - tail)) { tail -= 1 }
            let old = NSRange(location: head, length: a.length - tail - head)
            let put = b.substring(with: NSRange(location: head, length: b.length - tail - head))
            guard tv.shouldChangeText(in: old, replacementString: put) else { return }
            tv.textStorage?.replaceCharacters(in: old, with: put)
            tv.didChangeText()
            tv.setSelectedRange(NSRange(location: atEnd ? b.length : b.length - tail, length: 0))
            tv.scrollRangeToVisible(tv.selectedRange())
        }

        func restyle(_ tv: NSTextView) {
            guard let s = tv.textStorage, !tv.hasMarkedText() else { return }
            let para = NSMutableParagraphStyle()
            para.lineSpacing = Self.lineSpacing
            let base: [NSAttributedString.Key: Any] = [.font: parent.font, .foregroundColor: parent.color, .paragraphStyle: para]
            mentions = ModelMention.find(in: s.string)
            s.beginEditing()
            s.setAttributes(base, range: NSRange(location: 0, length: s.length))
            let at = ("@" as NSString).size(withAttributes: [.font: parent.font]).width
            for (r, _) in mentions {
                // The "@" makes room for the logo drawn over it.
                s.addAttributes([.foregroundColor: NSColor.clear, .kern: ChipLayout.lead - at], range: NSRange(location: r.location, length: 1))
                s.addAttribute(.kern, value: ChipLayout.trail, range: NSRange(location: NSMaxRange(r) - 1, length: 1))
            }
            s.endEditing()
            tv.typingAttributes = base
            tv.insertionPointColor = parent.color
            (tv.layoutManager as? ChipLayout)?.chips = mentions.map { ($0.range, $0.mention.engine) }
            tv.needsDisplay = true
        }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            restyle(tv)
            // Right away: a redraw before the draft has it would put the old text back.
            // (`replace` runs inside one, but there the draft already matches.)
            if parent.text != tv.string { parent.text = tv.string }
        }

        func textViewDidChangeSelection(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            let at = NSMaxRange(tv.selectedRange())
            DispatchQueue.main.async { [self] in parent.caret(at) }
        }

        /// The caret steps over a chip instead of into it.
        func textView(_ tv: NSTextView, willChangeSelectionFromCharacterRange old: NSRange, toCharacterRange new: NSRange) -> NSRange {
            guard new.length == 0, let r = mentions.first(where: { $0.range.location < new.location && new.location < NSMaxRange($0.range) })?.range,
                  NSMaxRange(r) <= (tv.string as NSString).length else { return new }
            let end = NSMaxRange(r)
            let to = old.location == r.location ? end : old.location == end ? r.location
                : new.location - r.location < end - new.location ? r.location : end
            return NSRange(location: to, length: 0)
        }

        func layoutManager(_ l: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt i: Int) -> Bool {
            !mentions.contains { $0.range.location < i && i < NSMaxRange($0.range) }
        }

        func focusChanged(_ on: Bool) {
            DispatchQueue.main.async { [self] in
                wanted = on
                if parent.focused != on { parent.focused = on }
            }
        }
    }
}

final class ComposerTextView: NSTextView {
    static let inset: CGFloat = 2
    weak var coordinator: ComposerField.Coordinator?
    private var focusOnArrival = false

    func takeFocus() {
        guard let window else { focusOnArrival = true; return }
        guard window.firstResponder !== self else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.coordinator?.wanted == true else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, focusOnArrival { focusOnArrival = false; takeFocus() }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { coordinator?.focusChanged(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { coordinator?.focusChanged(false) }
        return ok
    }

    func height(width: CGFloat) -> CGFloat {
        guard let l = layoutManager, let c = textContainer else { return 0 }
        let real = c.size
        if real.width != width { c.size = NSSize(width: width, height: .greatestFiniteMagnitude) }
        l.ensureLayout(for: c)
        let h = max(l.usedRect(for: c).maxY, l.extraLineFragmentRect.maxY)
        if real.width != width { c.size = real }
        return ceil(h) + Self.inset * 2
    }

    // MARK: Keys

    private func take(_ k: ComposerKey) -> Bool { coordinator?.parent.onKey(k) ?? false }

    override func keyDown(with e: NSEvent) {
        let mods = e.modifierFlags.intersection([.shift, .command, .option, .control])
        // An input method composing text owns ⏎, the arrows and esc.
        if !hasMarkedText(), let ch = e.charactersIgnoringModifiers?.unicodeScalars.first {
            switch Int(ch.value) {
            case 13, 3:
                if mods.contains(.shift) || mods.contains(.option) { insertNewlineIgnoringFieldEditor(nil); return }
                if take(mods.contains(.command) ? .commandEnter : .enter) { return }
            case 9 where mods.isEmpty: if take(.tab) { return }
            case 27 where mods.isEmpty: if take(.escape) { return }
            case NSUpArrowFunctionKey where mods.isEmpty: if take(.up) { return }
            case NSDownArrowFunctionKey where mods.isEmpty: if take(.down) { return }
            case 32 where mods == .option:
                if e.isARepeat || take(.dictate) { return }
            default: break
            }
        }
        super.keyDown(with: e)
    }

    override func keyUp(with e: NSEvent) {
        if e.charactersIgnoringModifiers?.contains(where: { $0 == " " || $0 == "\u{00A0}" }) == true, take(.dictateEnd) { return }
        super.keyUp(with: e)
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if window?.firstResponder === self, !hasMarkedText(), e.modifierFlags.contains(.command),
           e.charactersIgnoringModifiers == "\r", take(.commandEnter) { return true }
        return super.performKeyEquivalent(with: e)
    }

    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }
    /// NSTextView would open its word completions.
    override func cancelOperation(_ sender: Any?) { nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender) }

    /// ⌫ right after a chip removes all of it.
    override func deleteBackward(_ sender: Any?) {
        let s = selectedRange()
        if s.length == 0, let r = coordinator?.mentions.first(where: { NSMaxRange($0.range) == s.location })?.range {
            insertText("", replacementRange: r)
        } else { super.deleteBackward(sender) }
    }
}

/// Draws the chips behind the text and their logos in the "@"'s place.
final class ChipLayout: NSLayoutManager {
    static let lead: CGFloat = 23, trail: CGFloat = 6
    var chips: [(range: NSRange, engine: EngineKind)] = []

    override func drawBackground(forGlyphRange shown: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: shown, at: origin)
        guard let c = textContainers.first, let length = textStorage?.length else { return }
        for (range, engine) in chips where NSMaxRange(range) <= length {
            let g = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard NSIntersectionRange(g, shown).length > 0 else { continue }
            let r = boundingRect(forGlyphRange: g, in: c).offsetBy(dx: origin.x, dy: origin.y)
            // Centred on the capitals, not the line: a line has more room above its letters than below.
            let font = textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 14)
            let baseline = lineFragmentRect(forGlyphAt: g.location, effectiveRange: nil).minY + location(forGlyphAt: g.location).y + origin.y
            let middle = baseline - font.capHeight / 2
            let high = ceil(font.pointSize * 1.32)
            let box = NSRect(x: r.minX + 0.5, y: middle - high / 2, width: r.width - 1, height: high)
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            let side: CGFloat = 13
            let spot = NSRect(x: box.minX + 5.5, y: middle - side / 2, width: side, height: side)
            let logo = ModelMention.logo(engine)
            if engine == .codex {
                NSImage(size: spot.size, flipped: false) { b in
                    logo.draw(in: b)
                    NSColor.labelColor.set()
                    b.fill(using: .sourceAtop)
                    return true
                }.draw(in: spot, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                logo.draw(in: spot, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }
}
