import SwiftUI
import AVFoundation
import Speech

struct ComposerMentions: View {
    let session: HarnessSession
    let board: Board
    @Binding var draft: String
    @State private var files: [String] = []

    static func query(_ draft: String) -> String? {
        guard !draft.hasPrefix("!"), let word = draft.split(whereSeparator: \.isWhitespace).last,
              word.first == "@", draft.last?.isWhitespace == false else { return nil }
        return String(word.dropFirst())
    }

    static func destination(_ draft: String) -> (EngineKind, String)? {
        let parts = draft.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2, parts[0].first == "@", let engine = EngineKind(rawValue: parts[0].dropFirst().lowercased()) else { return nil }
        return (engine, String(parts[1]))
    }

    var body: some View {
        if let query = Self.query(draft) {
            VStack(alignment: .leading, spacing: 2) {
                if draft == "@" + query {
                    ForEach(EngineKind.allCases.filter { query.isEmpty || $0.rawValue.hasPrefix(query.lowercased()) }) { engine in
                        choice("person.2", "Delegate to \(engine.label)", engine.rawValue) { draft = "@\(engine.rawValue) " }
                    }
                }
                ForEach((board.harness?.activeSessions ?? []).filter { $0.id != session.id && (query.isEmpty || $0.displayTitle.localizedCaseInsensitiveContains(query)) }.prefix(3)) { chat in
                    choice("bubble.left", chat.displayTitle, "Quote chat") {
                        replace(query, with: "From “\(chat.displayTitle)”\n> \(chat.preview ?? chat.displayTitle)\n")
                    }
                }
                ForEach(files.lazy.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }.prefix(5).map { $0 }, id: \.self) { path in
                    choice("doc", path, "Reference") { replace(query, with: "\u{60}\(path)\u{60} ") }
                }
            }.task(id: session.record?.cwd) {
                guard let dir = session.record?.cwd else { return }
                files = await Task.detached {
                    (Git.run(["ls-files", "-z", "--", "."], in: dir) ?? "").split(separator: "\0").map(String.init)
                }.value
            }
        } else if let (engine, _) = Self.destination(draft) {
            Label("Delegate to \(engine.label) in a new worktree", systemImage: "arrow.triangle.branch").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func replace(_ query: String, with text: String) {
        draft = String(draft.dropLast(query.count + 1)) + text
    }

    private func choice(_ symbol: String, _ title: String, _ action: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack {
                Image(systemName: symbol).frame(width: 18)
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(action).font(.caption).foregroundStyle(.secondary)
            }.padding(5).contentShape(Rectangle()).background(HoverFill())
        }.buttonStyle(.plain)
    }
}

struct PromptExtras: View {
    @ObservedObject var session: HarnessSession
    @Binding var draft: String
    @Binding var files: [URL]
    @State private var image: URL?

    var body: some View {
        let stash = session.record?.stash ?? []
        Menu {
            Button("Mention a file, chat or provider") { draft += draft.isEmpty ? "@" : " @" }
            Button("Stash prompt") {
                let prompt = draft
                session.updateRecord { $0.stash = [prompt] + ($0.stash ?? []); $0.draft = nil }
                draft = ""
            }.disabled(draft.isEmpty)
            if !stash.isEmpty {
                Menu("Restore prompt") {
                    ForEach(stash.indices, id: \.self) { i in
                        Button(String(stash[i].prefix(70))) {
                            draft += (draft.isEmpty ? "" : "\n") + stash[i]
                            session.updateRecord { if $0.stash?.indices.contains(i) == true { $0.stash?.remove(at: i) } }
                        }
                    }
                }
            }
            ForEach(files.filter { Attachments.isImage($0.path) }, id: \.self) { url in
                Button("Comment on \(AttachmentStrip.displayName(url.path))…") { image = url }
            }
        } label: {
            Image(systemName: stash.isEmpty ? "plus.circle" : "tray.full").frame(width: 20)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Mentions, stashed prompts and image markup")
        .annotateImage($image, chat: session.id) { url, copy in
            if let i = files.firstIndex(of: url) { files[i] = copy; session.pendingFiles = files }
        }
    }
}

/// Only starts on an explicit gesture. No recording file and no network fallback.
@MainActor
final class VoiceDraft: ObservableObject {
    @Published var active = false
    @Published var issue: String?
    private var audio: AVAudioEngine?
    private var task: SFSpeechRecognitionTask?
    private var input: SFSpeechAudioBufferRecognitionRequest?
    private var generation = 0

    func start(_ update: @escaping (String) -> Void) {
        guard !active else { return }
        generation += 1
        let gen = generation
        task?.cancel()
        active = true
        issue = nil
        Task { [self] in
            guard let speech = SFSpeechRecognizer(), speech.supportsOnDeviceRecognition, speech.isAvailable else {
                active = false; issue = "On-device dictation is unavailable for this language."; return
            }
            let permission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard active, generation == gen else { return }
            guard permission == .authorized, await AVCaptureDevice.requestAccess(for: .audio) else {
                active = false; issue = "Allow microphone and speech recognition in System Settings."; return
            }
            guard active, generation == gen else { return }
            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                active = false; issue = "Connect a microphone to dictate."; return
            }
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
            audio = engine; input = request
            do { try engine.start() } catch { stop(); issue = error.localizedDescription; return }
            task = speech.recognitionTask(with: request) { [weak self] result, error in
                let value = result?.bestTranscription.formattedString
                let ended = result?.isFinal == true || error != nil
                Task { @MainActor in
                    guard let self, self.generation == gen else { return }
                    if let value { update(value) }
                    if ended { self.stop() }
                }
            }
        }
    }

    func stop(cancel: Bool = false) {
        audio?.stop()
        audio?.inputNode.removeTap(onBus: 0)
        audio = nil
        input?.endAudio()
        input = nil
        active = false
        if cancel { generation += 1; task?.cancel(); task = nil }
    }
}
