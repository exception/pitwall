import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var model: AppModel

    @ObservedObject private var approvals = ApprovalCenter.shared
    @ObservedObject private var chats = HarnessSessions.shared
    @State private var pickingWorkspace = false

    var body: some View {
        WorkspaceSidebar(model: model) { rail in
            VStack(alignment: .leading, spacing: 12) {
                if !rail { workspaceMenu }
                VStack(spacing: 1) {
                    inboxButton
                    Button {
                        model.workflowChoice = nil
                        model.showSettings(.workflows)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "point.3.connected.trianglepath.dotted").frame(width: 20)
                            Text("Workflows")
                            Spacer()
                            if let run = model.board.teamRun, !run.finished {
                                Text(run.needsUser ? "Needs you" : "Running").font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.horizontal, 10).padding(.vertical, 6).background(HoverFill()).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    InsightsButton(model: model)
                }
                if model.board.currentMode == .harness {
                    HarnessSidebar(model: model)
                } else {
                    codeSidebar
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
        }
        .padding(.top, model.topShift)
        .background(Color(ns: Theme.sidebarFill))
        .overlay(alignment: .trailing) { Color.primary.opacity(0.09).frame(width: 1) }
        .ignoresSafeArea()
    }

    /// Everything that needs the user, every workspace and both modes.
    private var inboxButton: some View {
        let n = InboxView.items(model: model).count
        return Button { model.inboxOpen.toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: "tray").frame(width: 20)
                Text("Inbox")
                Spacer()
                if n > 0 {
                    Text("\(n)").font(.system(size: 10, weight: .bold)).padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color(ns: Theme.amber).opacity(0.25))).foregroundStyle(Color(ns: Theme.amberText))
                }
                Text("⌘I").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(n > 0 ? "Inbox, \(n) items" : "Inbox")
    }

    private var workspaceMenu: some View {
        Button { pickingWorkspace.toggle() } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(ns: Theme.boardColors[model.board.colorIndex % Theme.boardColors.count]))
                    .frame(width: 24, height: 24)
                    .overlay(Text(model.board.name.prefix(1).uppercased()).font(.system(size: 11, weight: .bold)).foregroundStyle(.white))
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.board.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(model.board.root.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "No folder")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                let activity = model.activity(on: model.board)
                let peers = model.portalPeers(of: model.board)
                if activity != BoardActivity() || !peers.isEmpty {
                    BoardIndicators(activity: activity, portalTo: peers)
                }
                // Something elsewhere needs you.
                let others = model.store.boards.filter { $0.id != model.board.id }
                if others.contains(where: { b in model.activity(on: b).waiting > 0 || (b.harness?.sessions.contains { $0.needsYou == true || $0.state == .waiting } ?? false) }) {
                    Circle().fill(Color(ns: Theme.amber)).frame(width: 7, height: 7).help("Another workspace needs you")
                }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(HoverFill(selected: pickingWorkspace))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Workspace \(model.board.name)")
        .contextMenu {
            Button("Rename…") { model.renameBoard(model.board) }
            WorkspaceTabItems(model: model, boardID: model.boardID)
        }
        .popover(isPresented: $pickingWorkspace, arrowEdge: .bottom) {
            WorkspacePicker(model: model, close: { pickingWorkspace = false })
        }
    }

    private var codeSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            OtherMacsSection()
            Divider().padding(.horizontal, 8)
            HStack {
                Text("IN THIS WORKSPACE")
                    .font(.system(size: 10.5, weight: .semibold)).kerning(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.sortedTiles.isEmpty {
                    Text("\(model.sortedTiles.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, -6)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.sortedTiles) { t in
                        TileRow(tile: t, focused: model.focusedTileID == t.id) {
                            model.controller?.flyTo(tileID: t.id, fill: false)
                        }
                    }
                    if model.sortedTiles.isEmpty {
                        Text("Double-click the canvas or type a task below to start.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(10)
                    }
                }
            }
            .modifier(NoScrollEdge())
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

extension AppModel {
    func renameBoard(_ b: Board) {
        let alert = NSAlert()
        alert.messageText = "Rename workspace"
        let field = NSTextField(string: b.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty {
            store.update(b.id) { $0.name = field.stringValue }
        }
    }
}

/// The sidebar is flat: no scroll-edge hairline under the first row (macOS 26).
struct NoScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
    }
}

private struct BoardIndicators: View {
    let activity: BoardActivity
    let portalTo: [Board]

    var body: some View {
        HStack(spacing: 5) {
            if let peer = portalTo.first {
                Image(systemName: "hurricane")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(ns: Theme.boardColors[peer.colorIndex % Theme.boardColors.count]))
                    .help("Portals to " + portalTo.map(\.name).joined(separator: ", "))
                    .accessibilityLabel("Portals to " + portalTo.map(\.name).joined(separator: ", "))
            }
            if activity.working > 0 && activity.waiting + activity.failing + activity.done == 0 {
                Circle().fill(Color(ns: Theme.green)).frame(width: 7, height: 7)
                    .overlay(Circle().stroke(Color(ns: Theme.green).opacity(0.3), lineWidth: 3))
            } else if activity.background > 0 && activity.working + activity.waiting + activity.failing + activity.done == 0 {
                // Only background work: a hollow ring, live but nothing in front.
                Circle().stroke(Color(ns: Theme.green), lineWidth: 1.6).frame(width: 7, height: 7)
            }
            if activity.done > 0 { tag(activity.done, symbol: "checkmark", Theme.blue) }
            if activity.failing > 0 { tag(activity.failing, symbol: "exclamationmark", Theme.red) }
            if activity.waiting > 0 { count(activity.waiting, Theme.amber, text: Color(red: 0.1, green: 0.07, blue: 0.02)) }
        }
    }

    /// Softer, symbol-led chip for finished / failing.
    private func tag(_ n: Int, symbol: String, _ c: NSColor) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 9, weight: .heavy))
            Text("\(n)").font(.system(size: 11, weight: .bold).monospacedDigit())
                .contentTransition(.numericText(value: Double(n)))
        }
        .animation(Motion.when(.spring(duration: 0.3, bounce: 0.2)), value: n)
        .foregroundStyle(Color(ns: c))
        .padding(.horizontal, 6)
        .frame(minHeight: 18)
        .background(Capsule().fill(Color(ns: c).opacity(0.16)))
    }

    private func count(_ n: Int, _ c: NSColor, text: Color) -> some View {
        Text("\(n)")
            .font(.system(size: 11, weight: .bold).monospacedDigit())
            .contentTransition(.numericText(value: Double(n)))
            .animation(Motion.when(.spring(duration: 0.3, bounce: 0.2)), value: n)
            .foregroundStyle(text)
            .padding(.horizontal, n > 9 ? 5 : 0)
            .frame(minWidth: 18, minHeight: 18)
            .background(Capsule().fill(Color(ns: c)))
    }
}

struct TileRow: View {
    let tile: Tile
    let focused: Bool
    let action: () -> Void
    @State private var hover = false

    /// Agents and terminals carry a live state; files and pages don't.
    private var live: Bool { [.agent, .terminal, .remote, .run, .logs].contains(tile.kind) }

    var body: some View {
        let provider = tile.agentProvider
        HStack(spacing: 4) {
            Button(action: action) {
                HStack(spacing: 9) {
                    SidebarAgentMark(icon: provider.map(PickerIcon.agent)) { leading }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tile.displayName).lineLimit(1).truncationMode(.middle)
                            .accessibilityLabel([tile.displayName, provider?.title, live ? tile.state.label : nil]
                                .compactMap { $0 }.joined(separator: ", "))
                        if let sub = subtitle {
                            sub.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if let since = elapsed {
                        Text(since)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let wt = tile.worktreePath {
                WorktreeButton(path: wt, visible: hover || focused)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(tile.state == .waiting ? Color(ns: Theme.amber).opacity(0.14)
                  : focused ? Color.primary.opacity(0.07) : hover ? Color.primary.opacity(0.04) : .clear))
        .onHover { hover = $0 }
        .help(help(provider: provider))
    }

    /// A state dot for things that run, a kind icon for everything else.
    @ViewBuilder private var leading: some View {
        if live {
            Circle().fill(Color(ns: Theme.color(for: tile.state))).frame(width: 8, height: 8)
        } else {
            Image(systemName: Self.icon(tile.kind, target: tile.target))
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
        }
    }

    private var subtitle: Text? {
        if tile.state == .waiting, let m = tile.statusMessage { return Text(m) }
        guard tile.worktreePath != nil else { return nil }
        let b = tile.branch ?? ""
        // A worktree on a detached HEAD reports a commit, not a branch.
        if b.isEmpty { return Text(Image(systemName: "arrow.triangle.branch")) + Text(" worktree") }
        if Self.looksLikeCommit(b) {
            return Text(Image(systemName: "smallcircle.filled.circle")) + Text(" detached at ") + Text(b.prefix(7)).monospaced()
        }
        return Text(Image(systemName: "arrow.triangle.branch")) + Text(" " + b)
    }

    /// How long it's been in its state, while that still means something.
    private var elapsed: String? {
        guard live, tile.state != .idle else { return nil }
        if tile.state == .done, Date().timeIntervalSince(tile.stateSince) > 12 * 3600 { return nil }
        return tile.stateSince.elapsedShort
    }

    private func help(provider: AgentKind?) -> String {
        var parts = [tile.displayName]
        if let provider { parts.append(provider.title) }
        if let t = tile.target, !live { parts.append((t as NSString).abbreviatingWithTildeInPath) }
        if let wt = tile.worktreePath { parts.append((wt as NSString).abbreviatingWithTildeInPath) }
        return parts.joined(separator: "\n")
    }

    static func looksLikeCommit(_ s: String) -> Bool {
        (7...40).contains(s.count) && s.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    static func icon(_ kind: TileKind, target: String?) -> String {
        switch kind {
        case .image: return "photo"
        case .browser: return "globe"
        case .diff, .compare: return "plus.forwardslash.minus"
        case .pr: return "arrow.triangle.pull"
        case .note:
            let ext = ((target ?? "") as NSString).pathExtension.lowercased()
            return ["html", "htm"].contains(ext) ? "doc.richtext" : "doc.text"
        case .code: return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

/// Opens a tile's worktree in Finder.
struct WorktreeButton: View {
    let path: String
    let visible: Bool
    @State private var hover = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
        } label: {
            Image(systemName: "folder")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hover ? .primary : .secondary)
                .frame(width: 22, height: 20)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hover ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(visible || hover ? 1 : 0.45)
        .onHover { hover = $0 }
        .help("Open worktree in Finder\n" + (path as NSString).abbreviatingWithTildeInPath)
        .accessibilityLabel("Open worktree in Finder")
    }
}

// MARK: - Toolbar

private extension View {
    func workspaceSurface(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(Color(ns: Theme.tile)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.10)))
            .shadow(color: .black.opacity(0.1), radius: 12, y: 4)
    }
}

struct ToolbarPill: View {
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Text(model.board.name).fontWeight(.semibold)
            let agents = model.board.tiles.filter { $0.kind == .agent }.count
            if agents > 0 { Text("\(agents) agent\(agents == 1 ? "" : "s")").foregroundStyle(.secondary) }
            if Prefs.shared.showCost && model.boardCost >= 0.01 { Text(String(format: "$%.2f", model.boardCost)).foregroundStyle(.secondary).monospacedDigit() }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .workspaceSurface(radius: 13)
    }
}

struct TrailingControls: View {
    @ObservedObject var model: AppModel
    @ObservedObject var zoomLevel: ZoomLevel

    var body: some View {
        HStack(spacing: 8) {
            if model.attentionCount > 0 {
                Button { model.inboxOpen.toggle() } label: {
                    HStack(spacing: 8) {
                        Circle().fill(Color(ns: Theme.amber)).frame(width: 7, height: 7)
                        Text("\(model.attentionCount) need\(model.attentionCount == 1 ? "s" : "") you").fontWeight(.semibold)
                        Text("⌘J").font(.system(size: 11, design: .monospaced)).opacity(0.7)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .foregroundStyle(Color(ns: Theme.amberText))
                    .workspaceSurface(radius: 13)
                }
                .buttonStyle(.plain)
                .help("Open the Inbox (⌘I)\n⌘J jumps to the next agent")
            }
            Button { model.controller?.zoomToFit() } label: {
                Text("\(Int((zoomLevel.value * 100).rounded()))%")
                    .font(.system(size: 12).monospacedDigit())
                    .frame(width: 54, height: 40)
                    .workspaceSurface(radius: 13)
            }
            .buttonStyle(.plain)
            .help("Zoom to fit (⌘0 for 100%)")
        }
    }
}

// MARK: - Dispatch bar

struct DispatchBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var draft: DispatchDraft
    @ObservedObject private var agents = AgentAvailability.shared
    @FocusState private var focused: Bool
    @State private var highlight = false
    @StateObject private var catalog = SlashCatalog()
    @State private var slashIndex = 0
    /// Esc closes the `/` menu until the text stops starting with `/`.
    @State private var slashDismissed = false
    @State private var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showSlash {
                SlashMenu(commands: slashMatches, selected: min(slashIndex, slashMatches.count - 1), onPick: complete)
            }
            if !draft.images.isEmpty && model.dispatchAgent != .shell {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(draft.images, id: \.self) { url in
                            AttachmentThumb(url: url) { draft.images.removeAll { $0 == url } }
                        }
                    }
                    .padding(.top, 6)
                }
            }
            TextField(placeholder, text: $draft.text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit { model.dispatch() }
                // ↩ starts the agent; ⇧↩ / ⌘↩ add a new line at the cursor.
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { insertNewline(); return .handled }
                    // With the `/` menu open, ↩ completes the highlighted command;
                    // once it's typed out in full, ↩ starts the agent as usual.
                    guard showSlash, let c = selectedSlash,
                          c.name.lowercased() != slashQuery?.lowercased() else { return .ignored }
                    complete(c)
                    return .handled
                }
                .onKeyPress(.tab) {
                    guard showSlash, let c = selectedSlash else { return .ignored }
                    complete(c)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard showSlash else { return .ignored }
                    slashIndex = (min(slashIndex, slashMatches.count - 1) + 1) % slashMatches.count
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard showSlash else { return .ignored }
                    slashIndex = (min(slashIndex, slashMatches.count - 1) - 1 + slashMatches.count) % slashMatches.count
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard showSlash else { return .ignored }
                    slashDismissed = true
                    return .handled
                }
                .onChange(of: draft.text) { _, text in
                    slashIndex = 0
                    if !text.hasPrefix("/") { slashDismissed = false }
                    if text == "/" { catalog.refresh(repo: model.dispatchRepo ?? model.board.root) }
                }
                .background {
                    // ⌘↩ is a key equivalent (View ▸ Center Stage), so it never reaches
                    // onKeyPress; a shortcut that only exists while typing wins over the menu.
                    if focused {
                        Button("", action: insertNewline)
                            .keyboardShortcut(.return, modifiers: .command)
                            .opacity(0).frame(width: 0, height: 0)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.top, 4)
            HStack(spacing: 6) {
                ChipPicker(icon: .symbol("folder"), title: repoLabel, options: repoOptions, selected: model.dispatchRepo ?? model.board.root ?? "") { v in
                    if v == "__choose__" { model.chooseFile(directories: true) { model.dispatchRepo = $0.path } }
                    else { model.dispatchRepo = v == model.board.root ? nil : v }
                }
                if model.dispatchAgent != .shell {
                    ChipPicker(icon: .symbol("arrow.triangle.branch"), title: branchLabel,
                               options: [
                                .init(value: "worktree", icon: .symbol("arrow.triangle.branch"), title: "New worktree",
                                      subtitle: "Its own branch in .worktrees/ — parallel agents never collide"),
                                .init(value: "current", icon: .symbol("point.topleft.down.to.point.bottomright.curvepath"), title: "Current branch",
                                      subtitle: "Works directly in the folder's checked-out branch"),
                               ],
                               selected: model.dispatchWorktree ? "worktree" : "current") { model.dispatchWorktree = $0 == "worktree" }
                }
                if model.dispatchAgent != .shell {
                    ChipPicker(icon: .symbol("square.stack.3d.up"), title: compact || model.dispatchCount == 1 ? "×\(model.dispatchCount)" : "×\(model.dispatchCount) attempts",
                               options: [
                                .init(value: "1", icon: .symbol("1.circle"), title: "One agent", subtitle: "The usual"),
                                .init(value: "2", icon: .symbol("2.circle"), title: "Two attempts", subtitle: "Same task in 2 worktrees, then pick the best"),
                                .init(value: "3", icon: .symbol("3.circle"), title: "Three attempts", subtitle: "Same task in 3 worktrees, then pick the best"),
                               ],
                               selected: String(model.dispatchCount)) { model.dispatchCount = Int($0) ?? 1 }
                }
                ChipPicker(icon: .agent(model.dispatchAgent), title: compact && model.dispatchAgent == .claude ? "Claude" : model.dispatchAgent.title,
                           options: agentOptions,
                           selected: model.dispatchAgent.rawValue) { model.dispatchAgent = AgentKind(rawValue: $0) ?? .claude }
                Spacer()
                Button(action: model.dispatch) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary))
                }
                .buttonStyle(.plain)
                .help("Start (↩)\n⌘↩ for a new line")
                .accessibilityLabel("Start agent")
            }
        }
        .padding(.leading, 18).padding(.trailing, 10).padding(.vertical, 10)
        .frame(minWidth: 0, maxWidth: 640)
        .workspaceSurface(radius: 18)
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 565 }) { compact = $0 }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Color(ns: Theme.amber).opacity(highlight ? 0.9 : 0), lineWidth: 2))
        .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in
            guard model.dispatchAgent != .shell else { return false }
            for p in providers {
                if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url, ImageAttachments.imageExtensions.contains(url.pathExtension.lowercased()) else { return }
                        DispatchQueue.main.async { model.attachToDispatch([url]) }
                    }
                } else {
                    p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                        guard let data, let rep = NSBitmapImageRep(data: data),
                              let png = rep.representation(using: .png, properties: [:]),
                              let url = ImageAttachments.save(png) else { return }
                        DispatchQueue.main.async { model.attachToDispatch([url]) }
                    }
                }
            }
            return true
        }
        .onReceive(agents.$missing) { missing in
            // Codex was the default (or picked) but isn't installed: start Claude instead.
            if missing.contains(model.dispatchAgent) { model.dispatchAgent = .claude }
        }
        .onChange(of: model.dispatchFocused) { _, f in
            guard f else { return }
            focused = true
            model.dispatchFocused = false
            withAnimation(.easeOut(duration: 0.15)) { highlight = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(.easeOut(duration: 0.4)) { highlight = false } }
        }
    }

    /// Only agents this Mac can run: no Codex row if `codex` isn't installed.
    private var agentOptions: [ChipPicker.Option] {
        func option(_ kind: AgentKind, _ subtitle: String) -> ChipPicker.Option {
            .init(value: kind.rawValue, icon: .agent(kind), title: kind.title, subtitle: subtitle)
        }
        var out = [option(.claude, "Live status, sub-agents and canvas tools")]
        if agents.isInstalled(.codex) {
            out.append(option(.codex, "OpenAI Codex CLI"))
        }
        out.append(option(.shell, "Run any command in a new terminal"))
        return out
    }

    private func insertNewline() {
        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
    }

    private var branchLabel: String {
        if compact { return model.dispatchWorktree ? "Worktree" : "Current" }
        return model.dispatchWorktree ? "New worktree" : "Current branch"
    }

    private var placeholder: String {
        if model.dispatchAgent == .shell { return "Command to run…" }
        if !draft.images.isEmpty { return "What should the agent do with this?" }
        if compact { return "What should a new agent work on?" }
        return model.dispatchAgent == .claude
            ? "What should a new agent work on? (/ for skills, ⌘V to attach an image)"
            : "What should a new agent work on? (⌘V to attach an image)"
    }

    // MARK: `/` menu

    /// What's typed after a leading `/`, while the command name is still being typed.
    private var slashQuery: String? {
        let t = draft.text
        guard model.dispatchAgent == .claude, t.hasPrefix("/"), !t.contains(where: \.isWhitespace) else { return nil }
        return String(t.dropFirst())
    }

    private var slashMatches: [SlashCommand] {
        slashQuery.map { SlashCommands.matches($0, in: catalog.commands) } ?? []
    }

    private var showSlash: Bool { focused && !slashDismissed && !slashMatches.isEmpty }

    private var selectedSlash: SlashCommand? {
        let m = slashMatches
        return m.isEmpty ? nil : m[min(slashIndex, m.count - 1)]
    }

    private func complete(_ c: SlashCommand) {
        draft.text = "/" + c.name + " "
        focused = true
    }

    private var repoOptions: [ChipPicker.Option] {
        var seen = Set<String>()
        var out: [ChipPicker.Option] = []
        let paths = ([model.board.root] + model.store.boards.map(\.root)).compactMap { $0 }
        for p in paths where !seen.contains(p) {
            seen.insert(p)
            out.append(.init(value: p, icon: .symbol("folder"), title: (p as NSString).lastPathComponent,
                             subtitle: (p as NSString).abbreviatingWithTildeInPath))
        }
        out.append(.init(value: "__choose__", icon: .symbol("folder.badge.plus"), title: "Choose folder…", subtitle: nil))
        return out
    }

    private var repoLabel: String {
        let p = model.dispatchRepo ?? model.board.root ?? NSHomeDirectory()
        return (p as NSString).lastPathComponent
    }
}

/// Skills and commands matching the `/` typed into the dispatch bar.
struct SlashMenu: View {
    let commands: [SlashCommand]
    let selected: Int
    let onPick: (SlashCommand) -> Void
    @State private var hovered: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(commands.enumerated()), id: \.element.id) { i, c in
                        row(c, active: i == selected).id(c.id)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: min(CGFloat(commands.count), 6) * 44 + 4)
            .onChange(of: selected) { _, i in
                guard commands.indices.contains(i) else { return }
                proxy.scrollTo(commands[i].id)
            }
        }
        .padding(.top, 4)
        .padding(.trailing, 8)
        .overlay(alignment: .bottom) { Divider().offset(y: 5) }
    }

    private func row(_ c: SlashCommand, active: Bool) -> some View {
        Button { onPick(c) } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("/" + c.name).font(.system(size: 13, weight: .medium, design: .monospaced)).lineLimit(1)
                        if let hint = c.argumentHint, !hint.isEmpty {
                            Text(hint).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                    }
                    if !c.description.isEmpty {
                        Text(c.description).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(c.source.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).frame(height: 18)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(active ? 0.1 : (hovered == c.id ? 0.06 : 0))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? c.id : (hovered == c.id ? nil : hovered) }
        .help(c.description)
    }
}

/// A pasted image waiting to go out with the next agent.
struct AttachmentThumb: View {
    let url: URL
    let onRemove: () -> Void
    @State private var hover = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let img = NSImage(contentsOf: url) {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.primary))
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .opacity(hover ? 1 : 0.85)
            .help("Remove image")
            .accessibilityLabel("Remove image")
        }
        .padding(.trailing, 6)
        .onHover { hover = $0 }
        .help(url.lastPathComponent)
    }
}

/// A pill that opens a glass popover of rich options.
struct ChipPicker: View {
    struct Option: Identifiable {
        var value: String
        var icon: PickerIcon
        var title: String
        var subtitle: String?
        var id: String { value }
    }
    let icon: PickerIcon
    let title: String
    let options: [Option]
    let selected: String
    let onSelect: (String) -> Void
    @State private var open = false
    @State private var hovered: String?

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                Chip(text: title, icon: icon, trailingChevron: true, active: open)
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(options) { o in
                    Button {
                        open = false
                        onSelect(o.value)
                    } label: {
                        HStack(alignment: .center, spacing: 10) {
                            o.icon.image(size: 17)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(o.title).font(.system(size: 13, weight: .medium))
                                if let sub = o.subtitle {
                                    Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 12)
                            if o.value == selected {
                                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(hovered == o.value ? Color.primary.opacity(0.07) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovered = $0 ? o.value : (hovered == o.value ? nil : hovered) }
                }
            }
            .padding(6)
            .frame(minWidth: 280)
        }
    }
}

struct Chip: View {
    let text: String
    let icon: PickerIcon
    var trailingChevron = false
    var active = false
    @State private var hover = false
    var body: some View {
        HStack(spacing: 6) {
            icon.image(size: 14).font(.system(size: 11, weight: .medium))
            Text(text).font(.system(size: 12, weight: .medium)).lineLimit(1)
            if trailingChevron {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.55)
            }
        }
        .padding(.horizontal, 9).frame(height: 30)
        .background(Capsule().fill(Color.primary.opacity(active ? 0.14 : (hover ? 0.11 : 0.07))))
        .contentShape(Capsule())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

// MARK: - Toasts

struct ToastStack: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 10) {
            ForEach(model.toasts) { t in ToastView(toast: t, model: model) }
        }
        .frame(width: 310, alignment: .topTrailing)
        // In Harness mode, stay clear of the loadout column.
        .padding(.trailing, model.board.currentMode == .harness && model.loadoutOpen && model.panel != .insights && model.selectedSession != nil ? 300 : 0)
        .animation(.snappy, value: model.loadoutOpen)
        // The open Inbox already lists them, in the same corner.
        .opacity(model.inboxOpen ? 0 : 1)
        .allowsHitTesting(!model.inboxOpen)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.toasts)
    }
}

struct ToastView: View {
    let toast: Toast
    @ObservedObject var model: AppModel

    var isPermission: Bool {
        if let sid = toast.chatSessionID {
            // Allow/Deny buttons only for permission asks; a question opens the chat.
            return HarnessSessions.shared.existing(sid)?.openAsks.contains { !$0.isQuestion } == true
        }
        if let id = toast.tileID, ApprovalCenter.shared.pending(for: id) != nil { return true }
        return toast.body.localizedCaseInsensitiveContains("permission")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(toast.title).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Button { model.dismiss(toast) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
            }
            Text(toast.body).foregroundStyle(.secondary).lineLimit(3)
            if toast.tileID != nil || toast.chatSessionID != nil {
                HStack(spacing: 6) {
                    if toast.portalID != nil {
                        Spacer(minLength: 0)
                        Button("Jump") { model.jump(toast) }.buttonStyle(.action(.primary))
                    } else if isPermission {
                        Button("Go to") { model.goTo(toast) }.buttonStyle(.action(.secondary))
                        Spacer(minLength: 0)
                        Button("Deny") { model.answer(toast, allow: false) }.buttonStyle(.action(.destructive))
                        Button("Allow") { model.answer(toast, allow: true) }.buttonStyle(.action(.primary))
                    } else {
                        Spacer(minLength: 0)
                        Button("Go to") { model.goTo(toast) }.buttonStyle(.action(.primary))
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 300)
        .background(Color(ns: Theme.tile), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.primary.opacity(0.12)))
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    private var color: Color {
        switch toast.kind {
        case .attention: return Color(ns: Theme.amber)
        case .error: return Color(ns: Theme.red)
        case .info: return Color(ns: Theme.blue)
        }
    }
}

// MARK: - New tile picker

struct PickerView: View {
    @ObservedObject var model: AppModel
    @State private var query = ""
    @FocusState private var focused: Bool

    struct Item: Identifiable {
        let kind: TileKind
        let name: String
        let glyph: String
        let key: String
        var server = false
        var id: String { name }
    }

    let items: [Item] = [
        .init(kind: .agent, name: "Agent", glyph: "sparkle", key: "a"),
        .init(kind: .terminal, name: "Terminal", glyph: "terminal", key: "t"),
        .init(kind: .browser, name: "Browser", glyph: "globe", key: "b"),
        .init(kind: .note, name: "Note", glyph: "text.alignleft", key: "n"),
        .init(kind: .code, name: "File", glyph: "curlybraces", key: "f"),
        .init(kind: .diff, name: "Diff", glyph: "plusminus", key: "d"),
        .init(kind: .logs, name: "Watch", glyph: "waveform.path.ecg", key: "w"),
        .init(kind: .pr, name: "Pull request", glyph: "arrow.triangle.pull", key: "p"),
        .init(kind: .logs, name: "Dev server", glyph: "server.rack", key: "s", server: true),
    ]

    var body: some View {
        VStack(spacing: 8) {
            TextField("Agent task, file, URL, or command…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
                .focused($focused)
                .onSubmit { model.pickerSubmit(query) }
                .onExitCommand { model.pickerPoint = nil }
                .onKeyPress { press in
                    // Single keys pick a type while the field is empty.
                    guard query.isEmpty, press.modifiers.isEmpty else { return .ignored }
                    let c = press.characters.lowercased()
                    if let item = items.first(where: { $0.key == c }) { choose(item); return .handled }
                    if c == "g" { model.pickerPoint = nil; model.controller?.newFrame(); return .handled }
                    return .ignored
                }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(items) { item in
                    Button { choose(item) } label: {
                        VStack(spacing: 6) {
                            Image(systemName: item.glyph)
                                .font(.system(size: 15, weight: .medium))
                                .frame(width: 34, height: 34)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(item.kind == .agent ? 0.85 : 0.07)))
                                .foregroundStyle(item.kind == .agent ? Color(nsColor: .windowBackgroundColor) : .primary)
                            Text(item.name).font(.system(size: 12, weight: .medium))
                            Text(item.key.uppercased()).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button { model.pickerPoint = nil; model.controller?.newFrame() } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "rectangle.dashed").font(.system(size: 15, weight: .medium))
                            .frame(width: 34, height: 34)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07)))
                        Text("Frame").font(.system(size: 12, weight: .medium))
                        Text("G").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text(hint).font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
        }
        .padding(10)
        .frame(width: 400)
        .pitwallGlass(cornerRadius: 22)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    private func choose(_ item: Item) {
        if item.server {
            let at = model.pickerPoint?.world
            model.pickerPoint = nil
            model.controller?.promptServer(at: at)
        } else {
            model.pick(item.kind)
        }
    }

    private var hint: String {
        let s = query.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return "Return opens a terminal. Type a sentence to start an agent." }
        if s.hasPrefix("http") || s.hasPrefix("localhost") { return "Return opens a browser tile" }
        if s.hasPrefix("/") || s.hasPrefix("~") { return "Return opens this path" }
        return AppModel.looksLikeCommand(s) ? "Return runs this command in a terminal" : "Return starts a Claude Code agent with this task"
    }
}
