import SwiftUI
import AppKit

/// A point or rectangle in the original, oriented image. Display zoom and
/// scroll position never enter the saved document or the provider prompt.
struct ImageComment: Codable, Equatable, Identifiable {
    var id = UUID()
    var bounds: CGRect
    var text = ""
    var isArea: Bool { bounds.width > 0 && bounds.height > 0 }

    init(start: CGPoint, end: CGPoint, size: CGSize, text: String = "") {
        let a = ImageMarkup.Mark.normalize(start, in: size)
        let b = ImageMarkup.Mark.normalize(end, in: size)
        if abs(start.x - end.x) >= 5 && abs(start.y - end.y) >= 5 {
            bounds = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        } else {
            bounds = CGRect(origin: a, size: .zero)
        }
        self.text = text
    }

    func rect(in size: CGSize) -> CGRect {
        CGRect(x: bounds.minX * size.width, y: bounds.minY * size.height,
               width: bounds.width * size.width, height: bounds.height * size.height)
    }

    func translated(by delta: CGSize, in size: CGSize) -> Self {
        var moved = self
        moved.bounds.origin.x = min(1 - bounds.width, max(0, bounds.minX + delta.width / max(size.width, 1)))
        moved.bounds.origin.y = min(1 - bounds.height, max(0, bounds.minY + delta.height / max(size.height, 1)))
        return moved
    }

    func location(in size: CGSize) -> String {
        let r = rect(in: size)
        let x = max(0, min(Int(size.width) - 1, Int(r.minX.rounded())))
        let y = max(0, min(Int(size.height) - 1, Int(r.minY.rounded())))
        if !isArea { return "Point (\(x), \(y))" }
        return "Area (\(x), \(y)) to (\(min(Int(size.width), Int(r.maxX.rounded()))), \(min(Int(size.height), Int(r.maxY.rounded()))))"
    }

    func pinCenter(in size: CGSize, diameter: CGFloat) -> CGPoint {
        let point = rect(in: size).origin
        let margin = diameter * 0.55
        let dx = point.x + diameter * 1.25 > size.width ? -0.68 : 0.68
        let dy = point.y < diameter * 1.25 ? 0.68 : -0.68
        return CGPoint(x: max(margin, min(size.width - margin, point.x + diameter * dx)),
                       y: max(margin, min(size.height - margin, point.y + diameter * dy)))
    }
}

/// One immutable local edit document per exported PNG. Reopening a copy starts
/// from the original so moving a pin never leaves the old number in the image.
struct ImageFeedback: Codable {
    let source: String
    /// Where the agent has the picture, when it wasn't one of the chat's attachments.
    var from: String?
    let size: CGSize
    let document: ImageMarkup.Document

    static func read(_ url: URL) -> ImageFeedback? {
        guard url.lastPathComponent.hasSuffix("-Annotated.png"),
              let file = Attachments.isOurs(url.path),
              let metadata = Attachments.isOurs(file.appendingPathExtension("feedback.json").path),
              metadata.deletingLastPathComponent() == file.deletingLastPathComponent(),
              let data = try? Data(contentsOf: metadata),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.size.width > 0, value.size.height > 0, value.size.width <= 1_000_000, value.size.height <= 1_000_000,
              value.source == (value.source as NSString).lastPathComponent,
              Attachments.isImage(value.source),
              Set(value.document.comments.map(\.id)).count == value.document.comments.count,
              value.document.comments.allSatisfy({ note in
                  note.bounds.minX >= 0 && note.bounds.minY >= 0 &&
                  note.bounds.maxX <= 1.000001 && note.bounds.maxY <= 1.000001
              }) else { return nil }
        return value
    }

    func original(for copy: URL) -> URL? {
        let dir = copy.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard let file = Attachments.isOurs(dir.appendingPathComponent(source).path),
              file.deletingLastPathComponent().path == dir.path else { return nil }
        return file
    }

    func prompt(attachment: Int, filename: String) -> String? {
        guard !document.comments.isEmpty || from != nil && !document.marks.isEmpty else { return nil }
        let title = "Feedback on attachment \(attachment) (\(filename), \(Int(size.width))×\(Int(size.height)) px, origin at top left)" + (from.map { ", a marked copy of \($0)" } ?? "")
        return ([title] + document.comments.enumerated().map { i, comment in
            "#\(i + 1)  \(comment.location(in: size))  \(comment.text)"
        }).joined(separator: "\n")
    }

    static func save(_ image: CGImage, source: URL, from: String? = nil, document: ImageMarkup.Document, chat: String) -> URL? {
        let directory = Attachments.folder(chat: chat).standardizedFileURL.resolvingSymlinksInPath()
        let file = source.standardizedFileURL.resolvingSymlinksInPath()
        let base = file.deletingLastPathComponent().path == directory.path ? file : Attachments.importFile(file, chat: chat)
        guard let base, let result = ImageMarkup.save(image, chat: chat) else { return nil }
        let feedback = Self(source: base.lastPathComponent, from: from, size: CGSize(width: image.width, height: image.height),
                            document: document)
        do {
            try JSONEncoder().encode(feedback).write(to: result.appendingPathExtension("feedback.json"), options: .atomic)
            return result
        } catch {
            try? FileManager.default.removeItem(at: result)
            return nil
        }
    }
}

struct CommentNumber: View {
    let number: Int
    var diameter: CGFloat = 22
    var selected = false

    var body: some View {
        Text(String(number))
            .font(.system(size: diameter * 0.52, weight: .bold, design: .rounded))
            .lineLimit(1).minimumScaleFactor(0.48).foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(Color(red: 0.12, green: 0.39, blue: 0.96)))
            .overlay(Circle().strokeBorder(.white, lineWidth: diameter * 0.065))
            .background(Circle().fill(Color.blue.opacity(selected ? 0.24 : 0)).padding(-4))
            .shadow(color: .black.opacity(0.23), radius: diameter * 0.10, y: diameter * 0.05)
    }
}

/// Shared by the live editor and the PNG. A small leader ends exactly at
/// the click, keeping the numbered badge off the detail being discussed.
struct CommentPins: View {
    let comments: [ImageComment]
    let size: CGSize
    var exporting = false
    var selected: UUID?
    var hovered: UUID?
    var hover: (UUID?) -> Void = { _ in }
    var edit: (ImageComment) -> Void = { _ in }
    var move: (ImageComment) -> Void = { _ in }
    @State private var moving: ImageComment?

    private var diameter: CGFloat {
        if !exporting { return 25 }
        return max(3, min(max(size.width, size.height) / 32, min(size.width, size.height) / 5))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(comments.enumerated()), id: \.element.id) { index, saved in
                let note = moving.flatMap { $0.id == saved.id ? $0 : nil } ?? saved
                let center = note.pinCenter(in: size, diameter: diameter)
                let rect = note.rect(in: size)
                let active = !exporting && (selected == saved.id || hovered == saved.id)
                let line = diameter * 0.075
                let color = Color(red: 0.12, green: 0.39, blue: 0.96)
                if note.isArea {
                    Rectangle().fill(color.opacity(active ? 0.14 : 0.055))
                        .overlay(Rectangle().strokeBorder(.white.opacity(0.85), lineWidth: line * 2))
                        .overlay(Rectangle().strokeBorder(color, lineWidth: line))
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }
                Path { path in
                    path.move(to: rect.origin)
                    path.addLine(to: center)
                }.stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round)).allowsHitTesting(false)
                Circle().fill(color).overlay(Circle().strokeBorder(.white, lineWidth: line * 0.65))
                    .frame(width: line * 3.5, height: line * 3.5).position(rect.origin)
                    .allowsHitTesting(false)
                CommentNumber(number: index + 1, diameter: diameter, selected: active)
                    .contentShape(Circle())
                    .accessibilityLabel("Comment \(index + 1), \(saved.text)")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { edit(saved) }
                    .onHover { inside in hover(inside ? saved.id : nil) }
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            if hypot(value.translation.width, value.translation.height) > 3 {
                                moving = saved.translated(by: value.translation, in: size)
                                hover(nil)
                            }
                        }
                        .onEnded { value in
                            if let moving { move(moving) } else { edit(saved) }
                            moving = nil
                        })
                    .position(center).zIndex(active ? 2 : 1)
            }
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}
