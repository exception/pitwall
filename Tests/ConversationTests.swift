import XCTest
import SwiftUI
@testable import Pitwall

@MainActor
final class ConversationTests: XCTestCase {
    func testFirstMessageReservesOneIDAndKeepsChoicesLocal() throws {
        let model = AppModel()
        let board = Store.shared.addBoard(name: "First", root: "/tmp", switchTo: false)
        model.boardID = board.id
        model.beginChat()
        XCTAssertTrue(model.harness.sessions.isEmpty)
        let agentID = model.addAgent(engine: .codex)
        var draft = FirstDraft()
        draft.text = "Review this change"
        draft.choose(agentID)
        draft.overrides = LoadoutFields(model: "gpt-custom", effort: "high", permissionMode: "read-only", speed: "priority")
        let image = Attachments.folder(chat: draft.id).appendingPathComponent("test.png")
        defer { Attachments.remove(chat: draft.id) }
        draft.files.append(image)
        model.store.update(board.id) { $0.harness?.firstDraft = draft }
        let decoded = try Wire.decoder.decode(HarnessData.self, from: Wire.encoder.encode(model.harness))
        XCTAssertEqual(decoded.firstDraft, draft)
        model.beginChat(agentID: agentID)
        XCTAssertEqual(model.harness.firstDraft, draft)
        let chat = try XCTUnwrap(model.newChat(agentID: agentID, first: draft))
        XCTAssertEqual(chat, draft.id)
        XCTAssertNil(model.harness.firstDraft)
        XCTAssertNil(model.newChat(agentID: agentID, first: draft))
        let r = try XCTUnwrap(model.harness.session(chat))
        let session = HarnessSession(record: r, boardID: board.id, engine: CodexEngine())
        XCTAssertEqual(session.chosenModel, "gpt-custom")
        XCTAssertEqual(session.chosenEffort, "high")
        XCTAssertEqual(session.chosenPermissionMode, "read-only")
        XCTAssertEqual(session.chosenSpeed, "priority")
        XCTAssertNil(model.harness.agent(agentID)?.loadout)
        XCTAssertEqual(model.harness.sessions.count, 1)
    }

    func testDraftSwitchAndFailedWorktree() throws {
        let model = AppModel()
        model.boardID = Store.shared.addBoard(name: "Scratch", root: nil, switchTo: false).id
        model.beginChat()
        var draft = FirstDraft()
        draft.text = "  \n"
        XCTAssertFalse(model.submitFirst(draft))
        let link = URL(fileURLWithPath: "/tmp/screenshot.png")
        draft.files = [link]
        draft.choose("missing")
        XCTAssertFalse(model.submitFirst(draft))
        draft.overrides = LoadoutFields(model: "old", permissionMode: "auto")
        draft.choose(try XCTUnwrap(model.harness.agents.first?.id))
        XCTAssertTrue(draft.overrides.isEmpty)
        XCTAssertFalse(draft.isEmpty)
        XCTAssertEqual(draft.files, [link])
        draft.worktree = true
        model.store.update(model.boardID) { $0.harness?.firstDraft = draft }
        XCTAssertFalse(model.submitFirst(draft))
        XCTAssertEqual(model.harness.firstDraft, draft)
        XCTAssertTrue(model.harness.sessions.isEmpty)
        let other = Store.shared.addBoard(name: "Other", root: nil, switchTo: false)
        model.boardID = other.id
        XCTAssertNil(model.harness.firstDraft)
    }

    func testMarkupHistoryAndBounds() {
        let a = CGPoint(x: 0.1, y: 0.15), b = CGPoint(x: 0.9, y: 0.5)
        let size = CGSize(width: 200, height: 100)
        XCTAssertEqual(ImageMarkup.Mark.normalize(.init(x: -10, y: 170), in: size), CGPoint(x: 0, y: 1))
        XCTAssertEqual(ImageMarkup.Mark.normalize(.init(x: 20, y: 15), in: size), a)
        var history = ImageMarkup()
        history.add(.init(tool: .text, ink: .blue, width: 4, points: [a], text: " "))
        XCTAssertTrue(history.marks.isEmpty)
        history.add(.init(tool: .arrow, ink: .red, width: 4, points: [a, b]))
        history.undo()
        XCTAssertTrue(history.marks.isEmpty)
        history.redo()
        XCTAssertEqual(history.marks.first?.tool, .arrow)
        history.undo()
        history.add(.init(tool: .pen, ink: .blue, width: 4, points: [b, a]))
        XCTAssertTrue(history.undone.isEmpty)
    }

    func testMarkedCopyRetainsPixelsAndLeavesOriginalAlone() throws {
        let id = FirstDraft().id
        defer { Attachments.remove(chat: id) }
        let c = try XCTUnwrap(CGContext(data: nil, width: 1241, height: 741, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.setFillColor(CGColor(gray: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 1241, height: 741))
        let url = try XCTUnwrap(ImageMarkup.save(try XCTUnwrap(c.makeImage()), chat: id))
        let before = try Data(contentsOf: url)
        let original = try XCTUnwrap(ImageMarkup.load(url))
        var markup = ImageMarkup()
        for (index, tool) in ImageMarkup.Tool.allCases.enumerated() {
            let x = 0.07 + CGFloat(index) * 0.15
            markup.add(.init(tool: tool, ink: .red, width: 4,
                             points: [.init(x: x, y: 0.2), .init(x: x + 0.12, y: 0.45)], text: "Here"))
        }
        let rendered = try XCTUnwrap(markup.render(original))
        let copy = try XCTUnwrap(ImageMarkup.save(rendered, chat: id))
        let result = try XCTUnwrap(ImageMarkup.load(copy))
        XCTAssertEqual(result.width, 1241)
        XCTAssertEqual(result.height, 741)
        XCTAssertNotEqual(url, copy)
        XCTAssertEqual(try Data(contentsOf: url), before)
        let bitmap = NSBitmapImageRep(cgImage: result)
        for index in 0..<6 {
            let left = Int((0.07 + CGFloat(index) * 0.15) * 1241)
            let marked = stride(from: left, to: min(left + 185, 1241), by: 2).contains { x in
                stride(from: 140, to: 385, by: 2).contains { y in
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return pixel.redComponent - pixel.greenComponent > 0.1
                }
            }
            XCTAssertTrue(marked, "Missing \(ImageMarkup.Tool.allCases[index])")
        }
        XCTAssertEqual(Attachments.split(Attachments.compose("", [copy])).files, [copy.path])
    }

    func testFeedbackNamesTheAgentsOwnFile() throws {
        let id = FirstDraft().id
        defer { Attachments.remove(chat: id) }
        let c = try XCTUnwrap(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let picture = try XCTUnwrap(c.makeImage())
        let own = FileManager.default.temporaryDirectory.appendingPathComponent("fold-\(id).png")
        defer { try? FileManager.default.removeItem(at: own) }
        try XCTUnwrap(NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])).write(to: own)
        // Only drawn on: the agent still hears which file it is.
        let mark = ImageMarkup.Mark(tool: .arrow, ink: .red, width: 4, points: [.zero, CGPoint(x: 1, y: 1)])
        let copy = try XCTUnwrap(ImageFeedback.save(picture, source: own, from: own.path, document: .init(marks: [mark]), chat: id))
        let sent = Attachments.compose("", [copy])
        XCTAssertTrue(sent.contains("a marked copy of " + own.path))
        XCTAssertEqual(ImageFeedback.read(copy)?.from, own.path)
        let shown = Attachments.presentation(Attachments.split(sent))
        XCTAssertEqual(shown.text, "")
        XCTAssertEqual(shown.notes.count, 1)
        // The chat's own attachments need no introduction.
        let plain = try XCTUnwrap(ImageFeedback.save(picture, source: own, document: .init(marks: [mark]), chat: id))
        XCTAssertFalse(Attachments.compose("", [plain]).contains("Feedback on"))
    }

    func testImageCommentHistoryAndRegions() {
        let size = CGSize(width: 200, height: 100)
        var history = ImageMarkup()
        var point = ImageComment(start: .init(x: 50, y: 20), end: .init(x: 52, y: 21), size: size)
        history.put(point)
        XCTAssertTrue(history.document.isEmpty)
        point.text = "  Shift this up  "
        history.put(point)
        XCTAssertEqual(history.comments.first?.text, "Shift this up")
        XCTAssertEqual(point.location(in: CGSize(width: 600, height: 300)), "Point (150, 60)")
        let area = ImageComment(start: .init(x: 160, y: 90), end: .init(x: 60, y: 40), size: size, text: "Align both")
        XCTAssertEqual(area.location(in: size), "Area (60, 40) to (160, 90)")
        history.put(area)
        let moved = area.translated(by: CGSize(width: 180, height: -80), in: size)
        XCTAssertEqual(moved.location(in: size), "Area (100, 0) to (200, 50)")
        history.put(moved)
        history.removeComment(point.id)
        XCTAssertEqual(history.comments, [moved])
        history.undo()
        history.undo()
        XCTAssertEqual(history.comments.last, area)
        history.redo()
        XCTAssertEqual(history.comments.last, moved)
        point.text = "Corrected"
        history.put(point)
        XCTAssertEqual(history.comments, [point, moved])
        XCTAssertTrue(history.undone.isEmpty)
    }

    func testDrawingInMarkupEditorAndSaving() async throws {
        try await exerciseImageSheet(commenting: false)
    }

    func testPointAndRegionCommentsInEditorAndProviderInput() async throws {
        try await exerciseImageSheet(commenting: true, appearance: .darkAqua)
    }

    func testImageCommentsInLightModeOverDarkImage() async throws {
        try await exerciseImageSheet(commenting: true, appearance: .aqua)
    }

    /// Send window-local events only to the test host's own offscreen sheet content.
    private func exerciseImageSheet(commenting: Bool, appearance: NSAppearance.Name = .darkAqua) async throws {
        let id = FirstDraft().id
        defer { Attachments.remove(chat: id) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 1100, height: 680, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let dark = appearance == .darkAqua
        context.setFillColor(CGColor(gray: dark ? 0.97 : 0.05, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1100, height: 680))
        context.setFillColor(CGColor(gray: 0.77, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 240, height: 680))
        let url = try XCTUnwrap(ImageMarkup.save(try XCTUnwrap(context.makeImage()), chat: id))
        let originalData = try Data(contentsOf: url)
        var result: URL?
        let content = NSHostingView(rootView: MarkupSheet(url: url, chat: id, commenting: commenting) { result = $0 }
            .background(Color(nsColor: .windowBackgroundColor)))
        let frame = CGRect(origin: CGPoint(x: -10000, y: -10000), size: content.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = content
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        func mouse(_ type: NSEvent.EventType, _ offset: CGFloat, _ y: CGFloat? = nil) throws {
            let point = NSPoint(x: content.bounds.midX + offset, y: content.bounds.midY + (y ?? -offset / 2))
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: content.convert(point, to: nil), modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        func pressReturn() throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(key)
        }
        func capture(_ name: String) throws {
            let image = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: image)
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let screenshot = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        func type(_ text: String) async throws {
            try await Task.sleep(for: .milliseconds(180))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "\(String(describing: window.firstResponder))")
            editor.insertText(text, replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(80))
        }
        if commenting {
            let x = -min(180, content.bounds.width / 6)
            try mouse(.leftMouseDown, x, -40)
            try mouse(.leftMouseUp, x, -40)
            try await Task.sleep(for: .milliseconds(160))
            try capture(dark ? "Dark empty comment" : "Light empty comment")
            try await type("Keep these tabs aligned when switching modes.")
            try pressReturn()
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertNil(result)
            // The first badge is offset from the target, leaving the detail visible.
            try mouse(.leftMouseDown, x + 17, -57)
            try mouse(.leftMouseUp, x + 17, -57)
            try await Task.sleep(for: .milliseconds(160))
            let field = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertEqual(field.string, "Keep these tabs aligned when switching modes.")
            field.setSelectedRange(NSRange(location: 0, length: field.string.utf16.count))
            try await type("Keep the tabs aligned when switching modes.")
            try pressReturn()
            try await Task.sleep(for: .milliseconds(160))
            try mouse(.leftMouseDown, x + 17, -57)
            try mouse(.leftMouseDragged, x / 2 + 17, -57)
            try mouse(.leftMouseDragged, 17, -57)
            try mouse(.leftMouseUp, 17, -57)
            try await Task.sleep(for: .milliseconds(140))
            try mouse(.leftMouseDown, -108, 32)
            try mouse(.leftMouseDragged, -40, 52)
            try mouse(.leftMouseDragged, 130, 74)
            try mouse(.leftMouseUp, 130, 74)
            try await type("Keep the model picker open while I choose a reasoning level.")
        } else {
            try mouse(.leftMouseDown, -96)
            try mouse(.leftMouseDragged, -60)
            try mouse(.leftMouseDragged, 86)
            try mouse(.leftMouseUp, 86)
        }
        try await Task.sleep(for: .milliseconds(150))
        try capture(commenting ? (dark ? "Dark filled comment" : "Light filled comment") : "Image markup")
        if commenting {
            try pressReturn()
            try await Task.sleep(for: .milliseconds(160))
            XCTAssertNil(result)
        }
        try pressReturn()
        for _ in 0..<30 where result == nil { try await Task.sleep(for: .milliseconds(50)) }
        let copy = try XCTUnwrap(result)
        XCTAssertNotEqual(url, copy)
        XCTAssertEqual(try Data(contentsOf: url), originalData)
        XCTAssertNotEqual(try Data(contentsOf: copy), originalData)
        let metadata = try XCTUnwrap(ImageFeedback.read(copy))
        XCTAssertEqual(metadata.original(for: copy)?.path, url.resolvingSymlinksInPath().path)
        if !commenting {
            XCTAssertEqual(metadata.document.marks.count, 1)
            XCTAssertTrue(metadata.document.comments.isEmpty)
            return
        }
        let outputImage = XCTAttachment(data: try Data(contentsOf: copy), uniformTypeIdentifier: "public.png")
        outputImage.name = "Numbered screenshot"
        outputImage.lifetime = .keepAlways
        add(outputImage)
        XCTAssertEqual(metadata.document.comments.map(\.isArea), [false, true])
        XCTAssertEqual(metadata.document.comments.first?.text, "Keep the tabs aligned when switching modes.")
        XCTAssertEqual(try XCTUnwrap(metadata.document.comments.first?.bounds.minX), 0.5, accuracy: 0.01)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: copy)))
        let containsBluePin = stride(from: 510, to: 620, by: 2).contains { x in
            stride(from: 200, to: 350, by: 2).contains { y in
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return pixel.blueComponent - pixel.redComponent > 0.3
            }
        }
        XCTAssertTrue(containsBluePin)
        let prompt = Attachments.compose("Fix these", [url, copy])
        XCTAssertEqual(Attachments.split(prompt).files, [url.path, copy.path])
        XCTAssertTrue(prompt.contains("Feedback on attachment 2"))
        XCTAssertTrue(prompt.contains("#1  Point ("))
        XCTAssertTrue(prompt.contains("aligned when switching modes."))
        XCTAssertTrue(prompt.contains("#2  Area ("))
        XCTAssertTrue(prompt.contains("choose a reasoning level."))
        let display = Attachments.presentation(Attachments.split(prompt))
        XCTAssertEqual(display.text, "Fix these")
        XCTAssertEqual(display.notes.first?.comments, metadata.document.comments)
        let noteOnly = Attachments.compose("", [copy])
        XCTAssertEqual(Attachments.presentation(Attachments.split(noteOnly)).text, "")
        let batch = Attachments.combine([Attachments.compose("First", [url]), noteOnly, "After"])
        XCTAssertEqual(Attachments.split(batch).files, [url.path, copy.path])
        XCTAssertEqual(Attachments.presentation(Attachments.split(batch)).text, "First\n\nAfter")
        XCTAssertEqual(batch.components(separatedBy: "Feedback on attachment 2").count, 2)
        let codex = CodexEngine.input(prompt)
        XCTAssertEqual(codex.first?["text"] as? String, prompt)
        XCTAssertEqual(codex.last?["path"] as? String, copy.path)
        let engine = ClaudeEngine()
        let session = HarnessSession(record: HarnessSessionRecord(agentID: "a-test"), boardID: "b-test", engine: engine)
        let line = try XCTUnwrap(engine.message(prompt, session: session).first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        let message = try XCTUnwrap(json["message"] as? [String: Any])
        let blocks = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { $0["type"] as? String }, ["image", "image", "text"])
        XCTAssertEqual(blocks.last?["text"] as? String, prompt)
    }

    func testPreviewLinksBecomeAbsoluteFilesInTheChatWorkingDirectory() throws {
        let root = URL(fileURLWithPath: "/tmp/Project Worktree", isDirectory: true)
        let markdown = """
        [New chat preview](./build/v03/draft/filled-sm.png)
        [Loading preview](./build/v03/draft/loading-sm.png)
        [Annotation editor](./build/v03/draft/editor-sm.png)
        [Screenshot](../Shared/My%20screen%23one.png)
        [Absolute path](/tmp/other.png)
        [File URL](file:///tmp/explicit.png)
        [Website](https://example.org/image.png?x=3#view)
        [Email](mailto:hello@example.org)
        """
        let rendered = MessageText.render(markdown, directory: root)
        let links = rendered.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 8)
        XCTAssertTrue(links.prefix(6).allSatisfy(\.isFileURL))
        XCTAssertEqual(links.prefix(6).map(\.path), [
            "/tmp/Project Worktree/build/v03/draft/filled-sm.png",
            "/tmp/Project Worktree/build/v03/draft/loading-sm.png",
            "/tmp/Project Worktree/build/v03/draft/editor-sm.png",
            "/tmp/Shared/My screen#one.png", "/tmp/other.png", "/tmp/explicit.png"
        ])
        XCTAssertEqual(links.suffix(2).map(\.absoluteString), ["https://example.org/image.png?x=3#view", "mailto:hello@example.org"])
        let noRoot = MessageText.render("[Preview](./test.png) [Local](/tmp/a.png) [Section](#label)")
        XCTAssertEqual(noRoot.runs.compactMap(\.link).map(\.absoluteString), ["./test.png", "file:///tmp/a.png", "#label"])
    }

    func testClickingMarkdownPreviewInTheTranscriptDeliversAFileURL() async throws {
        let root = URL(fileURLWithPath: "/tmp/Project Worktree", isDirectory: true)
        var tapped: URL?
        let view = MessageText(text: "[New chat preview](./build/v03/draft/filled-sm.png)")
            .environment(\.chatDirectory, root)
            .environment(\.openURL, OpenURLAction { url in tapped = url; return .handled })
            .frame(width: 230, height: 52)
        let host = NSHostingView(rootView: view)
        let frame = CGRect(origin: CGPoint(x: -10000, y: -10000), size: host.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let point = host.convert(CGPoint(x: 35, y: host.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(tapped?.absoluteString, "file:///tmp/Project%20Worktree/build/v03/draft/filled-sm.png")
    }

    func testReplayCountIsOptionalForRunningDaemons() throws {
        let old = try Wire.decoder.decode(DaemonResponse.self, from: Data(#"{"ok":true,"created":false}"#.utf8))
        XCTAssertNil(old.replayLines)
        let current = DaemonResponse(ok: true, replayLines: 4096)
        XCTAssertEqual(try Wire.decoder.decode(DaemonResponse.self, from: Wire.encoder.encode(current)).replayLines, 4096)
    }
}
