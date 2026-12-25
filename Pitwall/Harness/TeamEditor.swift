import SwiftUI

struct TeamEditor: View {
    @ObservedObject var model: AppModel
    @State private var graph: TeamWorkflow
    @State private var selected: String?
    @State private var connection: String?
    @State private var task = ""
    @State private var confirm = false
    @State private var delete = false
    @State private var stop = false
    @State private var viewingRun: Bool
    private var board: Board { model.board }
    private var runner: TeamRunner { .shared }
    private var saved: [TeamWorkflow] { board.teams ?? [] }

    init(model: AppModel) {
        self.model = model
        let graph = model.workflowChoice.flatMap { name in model.board.teams?.first { $0.name.lowercased() == name.lowercased() } }
            ?? model.board.teams?.first ?? .template(test: model.board.options.test)
        _graph = State(initialValue: graph)
        _selected = State(initialValue: graph.steps.first?.id)
        _viewingRun = State(initialValue: model.board.teamRun?.finished == false && model.workflowChoice == nil)
    }

    private func choose(_ team: TeamWorkflow) {
        graph = team; selected = team.steps.first?.id; connection = nil; viewingRun = false
    }

    private func save() {
        let copy = graph
        model.store.update(board.id) { b in
            var teams = b.teams ?? []
            if let i = teams.firstIndex(where: { $0.id == copy.id }) { teams[i] = copy }
            else { teams.append(copy) }
            b.teams = teams
        }
        model.store.checkpoint(board.id)
    }

    var body: some View {
        HStack {
            Menu("Workflows") {
                Button("New empty workflow") { choose(TeamWorkflow()) }
                Button("Build and review template") { choose(.template(test: board.options.test)) }
                Button("Import agent handoffs from Code") { choose(.capture(board)) }
                    .disabled(!board.tiles.contains { $0.kind == .agent })
                Divider()
                ForEach(saved) { team in Button(team.name) { choose(team) } }
            }.fixedSize()
            Spacer()
            if board.teamRun != nil {
                Picker("Page", selection: $viewingRun) { Text("Editor").tag(false); Text("Latest run").tag(true) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 190)
            }
        }
        if viewingRun, let run = board.teamRun {
            progress(run)
        } else {
            HStack {
                TextField("Workflow name", text: $graph.name)
                Button("Save") { save() }.disabled(graph.problem != nil || saved.contains(graph))
                Button(role: .destructive) { delete = true } label: { Image(systemName: "trash") }
                    .disabled(!saved.contains { $0.id == graph.id }).help("Delete workflow")
            }
            HStack {
                Menu("Add step") {
                    ForEach(TeamStep.Kind.allCases, id: \.self) { kind in
                        Button(kind.rawValue) {
                            let step = TeamStep(kind: kind, title: kind.rawValue, prompt: "", position: .init(x: 24, y: (graph.steps.map(\.position.y).max() ?? -80) + 100))
                            graph.steps.append(step)
                            selected = step.id
                        }
                    }
                }.fixedSize()
                if connection != nil { Button("Cancel link") { connection = nil } }
                Text(connection == nil ? "Drag steps to arrange. Use the link button to connect." : "Select a destination to add or remove this connection.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            WorkflowCanvas(graph: graph, selected: connection ?? selected, select: { id in
                if let from = connection { graph.connect(from, id); connection = nil }
                selected = id
            }, link: { connection = $0 }, move: { id, position in
                guard let i = graph.steps.firstIndex(where: { $0.id == id }) else { return }
                graph.steps[i].position = position
            })
            if let current = graph.steps.first(where: { $0.id == selected }) {
                stepEditor(Binding(get: { graph.steps.first { $0.id == current.id } ?? current }, set: { updated in
                    if let i = graph.steps.firstIndex(where: { $0.id == current.id }) { graph.steps[i] = updated }
                })).id(current.id)
            }
            if let message = graph.problem { Text(message).foregroundStyle(.orange) }
            Card {
                TextField("Task for the team", text: $task, axis: .vertical).lineLimit(2...6)
                HStack {
                    Text(board.root ?? "Choose a project folder in Workspace settings.").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if board.teamRun?.finished == false { Button("Open active run") { viewingRun = true } }
                    else {
                        Button("Run workflow…") { confirm = true }.buttonStyle(.borderedProminent)
                            .disabled(graph.problem != nil || board.root == nil || task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        Color.clear.frame(height: 1)
            .alert("Start \(graph.name)?", isPresented: $confirm) {
                Button("Save and start") { save(); runner.run(graph, task: task, on: board); viewingRun = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Steps share \(board.root ?? "") and pass their results to linked steps. Commands run directly on this Mac when ready.\n\n" +
                     graph.steps.filter { $0.kind == .shell }.map(\.prompt).joined(separator: "\n"))
            }
            .confirmationDialog("Remove this workflow? Its chats will stay.", isPresented: $delete) {
                Button("Delete", role: .destructive) {
                    model.store.update(board.id) { $0.teams?.removeAll { $0.id == graph.id } }
                    choose(TeamWorkflow())
                }
            }
            .confirmationDialog("Stop the workflow and its active steps?", isPresented: $stop) {
                Button("Stop run", role: .destructive) { runner.stop(board) }
            }
    }

    private func stepEditor(_ step: Binding<TeamStep>) -> some View {
        Card {
            HStack {
                TextField("Step name", text: step.title)
                Picker("Type", selection: step.kind) {
                    ForEach(TeamStep.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
                Button("Remove") { graph.remove(step.wrappedValue.id); selected = nil; connection = nil }
            }
            TextField(step.wrappedValue.kind == .shell ? "Shell command" : "Instructions", text: step.prompt, axis: .vertical).lineLimit(2...8)
            HStack {
                if !step.wrappedValue.inputs.isEmpty {
                    Picker("Run when", selection: step.condition) {
                        ForEach(TeamStep.Condition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.fixedSize()
                }
                if step.wrappedValue.kind.provider != nil { Toggle("Read only", isOn: step.readOnly) }
            }
        }
    }

    @ViewBuilder private func progress(_ run: TeamRun) -> some View {
        HStack {
            Text(run.workflow.name).font(.headline)
            Spacer()
            if run.finished { Text(run.results.values.contains { $0.status == .failed || $0.status == .stopped } ? "Ended with issues" : "Finished") }
            else {
                Button(run.paused ? "Resume" : "Pause") { runner.change(board.id) { $0.paused.toggle() } }
                Button("Stop…") { stop = true }
            }
        }
        Text(run.task).foregroundStyle(.secondary)
        if run.paused { Text("New steps are paused. Active agents can finish.").foregroundStyle(.orange) }
        ForEach(run.workflow.steps) { step in
            let result = run.results[step.id]
            Card {
                HStack {
                    Text(step.title).fontWeight(.semibold)
                    Text(result?.status.rawValue.capitalized ?? "Pending").foregroundStyle(.secondary)
                    Spacer()
                    if let id = result?.chatID, model.harness.session(id) != nil {
                        Button("Open chat") { model.openChat(board: board.id, session: id) }
                    }
                }
                if result?.status == .approval || result?.status == .uncertain {
                    Text(result?.status == .approval ? step.prompt : "Confirm this step completed before continuing.")
                    HStack {
                        Button("Stop run") { runner.stop(board) }
                        Button(result?.status == .approval ? "Approve" : "Mark complete") {
                            runner.change(board.id) { $0.results[step.id] = .init(status: .succeeded, output: "Confirmed by user") }
                        }.buttonStyle(.borderedProminent)
                    }
                }
                if let text = result?.output, !text.isEmpty { Text(text).textSelection(.enabled).font(.callout) }
            }
        }
    }
}

private struct WorkflowCanvas: View {
    let graph: TeamWorkflow
    let selected: String?
    let select: (String) -> Void
    let link: (String) -> Void
    let move: (String, CGPoint) -> Void
    @State private var drag: (id: String, offset: CGSize)?

    private func origin(_ step: TeamStep) -> CGPoint {
        let d = drag?.id == step.id ? drag?.offset ?? .zero : .zero
        return .init(x: max(5, step.position.x + d.width), y: max(5, step.position.y + d.height))
    }

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    for end in graph.steps {
                        for id in end.inputs {
                            guard let start = graph.steps.first(where: { $0.id == id }) else { continue }
                            let a = origin(start), b = origin(end)
                            let vertical = abs(b.x - a.x) < 180 && abs(b.y - a.y) >= 66
                            let x: CGFloat = vertical ? 0 : (b.x >= a.x ? 1 : -1)
                            let y: CGFloat = vertical ? (b.y >= a.y ? 1 : -1) : 0
                            let from = CGPoint(x: a.x + 85.5 * (1 + x), y: a.y + 33 * (1 + y))
                            let to = CGPoint(x: b.x + 85.5 * (1 - x), y: b.y + 33 * (1 - y))
                            let bend = min(50, hypot(to.x - from.x, to.y - from.y) / 2)
                            var p = Path()
                            p.move(to: from)
                            p.addCurve(to: to, control1: .init(x: from.x + x * bend, y: from.y + y * bend),
                                       control2: .init(x: to.x - x * bend, y: to.y - y * bend))
                            p.move(to: .init(x: to.x - 6*x - 4*y, y: to.y - 6*y - 4*x))
                            p.addLine(to: to)
                            p.addLine(to: .init(x: to.x - 6*x + 4*y, y: to.y - 6*y + 4*x))
                            ctx.stroke(p, with: .color(.accentColor.opacity(0.8)), lineWidth: 1.6)
                        }
                    }
                }
                ForEach(graph.steps) { step in
                    let point = origin(step)
                    HStack {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                if let provider = step.kind.provider { PickerIcon.engine(provider).image(size: 14) }
                                else { Image(systemName: step.kind.symbol) }
                                Text(step.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(step.title).fontWeight(.medium).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle()).onTapGesture { select(step.id) }
                        .accessibilityAction { select(step.id) }
                        Button { link(step.id) } label: { Image(systemName: "link").frame(width: 21, height: 30) }
                            .buttonStyle(.plain).help("Connect from \(step.title)")
                    }
                    .padding(11).frame(width: 171, height: 66)
                    .background(Color(ns: Theme.tile), in: RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(step.id == selected ? Color.accentColor : .primary.opacity(0.17)))
                    .contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(coordinateSpace: .named("team")).onChanged { event in
                        drag = (step.id, event.translation)
                    }.onEnded { _ in
                        move(step.id, origin(step)); drag = nil
                    })
                    .offset(x: point.x, y: point.y)
                }
            }
            .coordinateSpace(name: "team")
            .frame(width: max(660, (graph.steps.map(\.position.x).max() ?? 0) + 216), height: max(280, (graph.steps.map(\.position.y).max() ?? 0) + 100))
        }
        .frame(height: 280)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
    }
}
