import QuickLook
import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Files attached to a chat message. Each is copied into the chat's own folder,
/// and the message carries their paths in a trailing "Attached:" list, so it
/// survives queueing, the transcript log and restarts the same way text does.
/// Images also go to the model as images; other files (videos, PDFs, …) are
/// paths the agent can open with its tools.
enum Attachments {
    static let header = "Attached:"

    static func folder(chat: String) -> URL {
        let dir = PitwallPaths.support.appendingPathComponent("attachments/\(chat)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func remove(chat: String) {
        try? FileManager.default.removeItem(at: PitwallPaths.support.appendingPathComponent("attachments/\(chat)", isDirectory: true))
    }

    /// A copy of a file in the chat's folder (a folder is attached by its path, not copied).
    static func importFile(_ url: URL, chat: String) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if isDir.boolValue { return url }
        let dest = unique(url.lastPathComponent, chat: chat)
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { return nil }
        return dest
    }

    /// Bytes from elsewhere (the phone), saved under their own name.
    static func importData(_ data: Data, name: String, chat: String) -> URL? {
        var clean = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
        if clean.isEmpty || clean.hasPrefix(".") { clean = "File" + clean }
        let dest = unique(String(clean.suffix(120)), chat: chat)
        return (try? data.write(to: dest)) != nil ? dest : nil
    }

    /// The folder every chat's attachments live under.
    static var root: URL { PitwallPaths.support.appendingPathComponent("attachments", isDirectory: true) }

    /// A path inside the attachments folder (and not elsewhere through `..` or a link).
    static func isOurs(_ path: String) -> URL? {
        let u = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        return u.path.hasPrefix(base) && FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// Pasted image data, saved as a PNG.
    static func importImage(_ image: NSImage, chat: String, name: String = "Pasted image") -> URL? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let dest = unique(name + ".png", chat: chat)
        return (try? png.write(to: dest)) != nil ? dest : nil
    }

    private static func unique(_ name: String, chat: String) -> URL {
        let dir = folder(chat: chat)
        let stamp = String(UUID().uuidString.prefix(6)).lowercased()
        return dir.appendingPathComponent("\(stamp)-\(name)")
    }

    /// What's on the pasteboard to attach: files, or else an image. Text alone is nil.
    static func fromPasteboard(_ pb: NSPasteboard, chat: String) -> [URL]? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.compactMap { importFile($0, chat: chat) }
        }
        // Text wins over an image that came along with it (rich text from a browser, say).
        if pb.string(forType: .string) != nil { return nil }
        if let img = NSImage(pasteboard: pb) { return importImage(img, chat: chat).map { [$0] } }
        return nil
    }

    // MARK: In messages

    /// The text with the paths appended.
    static func compose(_ text: String, _ files: [URL]) -> String {
        guard !files.isEmpty else { return text }
        let list = files.map { "- " + $0.path }.joined(separator: "\n")
        // The coordinates refer to the full-size PNG. Both providers receive
        // the same readable comments and the corresponding numbered image.
        let feedback = feedbackGroups(files).map(\.prompt)
        return ([text] + feedback + [header + "\n" + list]).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    struct FeedbackGroup: Identifiable {
        let id: Int
        let comments: [ImageComment]
        let prompt: String
    }

    private static func feedbackGroups(_ files: [URL]) -> [FeedbackGroup] {
        files.enumerated().compactMap { index, file in
            guard let data = ImageFeedback.read(file),
                  let prompt = data.prompt(attachment: index + 1, filename: file.lastPathComponent) else { return nil }
            return FeedbackGroup(id: index + 1, comments: data.document.comments, prompt: prompt)
        }
    }

    /// Only elide a generated block when the local notes reproduce it exactly.
    /// Transcripts remain readable if a file moves or the metadata is lost.
    static func presentation(_ parts: (text: String, files: [String])) -> (text: String, notes: [FeedbackGroup]) {
        guard parts.text.contains("Feedback on attachment ") else { return (parts.text, []) }
        let groups = feedbackGroups(parts.files.map { URL(fileURLWithPath: $0) })
        guard !groups.isEmpty else { return (parts.text, []) }
        let suffix = groups.map(\.prompt).joined(separator: "\n\n")
        if parts.text == suffix { return ("", groups) }
        guard parts.text.hasSuffix("\n\n" + suffix) else { return (parts.text, []) }
        return (String(parts.text.dropLast(suffix.count + 2)), groups)
    }

    /// Queued turns have a single trailing file list. Otherwise an image in
    /// any message except the last becomes just a path in the combined text.
    static func combine(_ messages: [String]) -> String {
        guard messages.count > 1 else { return messages.first ?? "" }
        let parts = messages.map(split)
        let files = parts.flatMap(\.files).map { URL(fileURLWithPath: $0) }
        guard !files.isEmpty else { return messages.joined(separator: "\n\n") }
        let text = parts.map { presentation($0).text }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return compose(text, files)
    }

    /// Splits a message into its text and attached paths.
    static func split(_ message: String) -> (text: String, files: [String]) {
        let marker = message.hasPrefix(header + "\n") ? message.startIndex..<message.index(message.startIndex, offsetBy: header.count + 1)
            : message.range(of: "\n\n" + header + "\n", options: .backwards)
        guard let r = marker else { return (message, []) }
        let lines = message[r.upperBound...].components(separatedBy: "\n")
        guard !lines.isEmpty, lines.allSatisfy({ $0.hasPrefix("- ") }) else { return (message, []) }
        return (String(message[..<r.lowerBound]), lines.map { String($0.dropFirst(2)) })
    }

    static func isImage(_ path: String) -> Bool {
        guard let t = UTType(filenameExtension: (path as NSString).pathExtension.lowercased()) else { return false }
        return t.conforms(to: .image)
    }

    static func isVideo(_ path: String) -> Bool {
        guard let t = UTType(filenameExtension: (path as NSString).pathExtension.lowercased()) else { return false }
        return t.conforms(to: .movie) || t.conforms(to: .video)
    }

    /// An image as Claude takes it: base64, at most 2000 px on its longest side
    /// and well under the API's 5 MB.
    static func claudeImageBlock(_ path: String) -> [String: Any]? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 2000,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        var data = rep.representation(using: .png, properties: [:])
        var media = "image/png"
        if (data?.count ?? 0) > 3_500_000 {
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
            media = "image/jpeg"
        }
        guard let d = data else { return nil }
        return ["type": "image", "source": ["type": "base64", "media_type": media, "data": d.base64EncodedString()]]
    }
}

// MARK: Views

extension EnvironmentValues {
    @Entry var chatDirectory: URL?
}

extension View {
    func transcriptLinks(_ session: HarnessSession) -> some View {
        let cwd = session.record?.cwd ?? Store.shared.board(session.boardID)?.root
        let directory = cwd.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        return environment(\.chatDirectory, directory).modifier(TranscriptFileLinks())
    }
}

/// SwiftUI normally sends every Markdown link to Launch Services. Preview local
/// images in the same window as the conversation and report stale files here.
private struct TranscriptFileLinks: ViewModifier {
    @State private var preview: URL?
    @State private var missing: URL?
    @Environment(\.imageAnnotator) private var annotator

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard url.isFileURL else { return url.scheme == nil ? .discarded : .systemAction }
                guard url.host?.isEmpty != false || url.host == "localhost" else { return .discarded }
                let file = url.standardizedFileURL
                guard FileManager.default.fileExists(atPath: file.path) else {
                    missing = file
                    return .handled
                }
                if Attachments.isImage(file.path) {
                    if let annotator { annotator.url = file } else { preview = file }
                    return .handled
                }
                // A relative Markdown link must never silently execute a script.
                if FileManager.default.isExecutableFile(atPath: file.path) || ["app", "command", "pkg"].contains(file.pathExtension.lowercased()) {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                    return .handled
                }
                return .systemAction(file)
            })
            .quickLookPreview($preview)
            .alert("File unavailable", isPresented: Binding(get: { missing != nil }, set: { if !$0 { missing = nil } }),
                   presenting: missing) { _ in
                Button("OK", role: .cancel) {}
            } message: { url in
                Text("Pitwall couldn’t find \(url.path). The file may have moved or been deleted.")
            }
    }
}

/// Attachments in a sent message (or waiting in the composer): image
/// thumbnails, and chips for other files. Click to open.
struct AttachmentStrip: View {
    let files: [String]
    var removable: ((Int) -> Void)?
    var thumb: CGFloat = 72
    var chat: String?
    var annotated: ((URL, URL) -> Void)?
    @State private var editing: URL?

    var body: some View {
        FlowRow(spacing: 6) {
            ForEach(Array(files.enumerated()), id: \.offset) { i, f in
                item(f)
                    .overlay(alignment: .bottomLeading) {
                        if editable(f) {
                            Button { editing = URL(fileURLWithPath: f) } label: {
                                ImageFeedbackBadge(url: URL(fileURLWithPath: f))
                            }.buttonStyle(.plain).padding(3)
                                .help(removable == nil ? "Comment on a copy for your reply" : "Comment on image or draw")
                                .accessibilityLabel("Comment on " + Self.displayName(f))
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let removable {
                            Button { removable(i) } label: {
                                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 16, height: 16).background(Circle().fill(Color.black.opacity(0.7)))
                            }
                            .buttonStyle(.plain).offset(x: 5, y: -5).accessibilityLabel("Remove attachment")
                        }
                    }
            }
        }
        .annotateImage($editing, chat: chat ?? "") { url, copy in annotated?(url, copy) }
    }

    private func editable(_ path: String) -> Bool {
        chat != nil && annotated != nil && Attachments.isImage(path)
    }

    @ViewBuilder private func item(_ f: String) -> some View {
        let name = Self.displayName(f)
        let url = URL(fileURLWithPath: f)
        Button {
            if removable != nil && editable(f) { editing = url }
            else { NSWorkspace.shared.open(url) }
        } label: {
            if Attachments.isImage(f) {
                AttachmentThumbnail(url: url)
                    .frame(width: thumb, height: thumb)
                    .contentShape(Rectangle())
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: Attachments.isVideo(f) ? "film" : FileManager.default.isDirectory(f) ? "folder" : "doc")
                        .font(.system(size: 12))
                    Text(name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                }
                .padding(.horizontal, 10).frame(height: 30).frame(maxWidth: 220)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
                .foregroundStyle(.primary)
            }
        }
        .buttonStyle(.plain)
        .help(removable != nil && editable(f) ? "Comment on " + name : name)
        .contextMenu {
            if editable(f) { Button("Comment or draw on a copy…") { editing = url } }
            Button("Open original") { NSWorkspace.shared.open(url) }
        }
    }

    /// The file's name without the copy's prefix.
    static func displayName(_ path: String) -> String {
        let n = (path as NSString).lastPathComponent
        if path.contains("/attachments/"), n.count > 7, n[n.index(n.startIndex, offsetBy: 6)] == "-" { return String(n.dropFirst(7)) }
        return n
    }
}

private struct ImageFeedbackBadge: View {
    let url: URL
    @State private var count = 0

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: count == 0 ? "bubble.left" : "bubble.left.fill")
            if count > 0 { Text(String(count)) }
        }
        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
        .padding(.horizontal, 6).frame(minWidth: 23, minHeight: 23)
        .background(Capsule().fill(count > 0 ? Color.blue : Color.black.opacity(0.72)))
        .task(id: url) {
            count = 0
            guard url.lastPathComponent.hasSuffix("-Annotated.png") else { return }
            let total = await Task.detached { [url] in ImageFeedback.read(url)?.document.comments.count ?? 0 }.value
            if !Task.isCancelled { count = total }
        }
    }
}

private struct AttachmentThumbnail: View {
    let url: URL
    @State private var thumbnail: CGImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: url) {
            thumbnail = nil
            let image = await ReadImagePreview.load(url)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}

extension FileManager {
    func isDirectory(_ path: String) -> Bool {
        var d: ObjCBool = false
        return fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }
}

/// Lays children out left to right, wrapping.
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}


/// Read the local file on demand. Keep only a small, orientation-correct
/// thumbnail in the transcript, even for very large screenshots.
struct ReadImagePreview: View {
    let url: URL
    @State private var thumbnail: CGImage?
    @State private var unavailable = false
    @State private var preview: URL?
    @State private var hovering = false
    @Environment(\.imageAnnotator) private var annotator

    static func load(_ url: URL) async -> CGImage? {
        await Task.detached(priority: .utility) { () -> CGImage? in
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 240,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }

    /// Clicking opens it for comments where there's a message box to send them
    /// from, else in Quick Look (the button at the end always does that).
    var body: some View {
        HStack(spacing: 8) {
            Button {
                if let annotator { annotator.url = url } else { preview = url }
            } label: {
                HStack(spacing: 8) {
                    Text("Read").font(.system(size: 12, weight: .semibold))
                    Text(url.lastPathComponent).font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if unavailable {
                        Text("Image unavailable").font(.caption).foregroundStyle(.secondary)
                    } else {
                        if annotator != nil, thumbnail != nil {
                            Label("Comment", systemImage: "bubble.left").font(.system(size: 11, weight: .medium))
                                .foregroundStyle(hovering ? Color(ns: Theme.blue) : .secondary)
                        }
                        if let thumbnail {
                            Image(decorative: thumbnail, scale: 2).resizable().scaledToFit()
                                .frame(maxWidth: 108, maxHeight: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        } else {
                            Color.clear.frame(width: 108, height: 64)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel((annotator == nil ? "Preview " : "Comment on ") + url.lastPathComponent)
            .help(unavailable ? url.path : (annotator == nil ? "Quick Look  " : "Comment or draw on a copy of ") + url.path)
            if !unavailable {
                Button { preview = url } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .frame(width: 22, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Quick Look").accessibilityLabel("Quick Look " + url.lastPathComponent)
            }
        }
        .disabled(thumbnail == nil)
        .contextMenu {
            if let annotator { Button("Comment or draw on a copy…") { annotator.url = url } }
            Button("Quick Look") { preview = url }
            Button("Open original") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .quickLookPreview($preview)
        .task(id: url) {
            let image = await Self.load(url)
            guard !Task.isCancelled else { return }
            thumbnail = image
            unavailable = image == nil
        }
    }
}

extension Attachments {
    static func chooseFiles(chat: String, attach: ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        attach(panel.urls.compactMap { Attachments.importFile($0, chat: chat) })
    }
}

/// Both the first message and follow-ups support dropping files and pasting screenshots.
struct ComposerAttachments: ViewModifier {
    let model: AppModel
    let chat: String
    @Binding var focused: Bool
    let attach: ([URL]) -> Void
    @State private var dropping = false
    @State private var pasteMonitor: Any?

    /// ⌘V with an image or files on the pasteboard attaches them; text pastes as usual.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard focused, model.board.currentMode == .harness, model.settingsSection == nil,
                  e.window === model.controller?.canvas.window,
                  e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  e.charactersIgnoringModifiers == "v",
                  let urls = Attachments.fromPasteboard(.general, chat: chat) else { return e }
            attach(urls)
            return nil
        }
    }

    func body(content: Content) -> some View {
        content
        .onDisappear {
            if let m = pasteMonitor { NSEvent.removeMonitor(m); pasteMonitor = nil }
        }
        .onAppear(perform: installPasteMonitor)
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in
            for p in providers {
                if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url, let copy = Attachments.importFile(url, chat: chat) else { return }
                        DispatchQueue.main.async { attach([copy]) }
                    }
                } else {
                    _ = p.loadObject(ofClass: NSImage.self) { img, _ in
                        guard let img = img as? NSImage, let copy = Attachments.importImage(img, chat: chat) else { return }
                        DispatchQueue.main.async { attach([copy]) }
                    }
                }
            }
            return true
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color(ns: Theme.blue), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(ns: Theme.blue).opacity(0.06)))
                    .overlay(Label("Drop to attach", systemImage: "paperclip").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(ns: Theme.blue)))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
    }
}
