import SwiftUI

enum ReviewScope: String, CaseIterable {
    case turn = "Turn edits", checkout = "Uncommitted", branch = "Branch"
}

/// Git scopes include shell edits. Turn edits use the provider's individual edit
/// records, so reloading history never guesses which chat modified a shared file.
struct ReviewDocument {
    var files: [FileDiff] = []
    var branch: String?
    var warning: String?
    var top: String?
    var head: String?
    var recoveredCommits = 0
    var unstaged = Set<String>()
    var staged = [String]()

    func stage(_ path: String) -> String? {
        guard unstaged.contains(path), let top else { return nil }
        return "git -C \(shellQuote(top)) --literal-pathspecs add -- \(shellQuote(path))"
    }

    func merge(into root: String) -> String? {
        guard let top, let head, let branch, WorkspaceOptions.validRef(branch), root != top else { return nil }
        let dest = "git -C " + shellQuote(root)
        let source = "git -C " + shellQuote(top)
        // Recheck the exact reviewed commit, both working trees and the shared Git directory at execution time.
        return """
        set -e
        src=$(\(source) rev-parse --path-format=absolute --git-common-dir)
        dst=$(\(dest) rev-parse --path-format=absolute --git-common-dir)
        test "$src" = "$dst" || { echo "Choose worktrees of the same repository"; exit 1; }
        test "$(\(source) symbolic-ref --short HEAD)" = \(shellQuote(branch)) && test "$(\(source) rev-parse HEAD)" = \(shellQuote(head)) || { echo "Branch changed. Refresh the review."; exit 1; }
        changes=$(\(source) status --porcelain)
        target=$(\(dest) status --porcelain)
        test -z "$changes$target" || { echo "Commit or stash changes in both folders first."; exit 1; }
        \(dest) merge --ff-only -- \(shellQuote(head))
        """
    }

    static func turns(_ items: [ChatItem]) -> [[FileDiff]] {
        var turns: [[FileDiff]] = [], edits: [FileDiff] = []
        for item in items {
            switch item.kind {
            case .tool(let call) where call.status == .done: edits += call.diffs ?? []
            case .turnEnd: turns.append(edits); edits = []
            default: break
            }
        }
        if !edits.isEmpty { turns.append(edits) }
        return turns
    }

    /// Once the base branch contains HEAD, its merge base no longer identifies
    /// the work done here. The HEAD reflog is local to this linked worktree.
    /// Follow only consecutive commits at its tip, never a checkout, a pull
    /// or the commit a fresh worktree inherited from its parent.
    private static func worktreeCommits(_ dir: String, head: String) -> (base: String, count: Int)? {
        guard Git.linkedWorktree(dir) != nil,
              let log = Git.run(["reflog", "show", "-n", "200", "--format=%H%x09%P%x09%gs", "HEAD"], in: dir) else { return nil }
        var base = head
        var count = 0
        for line in log.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, fields[0] == base, !fields[1].isEmpty, !fields[1].contains(" "),
                  fields[2].hasPrefix("commit:") || fields[2].hasPrefix("commit (amend):") ||
                  fields[2].hasPrefix("cherry-pick:") || fields[2].hasPrefix("revert:") else { break }
            base = String(fields[1])
            count += 1
        }
        return count == 0 ? nil : (base, count)
    }

    static func load(_ cwd: String, scope: ReviewScope, base: String?) -> Self {
        guard let dir = Git.toplevel(cwd) else { return Self(warning: "This folder has no Git repository.") }
        let head = Git.run(["rev-parse", "HEAD"], in: dir)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = Self(branch: Git.branch(dir), top: dir, head: head)
        var ref: String
        if scope == .branch, let base, WorkspaceOptions.validRef(base) {
            guard let ancestor = Git.run(["merge-base", "HEAD", base], in: dir)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return Self(warning: "Couldn’t find the base branch \(base).")
            }
            ref = ancestor
        } else { ref = scope == .branch ? Git.baseRef(dir) ?? "HEAD" : "HEAD" }
        if scope == .branch, let head, ref == "HEAD" || ref == head,
           let commits = worktreeCommits(dir, head: head) {
            ref = commits.base
            result.recoveredCommits = commits.count
        }
        let args = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames"]
        guard let changes = Git.run(args + ["--name-only", "-z", ref, "--"], in: dir),
              let extra = Git.run(["ls-files", "--others", "--exclude-standard", "-z"], in: dir) else {
            return Self(warning: "Couldn’t read the changes. Check that this repository has a commit.")
        }
        let tracked = changes.split(separator: "\0").map(String.init)
        let added = Set(extra.split(separator: "\0").map(String.init))
        let paths = (tracked + added.subtracting(tracked)).sorted()
        let unstaged = Git.run(args + ["--name-only", "-z", "--"], in: dir) ?? ""
        result.unstaged = added.union(unstaged.split(separator: "\0").map(String.init))
        result.staged = (Git.run(args + ["--cached", "--name-only", "-z", "--"], in: dir) ?? "").split(separator: "\0").map(String.init)
        if paths.count > 120 { result.warning = "Showing the first 120 of \(paths.count) files." }
        for path in paths.prefix(120) {
            if Task.isCancelled { break }
            let url = URL(fileURLWithPath: dir).appendingPathComponent(path)
            let attrs = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            let diff: FileDiff
            if (attrs?.fileSize ?? 0) > 2_000_000 {
                diff = .whole(path: path, "File exceeds 2 MB", kind: .context)
            } else if added.contains(path) {
                if attrs?.isRegularFile == true, attrs?.isSymbolicLink != true, let content = try? String(contentsOf: url, encoding: .utf8), !content.contains("\0") {
                    diff = .whole(path: path, content, kind: .add)
                } else { diff = .whole(path: path, "New binary file or link", kind: .context) }
            } else {
                let patch = Git.run(["--literal-pathspecs"] + args + [ref, "--", path], in: dir)
                var lines = (patch ?? "Couldn’t read this patch").components(separatedBy: "\n")
                if lines.last == "" { lines.removeLast() }
                if let hunk = lines.firstIndex(where: { $0.hasPrefix("@@") }) { lines.removeFirst(hunk) }
                diff = .unified(path: path, lines)
            }
            result.files.append(diff)
        }
        return result
    }
}

/// Comments not sent yet, kept while an agent or another chat takes the panel's place.
struct ReviewNotes {
    var comments: [String] = [], feedback = "", commit = ""
    var isEmpty: Bool { comments.isEmpty && feedback.isEmpty && commit.isEmpty }
}

struct ReviewPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: HarnessSession
    @ObservedObject var owner: HarnessSession
    @State var chat: Bool
    @State private var scope = ReviewScope.branch
    @State private var turn = 0
    @State private var document = ReviewDocument()
    @State private var version = 0
    @State private var loading = false
    @State private var comments: [String] = []
    @State private var feedback = ""
    @State private var commit = ""
    @State private var operation: String?
    @State private var execution: ShellRun?
    @State private var executing = false
    @State private var showCommit = false
    @State private var selectedLine: String?
    @State private var navigator = false
    @State private var reveal: Int?
    @State private var note = ""
    private var cwd: String { session.record?.cwd ?? "" }
    private var busy: Bool { session.state == .waiting || session.state == .working }
    private var emptyMessage: String {
        switch scope {
        case .turn: "No edits reported for this turn"
        case .checkout: "No uncommitted changes"
        case .branch: "No changes on this branch"
        }
    }
    private var turns: [[FileDiff]] { ReviewDocument.turns(session.items) }
    private var files: [FileDiff] {
        if scope != .turn { return document.files }
        let history = turns
        guard history.indices.contains(turn) else { return [] }
        return history[history.count - 1 - turn]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PickerIcon.engine(session.engine.kind).image(size: 15)
                Text(session.record?.displayTitle ?? "Review").fontWeight(.medium).lineLimit(1)
                Spacer()
                if owner.id != session.id {
                    Button { model.inspection = nil; model.selectSession(session.id) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("Open in main view")
                }
                Button { model.inspection = nil } label: { Image(systemName: "xmark") }.help("Close panel")
            }.buttonStyle(.plain).padding(.horizontal, 16).frame(height: 56)
            Divider()
            if let ids = owner.record?.comparisons, ids.contains(session.id) {
                HStack {
                    Text("Compare").foregroundStyle(.secondary)
                    ForEach(ids, id: \.self) { id in
                        if let r = model.harness.session(id), let a = model.harness.agent(r.agentID) {
                            Button(a.engine.label) { model.inspect(id, chat: chat) }.disabled(session.id == id)
                        }
                    }
                }.padding(.top, 10)
            }
            Picker("View", selection: $chat) {
                Text("Changes").tag(false)
                Text("Conversation").tag(true)
            }.labelsHidden().pickerStyle(.segmented).padding(12)
            if chat { conversation } else { changes }
            Divider()
            if let execution { ReviewOutput(run: execution) { executing = false; version += 1 }.id(execution.id) }
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(ns: Theme.sidebarFill))
        .onAppear {
            guard let n = model.reviewNotes[session.id] else { return }
            (comments, feedback, commit) = (n.comments, n.feedback, n.commit)
        }
        .onDisappear {
            let n = ReviewNotes(comments: comments, feedback: feedback, commit: commit)
            model.reviewNotes[session.id] = n.isEmpty ? nil : n
        }
        .task(id: "\(scope.rawValue)-\(version)-\(chat)-\(session.state)-\(cwd)") {
            guard !chat, scope != .turn else { loading = false; return }
            loading = true
            let dir = cwd, selected = scope, base = model.board.options.base
            let read = Task.detached(priority: .userInitiated) { ReviewDocument.load(dir, scope: selected, base: base) }
            let result = await withTaskCancellationHandler(operation: { await read.value }, onCancel: { read.cancel() })
            guard !Task.isCancelled else { return }
            document = result
            loading = false
        }
        .alert("Run Git command?", isPresented: Binding(get: { operation != nil }, set: { if !$0 { operation = nil } }), presenting: operation) { cmd in
            Button("Run") {
                executing = true
                execution = ShellRun(command: cmd, cwd: cwd)
                if cmd.hasPrefix("git commit") { showCommit = false; commit = "" }
            }
            Button("Cancel", role: .cancel) {}
        } message: { cmd in
            let staged = cmd.hasPrefix("git commit") ? "\n\nStaged files\n" + document.staged.joined(separator: "\n") : ""
            Text(cwd + "\n\n" + cmd + staged)
        }
    }

    private var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                if session.loaded {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if session.hasOlder { EarlierMessages(session: session) }
                        ForEach(session.transcriptRows) { item in
                            VStack(alignment: .leading, spacing: 0) {
                                ChatItemView(item: item, session: session)
                            }
                        }
                        LiveReply(output: session.live, preview: true)
                        Color.clear.frame(height: 1).id("end")
                    }.padding(12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if !session.loaded { ChatLoadingView() }
            }
            .transcriptLinks(session)
            .onChange(of: session.loaded, initial: true) { _, _ in reader.scrollTo("end") }
        }
    }

    private var changes: some View {
        let diffs = files
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Source", selection: $scope) {
                    ForEach(ReviewScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
                if scope == .turn {
                    Picker("Turn", selection: $turn) {
                        ForEach(0..<turns.count, id: \.self) { i in Text(i == 0 ? "Latest" : "Turn \(turns.count - i)").tag(i) }
                    }.labelsHidden()
                    // Every turn can be picked, so all of them have to be read.
                    .task(id: session.loaded) { if session.loaded { session.loadOlder(all: true) } }
                } else {
                    Text(document.branch ?? "").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button { version += 1 } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain).help("Refresh")
                }
            }.padding(.horizontal, 12)
            if scope == .turn {
                Text("Edits reported by the agent. Shell changes appear in Git views.").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
            } else if !loading {
                if scope == .branch, document.recoveredCommits > 0, let head = document.head {
                    let count = document.recoveredCommits
                    let summary = count == 1 ? "worktree commit" : "\(count) worktree commits through"
                    Text("Includes \(summary) \(head.prefix(7)) and any uncommitted changes.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let warning = document.warning { Text(warning).font(.caption).padding(.horizontal, 12) }
            }
            if loading { Spacer(); ProgressView().frame(maxWidth: .infinity); Spacer() }
            else if diffs.isEmpty {
                Spacer()
                if document.warning == nil || scope == .turn {
                    Label(emptyMessage, systemImage: "checkmark.circle").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
                Spacer()
            } else {
                HStack {
                    Button { reveal = nil; navigator.toggle() } label: {
                        Image(systemName: navigator ? "folder.fill" : "folder")
                        Text("\(diffs.count) \(diffs.count == 1 ? "file" : "files")")
                    }.buttonStyle(.plain).help("Browse changed files")
                    DiffCounts(added: diffs.reduce(0) { $0 + $1.added }, removed: diffs.reduce(0) { $0 + $1.removed })
                    Spacer()
                    Text("Select a line to comment").foregroundStyle(.secondary)
                }.font(.caption).padding(.horizontal, 14)
                ScrollViewReader { reader in
                    if navigator {
                        FileNavigator(files: diffs) { index in
                            navigator = false
                            reveal = index
                            DispatchQueue.main.async { reader.scrollTo(index, anchor: .top) }
                        }
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(diffs.enumerated()), id: \.offset) { i, file in
                                let stage = scope != .turn && !busy && !executing ? document.stage(file.path) : nil
                                ReviewFile(file: file, initial: i == 0 || diffs.count <= 3, reveal: reveal == i, stage: stage.map { cmd in { operation = cmd } },
                                           staged: scope != .turn && document.staged.contains(file.path)) { selectedLine = $0 }
                                    .id(i)
                            }
                        }.padding(12)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).id(scope)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showCommit {
                HStack {
                    TextField("Commit message", text: $commit)
                    Button("Commit staged…") { operation = "git commit -m " + shellQuote(commit) }
                        .disabled(commit.isEmpty || busy || executing || loading || document.staged.isEmpty)
                }.padding(.horizontal, 12)
            }
            HStack {
                Button("Reviewed") { model.setReviewed(session.id); model.inspection = nil }
                Spacer()
                Menu("Actions") {
                    Button("Review with \(session.engine.kind.alternate.label)") { model.secondOpinion(session) }
                    Divider()
                    Button("Commit staged files…") { showCommit.toggle() }.disabled(document.staged.isEmpty)
                    if let root = model.board.root, let merge = document.merge(into: root) {
                        Button("Merge into workspace…") { operation = merge }
                    }
                    Button("Push and open PR…") { operation = "git push -u origin HEAD && gh pr create --fill" }
                }.fixedSize().disabled(busy || cwd.isEmpty || loading || executing)
            }.padding(12)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let selectedLine {
                Text(selectedLine).font(.caption.monospaced()).lineLimit(2)
                HStack {
                    TextField("Comment on this line", text: $note)
                    Button("Add") { comments.append(selectedLine + "\n" + note); note = ""; self.selectedLine = nil }.disabled(note.isEmpty)
                    Button("Cancel") { self.selectedLine = nil; note = "" }
                }
            }
            ForEach(comments.indices, id: \.self) { i in
                HStack {
                    Text(comments[i]).lineLimit(2).font(.caption)
                    Spacer()
                    Button { comments.remove(at: i) } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
            }
            HStack {
                TextField(chat ? "Message \(session.engine.kind.label)" : "Ask for changes…", text: $feedback, axis: .vertical).lineLimit(1...5)
                Button("Send") {
                    session.send((comments + [feedback]).joined(separator: "\n\n"))
                    comments = []; feedback = ""
                }.disabled((comments.isEmpty && feedback.isEmpty) || session.state == .waiting || session.overTokenCap != nil)
            }
        }.padding(12)
    }
}

private struct FileNavigator: View {
    let files: [FileDiff]
    let select: (Int) -> Void
    @State private var collapsed: Set<String> = []

    var body: some View {
        let groups = Dictionary(grouping: files.indices) { (files[$0].path as NSString).deletingLastPathComponent }
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(groups.keys.sorted(), id: \.self) { folder in
                    DisclosureGroup(isExpanded: Binding(get: { !collapsed.contains(folder) }, set: { open in
                        if open { collapsed.remove(folder) } else { collapsed.insert(folder) }
                    })) {
                        ForEach(groups[folder] ?? [], id: \.self) { i in
                            Button { select(i) } label: {
                                HStack {
                                    Text((files[i].path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    DiffCounts(added: files[i].added, removed: files[i].removed)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    } label: { Label(folder.isEmpty ? "Project root" : folder, systemImage: "folder").lineLimit(1).truncationMode(.middle) }
                }
            }.font(.callout).padding(12)
        }.frame(maxHeight: 160).background(Color.primary.opacity(0.035))
    }
}

struct ReviewLine: Identifiable {
    let id: Int
    let value: FileDiff.Line
    let number: Int?
    var sign: String { value.kind == .add ? "+" : value.kind == .del ? "−" : " " }

    static func rows(_ file: FileDiff) -> [Self] {
        var old: Int?, new: Int?
        if !file.provisional && file.lines.first?.kind == .add { new = 1 }
        if !file.provisional && file.lines.first?.kind == .del { old = 1 }
        return file.lines.prefix(1500).enumerated().map { index, line in
            if line.kind == .hunk {
                let parts = line.text.split(separator: " ")
                func start(_ i: Int) -> Int? {
                    guard parts.indices.contains(i), let value = Int(parts[i].dropFirst().prefix(while: \.isNumber)), value <= Int.max - 1500 else { return nil }
                    return value
                }
                old = start(1)
                new = start(2)
                return Self(id: index, value: line, number: nil)
            }
            let n = line.kind == .del ? old : new
            if line.kind != .del { new = new.map { $0 + 1 } }
            if line.kind != .add { old = old.map { $0 + 1 } }
            return Self(id: index, value: line, number: n)
        }
    }

    // Lightweight, language-independent coloring. Never interpret code as Markdown.
    private static let tokens = try? NSRegularExpression(pattern: ##"(?://|# ).*$|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\b(?:[0-9]+(?:\.[0-9]+)?|true|false|nil|null|None|True|False|const|let|var|if|else|for|in|guard|return|await|async|import|public|private|static|struct|class|enum|func|function|type|case|switch|try|throw|def|from|export|interface|typealias|new|break|default|while)\b"##)
    var source: AttributedString {
        let text = String(value.text.prefix(2000))
        var result = AttributedString(text)
        guard value.kind != .hunk, let tokens = Self.tokens else { return result }
        for token in tokens.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(token.range, in: text), let range = Range(r, in: result), let first = text[r].first else { continue }
            switch first {
            case "/", "#": result[range].foregroundColor = .secondary
            case "\"", "'": result[range].foregroundColor = Color(ns: Theme.amberText)
            case "0"..."9": result[range].foregroundColor = Color(ns: Theme.blue)
            default: result[range].foregroundColor = .purple
            }
        }
        return result
    }
}

private struct ReviewFile: View {
    let file: FileDiff
    @State private var expanded: Bool
    @State private var width: CGFloat = 0
    let stage: (() -> Void)?
    let staged: Bool
    let reveal: Bool
    let add: (String) -> Void

    init(file: FileDiff, initial: Bool, reveal: Bool, stage: (() -> Void)?, staged: Bool, add: @escaping (String) -> Void) {
        self.file = file; _expanded = State(initialValue: initial || reveal); self.add = add
        self.stage = stage; self.staged = staged; self.reveal = reveal
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(ReviewLine.rows(file)) { row in
                        let line = row.value
                        let tint = line.kind == .add ? Color(ns: Theme.green) : line.kind == .del ? Color(ns: Theme.red) : Color.secondary
                        Button {
                            let location = row.number.map { (line.kind == .del ? " (old line " : " (line ") + String($0) + ")" } ?? ""
                            add("\(file.path)\(location)\n\(row.sign)\(line.text.prefix(2000))")
                        } label: {
                            HStack(spacing: 5) {
                                Text(row.number.map(String.init) ?? "").foregroundStyle(.tertiary).frame(width: 37, alignment: .trailing)
                                Text(row.sign).foregroundStyle(tint)
                                Text(row.source).foregroundStyle(line.kind == .hunk ? .secondary : .primary)
                            }.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                                .font(.system(size: 11.5, design: .monospaced)).padding(.vertical, 2)
                                .frame(minWidth: width, maxWidth: .infinity, alignment: .leading)
                                .background(tint.opacity(0.09)).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if file.lines.count > 1500 { Text("Showing the first 1,500 lines").font(.caption) }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        } label: {
            HStack {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                Spacer()
                DiffCounts(added: file.added, removed: file.removed)
                if let stage {
                    Button(action: stage) { Image(systemName: "plus.square") }
                        .buttonStyle(.plain).help("Stage changes in this file…").accessibilityLabel("Stage file")
                } else if staged {
                    Image(systemName: "checkmark.square").foregroundStyle(.secondary).help("Staged")
                }
            }.font(.callout)
        }.onChange(of: reveal) { _, show in if show { expanded = true } }
    }
}

private struct ReviewOutput: View {
    @ObservedObject var run: ShellRun
    let refresh: () -> Void

    var body: some View {
        ScrollView {
            Text((run.running ? "Running" : run.exitCode == 0 ? "Finished" : "Failed") + "\n" + String((run.stdout + run.stderr).suffix(1000)))
                .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxHeight: 85).padding(8).onChange(of: run.exitCode, initial: true) { _, exit in if exit != nil { refresh() } }
    }
}
