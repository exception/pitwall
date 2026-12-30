import SwiftUI

enum AgentAccess: Int, Codable {
    case read, ask, edits, automatic

    init(_ mode: String?) {
        switch mode {
        case "read-only", "plan": self = .read
        case "acceptEdits": self = .edits
        case "auto", "auto_review", "on-request": self = .automatic
        default: self = .ask
        }
    }

    static func bounded(_ requested: String?, by ceiling: Self?, for engine: EngineKind) -> String? {
        guard let ceiling else { return requested }
        if ceiling == .read { return engine == .claude ? "plan" : "read-only" }
        if let requested, AgentAccess(requested).rawValue <= ceiling.rawValue,
           HarnessSessions.engineCatalog(engine).permissionModes.contains(where: { $0.id == requested }) {
            return requested
        }
        return engine == .claude ? "default" : "untrusted"
    }
}

struct PendingReport: Codable, Equatable, Identifiable {
    let id: String
    let child: String
    let message: String
    func included(in text: String) -> Bool { text.contains("; report \(id)]") }
}

extension HarnessData {
    /// Keep the replay cursor and durable outbox in one board-file transaction.
    mutating func stage(_ report: PendingReport, through line: Int, parent: String) {
        guard let p = sessions.firstIndex(where: { $0.id == parent }),
              let c = sessions.firstIndex(where: { $0.id == report.child }),
              let d = sessions[c].delegation, d.parentID == parent, d.reportedThrough < line else { return }
        sessions[c].delegation?.reportedThrough = line
        sessions[p].pendingReports = (sessions[p].pendingReports ?? []) + [report]
    }

    func descendants(_ id: String) -> [HarnessSessionRecord] {
        var seen: Set<String> = [id], queue = [id], result: [HarnessSessionRecord] = []
        while let next = queue.popLast() {
            for child in children(of: next) where seen.insert(child.id).inserted {
                result.append(child)
                queue.append(child.id)
            }
        }
        return result
    }
}

extension HarnessSession {
    /// During replay the daemon may already have the receipt. Wait for caughtUp
    /// before attempting delivery, and only remove the report on logged input.
    func deliverReports() {
        guard loaded, workflow.live, let record, !record.isArchived, let pending = record.pendingReports,
              record.movedToTile == nil, overTokenCap == nil,
              let controller = Windows.shared.controller(forBoard: boardID) else { return }
        for report in pending where sendingReports.insert(report.id).inserted {
            if case .failure(let error) = controller.sendMessage(from: report.child, to: id, text: report.message, reportID: report.id) {
                sendingReports.remove(report.id)
                lastError = error.message
            }
        }
    }

    func acknowledgeReports(in text: String) {
        guard let pending = record?.pendingReports else { return }
        let rest = pending.filter { !$0.included(in: text) }
        guard rest.count < pending.count else { return }
        sendingReports.subtract(pending.filter { $0.included(in: text) }.map(\.id))
        updateRecord { $0.pendingReports = rest.isEmpty ? nil : rest }
    }
}

struct ChildRequests: View {
    @ObservedObject var model: AppModel
    let parent: String
    /// Open beside this chat: requests are answered there, with a way to get to them here.
    var beside: Companion?
    var body: some View {
        let waiting = model.harness.descendants(parent).filter { $0.needsYou == true || $0.state == .waiting }
            .compactMap { r in HarnessSessions.shared.existing(r.id).map { (title: r.displayTitle, live: $0) } }
        let here = waiting.filter { !model.asks(of: $0.live, besides: beside).isEmpty }
        if let beside, let there = waiting.first(where: { $0.live.openAsks.count > model.asks(of: $0.live, besides: beside).count }) {
            Button { model.openBeside(beside) } label: {
                HStack(spacing: 7) {
                    Circle().fill(Color(ns: Theme.amber)).frame(width: 7, height: 7)
                    Text("\(there.title) needs you, in the pane beside").lineLimit(1)
                    Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color(ns: Theme.amberText))
                .padding(.horizontal, 12).padding(.vertical, 7).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        if !here.isEmpty {
            let cards = VStack(spacing: 8) {
                ForEach(here, id: \.live.id) { ChildRequest(model: model, child: $0.live, title: $0.title, beside: beside) }
            }
            ViewThatFits(in: .vertical) {
                cards
                ScrollView { cards }
            }.frame(maxHeight: 205)
        }
    }
}

private struct ChildRequest: View {
    @ObservedObject var model: AppModel
    @ObservedObject var child: HarnessSession
    let title: String
    let beside: Companion?
    var body: some View {
        if let ask = model.asks(of: child, besides: beside).first {
            VStack(alignment: .leading, spacing: 6) {
                Button { model.revealChat(child.id) } label: {
                    HStack {
                        PickerIcon.engine(child.engine.kind).image(size: 14)
                        Text(title).lineLimit(1)
                        Image(systemName: "arrow.up.right")
                    }
                }.buttonStyle(.plain).font(.callout.weight(.medium))
                if ask.isQuestion { QuestionCard(ask: ask, session: child) }
                else { AskCard(ask: ask, session: child) }
            }.padding(8)
        }
    }
}

extension AppModel {
    func stopDescendants(of id: String) {
        for r in harness.descendants(id).reversed() where r.state == .working || r.state == .waiting {
            guard let live = HarnessSessions.shared.session(r.id, boardID: boardID) else { continue }
            for ask in live.openAsks where !ask.isQuestion { live.answer(ask.requestID, .deny) }
            while !live.queued.isEmpty { live.dropQueued(0) }
            live.interrupt()
            let id = r.id
            DispatchQueue.global().async { Sessions.kill(id) }
        }
    }

    func setReviewed(_ id: String) {
        store.update(boardID) { b in
            guard let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
            b.harness?.sessions[i].reviewPending = nil
        }
    }

    func snooze(_ id: String, until: Date?) {
        store.update(boardID) { b in
            guard let i = b.harness?.sessions.firstIndex(where: { $0.id == id }) else { return }
            b.harness?.sessions[i].snoozedUntil = until
        }
    }
}

struct ChatSection: Identifiable {
    let id: String
    let label: String
    let chats: [HarnessSessionRecord]

    static func groups(_ active: [HarnessSessionRecord], excluding: Set<String>, smart: Bool) -> [Self] {
        let unsorted = active.filter { !excluding.contains($0.id) }.sorted { $0.lastActiveAt > $1.lastActiveAt }
        let snoozed = unsorted.filter(\.isSnoozed)
        let rest = unsorted.filter { !$0.isSnoozed }
        let working = smart ? rest.filter { $0.state == .working } : []
        let ready = smart ? rest.filter { $0.reviewPending == true && ($0.state == .done || $0.state == .idle) } : []
        return [Self(id: "working", label: "Working", chats: working),
                Self(id: "review", label: "Ready for review", chats: ready),
                Self(id: "snoozed", label: "Snoozed", chats: snoozed)].filter { !$0.chats.isEmpty }
    }
}
