import SwiftUI

/// The workspace switcher at the top of the Harness sidebar: every workspace
/// with its folder and what's going on in it (chats and wall agents), a search
/// field, and the keyboard (↑↓ ⏎, ⌃⌘1–9).
struct WorkspacePicker: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var store = Store.shared
    let close: () -> Void
    @State private var query = ""
    @State private var cursor = 0
    @FocusState private var searching: Bool

    private var boards: [Board] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return store.boards }
        return store.boards.filter { $0.name.lowercased().contains(q) || ($0.root?.lowercased().contains(q) ?? false) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.tertiary)
                TextField("Find a workspace", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .focused($searching)
                    .onSubmit { pick(cursor) }
                    .onKeyPress(.downArrow) { cursor = min(cursor + 1, boards.count - 1); return .handled }
                    .onKeyPress(.upArrow) { cursor = max(cursor - 1, 0); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                    .onChange(of: query) { _, _ in cursor = 0 }
            }
            .padding(.horizontal, 12).frame(height: 36)
            Divider().opacity(0.6)
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(Array(boards.enumerated()), id: \.element.id) { i, b in row(b, index: i) }
                    if boards.isEmpty {
                        Text("No workspace matches “\(query)”").font(.system(size: 12)).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: true)
            Divider().opacity(0.6)
            Button {
                close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { model.addBoard() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus").frame(width: 26)
                    Text("Add workspace…")
                    Spacer()
                }
                .font(.system(size: 13))
                .padding(.horizontal, 8).padding(.vertical, 7)
                .background(HoverFill())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(6)
        }
        .frame(width: 320)
        .onAppear {
            cursor = store.boards.firstIndex { $0.id == model.boardID } ?? 0
            searching = true
        }
    }

    private func pick(_ i: Int) {
        guard boards.indices.contains(i) else { return }
        let id = boards[i].id
        close()
        model.controller?.switchBoard(id)
    }

    private func row(_ b: Board, index i: Int) -> some View {
        let current = b.id == model.boardID
        let all = store.boards.firstIndex { $0.id == b.id } ?? 0
        return Button { pick(i) } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(ns: Theme.boardColors[b.colorIndex % Theme.boardColors.count]))
                    .frame(width: 26, height: 26)
                    .overlay(Text(b.name.prefix(1).uppercased()).font(.system(size: 12, weight: .bold)).foregroundStyle(.white))
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(b.name).font(.system(size: 13, weight: current ? .semibold : .regular)).lineLimit(1)
                        if current { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(ns: Theme.blue)) }
                        else if Windows.shared.isShown(b.id) {
                            Image(systemName: "macwindow.on.rectangle").font(.system(size: 10)).foregroundStyle(.secondary)
                                .help("Open in another tab")
                        }
                    }
                    Text(Self.subtitle(b, activity: model.activity(on: b)))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 6)
                WorkspaceBadges(board: b, activity: model.activity(on: b))
                if all < 9 {
                    Text("⌃⌘\(all + 1)").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(i == cursor ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { cursor = i } }
        .contextMenu { WorkspaceTabItems(model: model, boardID: b.id) }
        .accessibilityLabel("\(b.name)\(current ? ", current" : "")")
    }

    static func subtitle(_ b: Board, activity: BoardActivity) -> String {
        let folder = b.root.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "No folder"
        let chats = b.harness?.sessions.count ?? 0
        let agents = b.harness?.agents.count ?? 0
        var parts = [folder]
        if agents > 0 { parts.append("\(agents) agent\(agents == 1 ? "" : "s") · \(chats) chat\(chats == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}

/// What needs you and what's running in a workspace, chats and wall together.
struct WorkspaceBadges: View {
    let board: Board
    let activity: BoardActivity

    var body: some View {
        let sessions = board.harness?.sessions ?? []
        let needs = activity.waiting + sessions.filter { $0.needsYou == true || $0.state == .waiting }.count
        let working = activity.working + sessions.filter { $0.state == .working }.count
        HStack(spacing: 5) {
            if needs > 0 {
                Text("\(needs)").font(.system(size: 10, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color(ns: Theme.amber).opacity(0.25))).foregroundStyle(Color(ns: Theme.amberText))
                    .help("\(needs) need\(needs == 1 ? "s" : "") you")
            }
            if working > 0 {
                HStack(spacing: 3) {
                    Circle().fill(Color(ns: Theme.green)).frame(width: 6, height: 6)
                    Text("\(working)").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                }
                .help("\(working) working")
            }
        }
    }
}
