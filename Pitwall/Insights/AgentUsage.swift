import SwiftUI
import Darwin

struct QuotaWindow: Equatable, Identifiable {
    let id: String
    let usage: Double?
    let reset: Date?
    let blocked: Bool

    static func parse(_ data: [String: Any], claude: Bool = false) -> [Self] {
        let windows: [(String, [String: Any])] = claude ? [(data["rateLimitType"] as? String ?? "Plan", data)] :
            ["primary", "secondary"].compactMap { key in
                guard let window = data[key] as? [String: Any] else { return nil }
                let name = (window["windowDurationMins"] as? Int).map { $0 % 60 == 0 ? "\($0 / 60)h" : "\($0)m" }
                return (name ?? key.capitalized, window)
            }
        return windows.compactMap { label, window in
            let usage = (window["usedPercent"] as? NSNumber)?.doubleValue ?? (window["utilization"] as? NSNumber).map { $0.doubleValue * 100 }
            let reset = (window["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            let blocked = window["status"] as? String == "rejected"
            guard usage != nil || reset != nil || blocked else { return nil }
            return Self(id: label, usage: usage.map { min(100, max(0, $0)) }, reset: reset, blocked: blocked)
        }
    }
}

enum AgentFootprint {
    static func bytes(_ root: Int32) -> Int64 {
        guard root > 1 else { return 0 }
        var stack = [root], seen = Set<Int32>(), total: Int64 = 0
        while let pid = stack.popLast(), seen.count < 512 {
            guard seen.insert(pid).inserted else { continue }
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size {
                total += Int64(info.pti_resident_size)
                stack += Processes.children(of: pid)
            }
        }
        return total
    }
}

/// Resource values are sampled only while this view is visible. Costs and
/// tokens come from the workspace's existing records, never a second log.
struct AgentUsage: View {
    @ObservedObject var model: AppModel
    @State private var memory: [String: Int64] = [:]
    @State private var pressure = false
    @State private var limits: [EngineKind: [QuotaWindow]] = [:]

    var body: some View {
        let sessions = model.harness.sessions
        let cost = sessions.compactMap(\.costUSD).reduce(0, +) + model.board.tiles.compactMap(\.costUSD).reduce(0, +)
        let tokens = sessions.compactMap(\.tokensUsed).reduce(0, +)
        VStack(alignment: .leading, spacing: 10) {
            Text(model.board.name).font(.headline)
            Text("Reported totals across saved sessions").font(.callout).foregroundStyle(.secondary)
            LabeledContent("Claude cost", value: cost.formatted(.currency(code: "USD")))
            LabeledContent("Codex tokens", value: tokens.formatted())
            DisclosureGroup("By task") {
                ForEach(sessions.sorted { $0.lastActiveAt > $1.lastActiveAt }) { r in
                    HStack {
                        Text(r.displayTitle).lineLimit(1)
                        Spacer()
                        if let cost = r.costUSD { Text(cost.formatted(.currency(code: "USD"))) }
                        else if let tokens = r.tokensUsed { Text("\(tokens.formatted()) tokens") }
                        else { Text("Unavailable").foregroundStyle(.secondary) }
                    }.font(.caption)
                }
                ForEach(model.board.tiles.filter { $0.costUSD != nil }) { t in
                    LabeledContent(t.displayName, value: (t.costUSD ?? 0).formatted(.currency(code: "USD"))).font(.caption)
                }
            }
            Divider()
            Text("Provider limits").font(.headline)
            if limits.isEmpty { Text("Waiting for a provider to report limits.").font(.callout).foregroundStyle(.secondary) }
            ForEach(EngineKind.allCases) { engine in
                ForEach(limits[engine] ?? []) { window in
                    HStack {
                        PickerIcon.engine(engine).image(size: 14)
                        Text(engine.label + "  " + window.id)
                        Spacer()
                        if window.blocked { Text("Limited").foregroundStyle(.orange) }
                        else if let value = window.usage { Text("\(Int(value))% used") }
                    }
                    if let reset = window.reset { Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
                }
            }
            Divider()
            Text("Agent memory").font(.headline)
            if pressure { Label("This Mac is under memory pressure", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            Text("Live resident memory including child processes. Shared memory can count more than once.").font(.caption).foregroundStyle(.secondary)
            if memory.isEmpty { Text("No active agent processes").foregroundStyle(.secondary) }
            ForEach(memory.keys.sorted { memory[$0, default: 0] > memory[$1, default: 0] }, id: \.self) { id in
                let title = model.harness.session(id)?.displayTitle ?? model.board.tile(id)?.displayName ?? "Agent"
                LabeledContent(title, value: ByteCountFormatter.string(fromByteCount: memory[id] ?? 0, countStyle: .memory)).lineLimit(1)
            }
        }.task(id: model.boardID) {
            let signal = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
            signal.setEventHandler { pressure = !signal.data.contains(.normal) }
            signal.resume()
            defer { signal.setEventHandler {}; signal.cancel() }
            while !Task.isCancelled {
                let roots = model.harness.sessions.compactMap { HarnessSessions.shared.existing($0.id) }
                var current: [EngineKind: [QuotaWindow]] = [:]
                for live in roots.sorted(by: { $0.quotaTime < $1.quotaTime }) where !live.quota.isEmpty {
                    current[live.engine.kind] = live.quota.filter { ($0.reset ?? .distantFuture) > Date() }
                }
                limits = current.filter { !$0.value.isEmpty }
                let ids = roots.filter(\.running).map { ($0.id, $0.pid) }
                let tiles = model.board.tiles.filter { $0.kind == .agent }.map { ($0.id, $0.sessionID ?? $0.id) }
                memory = await Task.detached {
                    var result: [String: Int64] = [:]
                    for (id, pid) in ids { result[id] = AgentFootprint.bytes(pid) }
                    if !tiles.isEmpty {
                        let all = Sessions.listResult(timeout: 1) ?? []
                        for (id, sid) in tiles {
                            if let info = all.first(where: { $0.id == sid && $0.alive }) { result[id] = AgentFootprint.bytes(info.pid) }
                        }
                    }
                    return result.filter { $0.value > 0 }
                }.value
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
