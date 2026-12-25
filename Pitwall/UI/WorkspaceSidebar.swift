import SwiftUI

enum HeaderArt: String, CaseIterable {
    case summit = "Summit", sunset = "Sunset", glacier = "Glacier", none = "None"

    private var image: Image? {
        switch self {
        case .summit: Image(.headerSummit)
        case .sunset: Image(.headerSunset)
        case .glacier: Image(.headerGlacier)
        case .none: nil
        }
    }

    var preview: some View {
        Color(ns: Theme.sidebarFill)
            .overlay {
                if let image {
                    image.resizable().interpolation(.none).scaledToFill()
                }
            }
            .clipped()
    }
}

struct SidebarHeader: View {
    @ObservedObject var model: AppModel
    var settings = false
    @AppStorage("sidebarHeader", store: UserDefaults.pitwall) private var header: HeaderArt = .summit

    var body: some View {
        HStack(alignment: settings ? .firstTextBaseline : .center, spacing: settings ? 7 : 4) {
            Text("Pitwall").font(.system(size: 19, weight: .bold)).tracking(-0.6)
            if settings {
                Text("Settings").font(.system(size: 13, weight: .medium)).opacity(0.8)
            } else {
                Button { model.showSettings() } label: {
                    Image(systemName: "gearshape").font(.system(size: 13, weight: .medium))
                        .offset(y: -1) // Match the wordmark's optical center within the hit area.
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Settings  ⌘,").accessibilityLabel("Settings")
            }
            Spacer()
        }
        .foregroundStyle(header == .none ? Color.primary : .white)
        .padding(.horizontal, 17).padding(.bottom, 13)
        .frame(height: 84, alignment: .bottom)
        .background {
            header.preview
            if header != .none {
                LinearGradient(colors: [.black.opacity(0.38), .clear], startPoint: .leading, endPoint: .trailing)
            }
        }
    }
}

struct WorkspaceSidebar<Content: View>: View {
    @ObservedObject var model: AppModel
    @AppStorage("workspaceRail", store: UserDefaults.pitwall) private var rail = true
    @ViewBuilder var content: (Bool) -> Content

    var body: some View {
        VStack(spacing: 0) {
            SidebarHeader(model: model)
            HStack(spacing: 0) {
                if rail {
                    WorkspaceRail(model: model)
                    Divider().opacity(0.6)
                }
                VStack(spacing: 0) {
                    ModeSwitch(model: model).padding(.horizontal, 10).padding(.top, 12)
                    content(rail)
                }
            }
        }
        .frame(width: AppModel.sidebarWidth(rail: rail))
        .onChange(of: rail) { _, _ in
            if model.fullScreen { model.controller?.layoutAll(live: false) }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(ns: Theme.sidebarFill))
    }
}

private struct WorkspaceRail: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(Array(model.store.boards.enumerated()), id: \.element.id) { i, board in
                        WorkspaceRailButton(model: model, board: board, index: i).id(board.id)
                    }
                    Button(action: model.addBoard) {
                        Image(systemName: "plus").frame(width: 32, height: 32).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Add workspace  ⇧⌘O").accessibilityLabel("Add workspace")
                }
                .padding(.vertical, 11)
            }
            .scrollIndicators(.hidden)
            .onChange(of: model.boardID, initial: true) { _, id in proxy.scrollTo(id) }
        }
        .frame(width: 49)
        .background(Color.black.opacity(0.045))
    }
}

struct WorkspaceRailButton: View {
    @ObservedObject var model: AppModel
    let board: Board
    let index: Int
    @State private var pickingWorkspace = false

    var body: some View {
        let activity = model.activity(on: board)
        let chats = board.harness?.sessions ?? []
        let waiting = activity.waiting + chats.filter { $0.needsYou == true || $0.state == .waiting }.count
        let working = activity.working + chats.filter { $0.state == .working }.count
        let selected = board.id == model.boardID
        let shortcut = index < 9 ? "  ⌃⌘\(index + 1)" : ""
        let name = board.name.split(whereSeparator: { " -_".contains($0) })
        let label = name.count > 1 ? name.prefix(2).compactMap(\.first).map(String.init).joined() : String(board.name.prefix(2))
        let tint = Color(ns: Theme.boardColors[board.colorIndex % Theme.boardColors.count])
        return Button {
            if selected { pickingWorkspace.toggle() }
            else { model.controller?.switchBoard(board.id) }
        } label: {
            Text(board.options.monogram ?? label.uppercased()).font(.system(size: 11, weight: .bold)).lineLimit(1)
                .foregroundStyle(selected ? .white : Color.primary.opacity(0.85))
                .frame(width: 31, height: 31)
                .background(tint.opacity(selected ? 1 : 0.24), in: RoundedRectangle(cornerRadius: 9))
                .overlay(alignment: .bottomTrailing) {
                    if waiting > 0 {
                        Text("\(waiting)").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                            .padding(3).frame(minWidth: 15).background(Color(ns: Theme.amber), in: Capsule())
                            .offset(x: 4, y: 4)
                    } else if working > 0 {
                        Image(systemName: "clock.fill").font(.system(size: 12)).foregroundStyle(Color(ns: Theme.green))
                            .background(Color(ns: Theme.sidebarFill), in: Circle()).offset(x: 3, y: 3)
                    }
                }
                .frame(width: 49)
                .overlay(alignment: .leading) {
                    if selected { Capsule().fill(Color.primary).frame(width: 3, height: 21) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(board.name + shortcut + "\n" + WorkspacePicker.subtitle(board, activity: activity)
              + (selected ? "\nClick to find a workspace" : ""))
        .onChange(of: selected) { _, _ in pickingWorkspace = false }
        .popover(isPresented: $pickingWorkspace, arrowEdge: .trailing) {
            WorkspacePicker(model: model, close: { pickingWorkspace = false })
        }
        .accessibilityLabel("\(board.name), \(waiting) waiting, \(working) working")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("Workspace settings…") { model.showSettings(.workspace, board: board.id) }
            Button("Rename…") { model.renameBoard(board) }
            WorkspaceTabItems(model: model, boardID: board.id)
        }
    }
}

struct InsightsButton: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var service = WorkflowInsights.shared
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        Button {
            if model.panel == .insights { model.panel = nil }
            else { model.showInsights() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg").frame(width: 20)
                Text("Insights")
                Spacer()
                let count = service.pending(prefs).count
                if count > 0 {
                    Text("\(count)").font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(HoverFill(selected: model.panel == .insights))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
