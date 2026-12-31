import AppKit
import SwiftUI
import ImageIO

/// All points are fractions of the oriented image, never coordinates in the sheet.
struct ImageMarkup {
    enum Tool: String, CaseIterable, Codable {
        case pen = "Draw", arrow = "Arrow", box = "Rectangle", oval = "Ellipse", highlight = "Highlight", text = "Text"

        var symbol: String {
            switch self {
            case .pen: "pencil.tip"
            case .arrow: "arrow.up.right"
            case .box: "rectangle"
            case .oval: "circle"
            case .highlight: "highlighter"
            case .text: "textformat"
            }
        }
    }

    enum Ink: String, CaseIterable, Codable {
        case red, orange, yellow, green, blue, white, black
        var color: Color {
            switch self {
            case .red: Color(red: 0.97, green: 0.16, blue: 0.23)
            case .orange: Color(red: 1, green: 0.55, blue: 0.08)
            case .yellow: Color(red: 1, green: 0.87, blue: 0.07)
            case .green: Color(red: 0.15, green: 0.83, blue: 0.46)
            case .blue: Color(red: 0.06, green: 0.38, blue: 1)
            case .white: .white
            case .black: .black
            }
        }
        var contrast: Color { [.red, .blue, .black].contains(self) ? .white : .black }
    }

    struct Mark: Equatable, Codable {
        var tool: Tool
        var ink: Ink
        var width: CGFloat
        var points: [CGPoint]
        var text = ""

        static func normalize(_ p: CGPoint, in size: CGSize) -> CGPoint {
            CGPoint(x: min(1, max(0, p.x / max(1, size.width))), y: min(1, max(0, p.y / max(1, size.height))))
        }

        func draw(in context: inout GraphicsContext, size: CGSize) {
            func scaled(_ point: CGPoint) -> CGPoint {
                CGPoint(x: point.x * size.width, y: point.y * size.height)
            }
            guard let first = points.first, let last = points.last else { return }
            let a = scaled(first), b = scaled(last)
            let w = width * max(size.width, size.height) / 800
            let bounds = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            var path = Path()
            switch tool {
            case .text:
                let font = min(w * 2 + max(size.width, size.height) / 80, min(size.width, size.height) / 5)
                let margin = font * 0.34
                let label = context.resolve(Text(verbatim: text).font(.system(size: font, weight: .semibold)).foregroundColor(ink.contrast))
                let measure = label.measure(in: CGSize(width: size.width - margin * 2, height: size.height - margin * 2))
                let box = CGRect(x: max(margin, min(b.x, size.width - measure.width - margin)),
                                 y: max(margin, min(b.y, size.height - measure.height - margin)),
                                 width: measure.width, height: measure.height)
                context.fill(Path(roundedRect: box.insetBy(dx: -margin, dy: -margin * 0.55), cornerRadius: margin),
                             with: .color(ink.color))
                context.draw(label, in: box)
                return
            case .box: path.addRect(bounds)
            case .oval: path.addEllipse(in: bounds)
            case .arrow:
                path.move(to: a)
                path.addLine(to: b)
                let angle = atan2(b.y - a.y, b.x - a.x)
                let length = min(w * 4.6, hypot(b.y - a.y, b.x - a.x) * 0.58)
                for direction in [angle - 0.53, angle + 0.53] {
                    path.move(to: b)
                    path.addLine(to: CGPoint(x: b.x - cos(direction) * length, y: b.y - sin(direction) * length))
                }
            case .pen, .highlight:
                path.move(to: a)
                for point in points.dropFirst() { path.addLine(to: scaled(point)) }
            }
            let high = tool == .highlight
            context.stroke(path, with: .color(ink.color.opacity(high ? 0.38 : 1)),
                           style: StrokeStyle(lineWidth: high ? w * 5 : w, lineCap: .round, lineJoin: .round))
        }
    }

    struct Document: Equatable, Codable {
        var marks: [Mark] = []
        var comments: [ImageComment] = []
        var isEmpty: Bool { marks.isEmpty && comments.isEmpty }
    }

    private(set) var document: Document
    private var past: [Document] = []
    private(set) var undone: [Document] = []
    var marks: [Mark] { document.marks }
    var comments: [ImageComment] { document.comments }
    var canUndo: Bool { !past.isEmpty }

    init(_ document: Document = .init()) { self.document = document }

    private mutating func update(_ edit: (inout Document) -> Void) {
        let previous = document
        edit(&document)
        guard document != previous else { return }
        past.append(previous)
        if past.count > 100 { past.removeFirst() }
        undone.removeAll()
    }

    mutating func add(_ mark: Mark) {
        guard !mark.points.isEmpty else { return }
        if mark.tool == .text {
            guard !mark.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        } else if mark.points.count < 2 { return }
        update { $0.marks.append(mark) }
    }

    mutating func put(_ comment: ImageComment) {
        var note = comment
        note.text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.text.isEmpty else { return }
        update { doc in
            if let index = doc.comments.firstIndex(where: { $0.id == note.id }) { doc.comments[index] = note }
            else { doc.comments.append(note) }
        }
    }

    mutating func removeComment(_ id: UUID) {
        update { $0.comments.removeAll { $0.id == id } }
    }

    mutating func undo() {
        guard let previous = past.popLast() else { return }
        undone.append(document)
        document = previous
    }

    mutating func redo() {
        guard let next = undone.popLast() else { return }
        past.append(document)
        document = next
    }

    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h),
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    @MainActor
    func render(_ original: CGImage) -> CGImage? {
        let size = CGSize(width: original.width, height: original.height)
        let renderer = ImageRenderer(content: MarkedImage(original: original, marks: marks)
            .overlay { CommentPins(comments: comments, size: size, exporting: true) }
            .frame(width: size.width, height: size.height))
        renderer.scale = 1
        return renderer.cgImage
    }

    static func save(_ image: CGImage, chat: String) -> URL? {
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return Attachments.importData(data, name: "Annotated.png", chat: chat)
    }
}

private struct MarkedImage: View {
    let original: CGImage
    let marks: [ImageMarkup.Mark]

    var body: some View {
        Image(decorative: original, scale: 1).resizable()
            .overlay {
                Canvas { context, size in
                    for mark in marks { mark.draw(in: &context, size: size) }
                }
            }.clipped()
    }
}

extension View {
    func annotateImage(_ selection: Binding<URL?>, chat: String, apply: @escaping (URL, URL) -> Void) -> some View {
        sheet(isPresented: Binding(get: { selection.wrappedValue != nil }, set: { if !$0 { selection.wrappedValue = nil } })) {
            if let url = selection.wrappedValue {
                MarkupSheet(url: url, chat: chat) { copy in
                    if let copy { apply(url, copy) }
                    selection.wrappedValue = nil
                }
            }
        }
    }
}

/// Lets a picture anywhere in a chat open for comments, which go to that chat's
/// message box. One object per pane, so passing it down redraws nothing.
final class ImageAnnotator: ObservableObject {
    @Published var url: URL?
}

extension EnvironmentValues {
    /// Nil where there's no message box to send comments from.
    @Entry var imageAnnotator: ImageAnnotator?
}

struct AnnotatesImages: ViewModifier {
    let chat: String
    let attach: ([URL]) -> Void
    @StateObject private var annotator = ImageAnnotator()

    func body(content: Content) -> some View {
        content.environment(\.imageAnnotator, annotator)
            .annotateImage($annotator.url, chat: chat) { _, copy in attach([copy]) }
    }
}

private struct ImageFrame: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct MarkupSheet: View {
    let url: URL
    let chat: String
    let finish: (URL?) -> Void
    @State private var commenting: Bool
    @State private var initial = ImageMarkup.Document()
    @State private var source: URL?
    @State private var from: String?
    @State private var editing: ImageComment?
    @State private var selection: ImageComment?
    @State private var hovered: UUID?
    @State private var original: CGImage?
    @State private var history = ImageMarkup()
    @State private var active: ImageMarkup.Mark?
    @State private var tool = ImageMarkup.Tool.arrow
    @State private var ink = ImageMarkup.Ink.red
    @State private var width: CGFloat = 3.5
    @State private var zoom: CGFloat = 1
    @State private var label = ""
    @State private var error: String?
    @State private var saving = false
    @FocusState private var writing: Bool

    init(url: URL, chat: String, commenting: Bool = true, finish: @escaping (URL?) -> Void) {
        self.url = url
        self.chat = chat
        self.finish = finish
        _commenting = State(initialValue: commenting)
    }

    private var hint: String {
        switch tool {
        case .arrow: "Drag toward the detail you want to point out."
        case .box, .oval: "Drag around a detail to outline it."
        case .pen: "Drag to draw on the image."
        case .highlight: "Drag over an area to highlight it."
        case .text: "Type a label, then click the image to place it."
        }
    }

    private var drawingTools: some View {
        HStack(spacing: 9) {
            Picker("Tool", selection: $tool) {
                ForEach(ImageMarkup.Tool.allCases, id: \.self) { option in
                    Image(systemName: option.symbol).help(option.rawValue).accessibilityLabel(option.rawValue).tag(option)
                }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 236)
            Divider().frame(height: 18)
            ForEach(ImageMarkup.Ink.allCases, id: \.self) { choice in
                Button { ink = choice } label: {
                    Circle().fill(choice.color).frame(width: 17, height: 17)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.18)))
                        .overlay { if ink == choice { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(choice.contrast) } }
                }.buttonStyle(.plain).help(choice.rawValue.capitalized)
                    .accessibilityLabel(choice.rawValue.capitalized).accessibilityAddTraits(ink == choice ? .isSelected : [])
            }
            Divider().frame(height: 18)
            Slider(value: $width, in: 1.5...8).frame(width: 68).controlSize(.small)
                .accessibilityLabel("Stroke width").help("Stroke width and text size")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Picker("Mode", selection: $commenting) {
                Label("Comment", systemImage: "text.bubble").tag(true)
                Label("Draw", systemImage: "pencil.tip").tag(false)
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            Divider().frame(height: 18)
            if commenting {
                Text("Click to comment or drag to select an area")
                    .foregroundStyle(.secondary).font(.callout)
            } else {
                drawingTools
            }
            Spacer(minLength: 0)
            Button { hovered = nil; history.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!history.canUndo).keyboardShortcut("z", modifiers: .command).help("Undo")
            Button { hovered = nil; history.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(history.undone.isEmpty).keyboardShortcut("z", modifiers: [.shift, .command]).help("Redo")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).frame(height: 44).disabled(editing != nil)
    }

    private func gesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { event in
                guard editing == nil else { return }
                if commenting {
                    selection = ImageComment(start: event.startLocation, end: event.location, size: size)
                    return
                }
                let start = ImageMarkup.Mark.normalize(event.startLocation, in: size)
                let point = ImageMarkup.Mark.normalize(event.location, in: size)
                if active == nil {
                    active = .init(tool: tool, ink: ink, width: width, points: [start], text: label)
                }
                if tool == .pen || tool == .highlight { active?.points.append(point) }
                else { active?.points = [start, point] }
            }
            .onEnded { event in
                defer { active = nil; selection = nil }
                guard editing == nil else { return }
                if commenting {
                    begin(ImageComment(start: event.startLocation, end: event.location, size: size))
                    return
                }
                guard var mark = active else { return }
                if tool == .text {
                    guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { writing = true; return }
                    mark.text = label
                    label = ""
                    writing = true
                } else if hypot(event.translation.width, event.translation.height) < 2 && mark.points.count <= 2 {
                    return
                }
                history.add(mark)
                error = nil
            }
    }

    private func begin(_ note: ImageComment) {
        hovered = nil
        editing = note
    }

    private var visibleComments: [ImageComment] {
        var comments = history.comments
        if let editing, !comments.contains(where: { $0.id == editing.id }) { comments.append(editing) }
        return comments
    }

    private func pins(in size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            if let selection, selection.isArea {
                let r = selection.rect(in: size)
                Rectangle().fill(.blue.opacity(0.10))
                    .overlay(Rectangle().strokeBorder(.blue, lineWidth: 1.5))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }
            CommentPins(comments: visibleComments, size: size, selected: editing?.id, hovered: hovered,
                        hover: { hovered = $0 }, edit: begin, move: { history.put($0) })
        }.allowsHitTesting(commenting && editing == nil && selection == nil)
    }

    @ViewBuilder
    private func floatingComment(in frame: CGRect, viewport: CGSize, pixels: CGSize) -> some View {
        if let note = editing ?? history.comments.first(where: { $0.id == hovered }) {
            let pin = note.pinCenter(in: frame.size, diameter: 25)
            let x = pin.x + frame.minX
            let w = min(286, max(1, viewport.width - 24))
            // Keep the selection visible while writing about it. Prefer the
            // outside of a region, then the space above or below it.
            let target = note.rect(in: frame.size).offsetBy(dx: frame.minX, dy: frame.minY)
            let left = min(target.minX - 12, x - 23)
            let right = max(target.maxX + 12, x + 23)
            let fitsLeft = left >= w + 12
            let fitsRight = right + w + 12 <= viewport.width
            let margin = min(viewport.height / 2, editing == nil ? 65 : 112)
            let pinY = frame.minY + pin.y
            let center = fitsLeft && (note.isArea || !fitsRight) ? left - w / 2 : right + w / 2
            let y = fitsLeft || fitsRight ? pinY :
                (target.midY > viewport.height / 2 ? min(target.minY, pinY) - margin : target.maxY + margin)
            let index = history.comments.firstIndex { $0.id == note.id }
            Group {
                if editing != nil {
                    ImageCommentEditor(note: note, number: (index ?? history.comments.count) + 1,
                                       pixels: pixels, existing: index != nil,
                                       save: { history.put($0); editing = nil },
                                       delete: { history.removeComment(note.id); editing = nil },
                                       cancel: { editing = nil })
                        .id(note.id)
                } else {
                    Text(verbatim: note.text).lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
            .frame(width: w).fixedSize(horizontal: false, vertical: true)
            // Vibrant text on a material can disappear over the image. The
            // editor and hover preview share an opaque surface in both modes.
            .foregroundStyle(Color(ns: Theme.text))
            .background {
                RoundedRectangle(cornerRadius: 13).fill(Color(ns: Theme.tile))
                    .shadow(color: .black.opacity(0.24), radius: 14, y: 5)
            }
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color(ns: Theme.text).opacity(0.16)))
            .position(x: max(w / 2 + 12, min(viewport.width - w / 2 - 12, center)),
                      y: max(margin, min(viewport.height - margin, y)))
            .allowsHitTesting(editing != nil)
        }
    }

    private func workspace(_ image: CGImage) -> some View {
        GeometryReader { geo in
            let pixels = CGSize(width: image.width, height: image.height)
            let aspect = pixels.width / pixels.height
            let w = max(1, min(geo.size.width - 32, (geo.size.height - 32) * aspect)) * zoom
            let size = CGSize(width: w, height: w / aspect)
            ScrollView([.horizontal, .vertical]) {
                MarkedImage(original: image, marks: history.marks + (active.map { [$0] } ?? []))
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .gesture(gesture(size))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                    .overlay { pins(in: size) }
                    .anchorPreference(key: ImageFrame.self, value: .bounds) { $0 }
                    .padding(16)
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
            .overlayPreferenceValue(ImageFrame.self) { anchor in
                GeometryReader { proxy in
                    if let anchor {
                        floatingComment(in: proxy[anchor], viewport: proxy.size, pixels: pixels)
                    }
                }
            }
        }
    }

    private func load() async {
        let (file, image, document, path) = await Task.detached(priority: .userInitiated) { [url] in
            let feedback = ImageFeedback.read(url)
            guard let feedback else {
                // A file of the agent's, by its own path: that's what it would change.
                let from = Attachments.isOurs(url.path) == nil ? url.path : nil
                return (Optional(url), ImageMarkup.load(url), ImageMarkup.Document(), from)
            }
            let file = feedback.original(for: url)
            return (file, file.flatMap(ImageMarkup.load), feedback.document, feedback.from)
        }.value
        guard !Task.isCancelled else { return }
        initial = document
        history = ImageMarkup(document)
        source = file
        from = path
        original = image
        if image == nil { error = "The original image couldn’t be opened." }
    }

    private func save() {
        guard let original, let source, !saving, editing == nil else { return }
        saving = true
        Task { @MainActor in
            guard let image = history.render(original) else {
                saving = false
                error = "Couldn’t render this image."
                return
            }
            let result = await Task.detached(priority: .userInitiated) { [chat, from, document = history.document] in
                ImageFeedback.save(image, source: source, from: from, document: document, chat: chat)
            }.value
            saving = false
            if let result { finish(result) }
            else { error = "Couldn’t save this image. Check disk space and try again." }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Image feedback").font(.headline)
            Text(AttachmentStrip.displayName((source ?? url).path)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            if !history.comments.isEmpty {
                Menu {
                    ForEach(Array(history.comments.enumerated()), id: \.element.id) { index, note in
                        Button {
                            commenting = true
                            zoom = 1
                            begin(note)
                        } label: {
                            Text(verbatim: "\(index + 1)   " + String(note.text.prefix(60)))
                        }
                    }
                } label: {
                    Label(history.comments.count == 1 ? "1 comment" : "\(history.comments.count) comments", systemImage: "text.bubble")
                }.menuStyle(.borderlessButton).fixedSize().disabled(editing != nil).help("Review comments")
                Divider().frame(height: 15)
            }
            Button { zoom = max(1, zoom - 0.5) } label: { Image(systemName: "minus.magnifyingglass") }.disabled(zoom <= 1)
            Button(zoom == 1 ? "Fit" : "\(Int(zoom * 100))%") { zoom = 1 }.frame(width: 42)
            Button { zoom = min(4, zoom + 0.5) } label: { Image(systemName: "plus.magnifyingglass") }.disabled(zoom >= 4)
        }.buttonStyle(.borderless).padding(.horizontal, 16).frame(height: 40)
    }

    private var status: String {
        if let error { return error }
        if saving { return "Saving copy…" }
        if editing != nil { return "Return to save    Shift Return for a new line    Esc to cancel" }
        if !commenting { return hint }
        if history.comments.isEmpty { return "Your agent will get the image and your comments." }
        return "Click a pin to edit or drag it to move."
    }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 800)
        VStack(spacing: 0) {
            header
            Divider()
            toolbar
            if !commenting && tool == .text {
                TextField("Type a label, then click to place it", text: $label)
                    .textFieldStyle(.roundedBorder).focused($writing)
                    .padding(.horizontal, 16).padding(.bottom, 10).onAppear { writing = true }
            }
            Divider()
            ZStack {
                Color.primary.opacity(0.06)
                if let original { workspace(original) }
                else if error == nil { ProgressView().controlSize(.small) }
                else { Image(systemName: "photo.badge.exclamationmark").font(.largeTitle).foregroundStyle(.secondary) }
            }
            Divider()
            HStack(spacing: 12) {
                if saving { ProgressView().controlSize(.small) }
                Text(status).font(.callout).foregroundStyle(error == nil ? Color.secondary : Color.red)
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(editing == nil ? .cancelAction : nil)
                Button(history.comments.isEmpty ? "Use copy" : "Attach feedback", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut(editing == nil ? .defaultAction : nil)
                    .disabled(history.document == initial || (!commenting && tool == .text && !label.isEmpty))
            }.padding(15).disabled(editing != nil)
        }
        .frame(width: max(830, min(1020, screen.width - 64)), height: max(410, min(720, screen.height - 112)))
        .disabled(saving).interactiveDismissDisabled(saving || editing != nil)
        .task { await load() }
    }
}

private struct ImageCommentEditor: View {
    let note: ImageComment
    let number: Int
    let pixels: CGSize
    let existing: Bool
    let save: (ImageComment) -> Void
    let delete: () -> Void
    let cancel: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard !empty else { return }
        var updated = note
        updated.text = text
        save(updated)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                CommentNumber(number: number, diameter: 20)
                Text(note.location(in: pixels))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(ns: Theme.text2))
                Spacer()
                if existing {
                    Button(role: .destructive, action: delete) { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(Color(ns: Theme.red)).help("Delete comment")
                }
            }
            TextField("Comment", text: $text, prompt: Text("Leave a comment…").foregroundColor(Color(ns: Theme.text2)), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(2...5).focused($focused)
                .font(.system(size: 14)).foregroundStyle(Color(ns: Theme.text))
                .padding(9)
                .background(Color(ns: Theme.sidebarFill), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color(ns: focused ? Theme.blue : Theme.hairline), lineWidth: focused ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
                .onSubmit(submit)
                .onKeyPress(keys: [.return], phases: .down) { key in
                    guard !key.modifiers.contains(.shift) else { return .ignored }
                    submit()
                    return .handled
                }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction).buttonStyle(CommentButtonStyle())
                Button(existing ? "Save" : "Add comment", action: submit)
                    .keyboardShortcut(.defaultAction).buttonStyle(CommentButtonStyle(primary: true)).disabled(empty)
            }
        }
        .padding(13)
        .onAppear { text = note.text; focused = true }
    }
}

private struct CommentButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let fill = primary && enabled ? Color(ns: Theme.hex(0x2563EB)) : Color(ns: Theme.pill)
        let text = enabled ? (primary ? Color.white : Color(ns: Theme.text)) : Color(ns: Theme.text2)
        configuration.label.font(.system(size: 12, weight: .medium))
            .foregroundStyle(text)
            .padding(.horizontal, 11).frame(height: 27)
            .background(primary || configuration.isPressed ? fill : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .brightness(configuration.isPressed && primary ? -0.08 : 0)
            .contentShape(Rectangle())
    }
}
