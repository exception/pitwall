import SwiftUI
import AppKit
import Darwin

// Where a chat runs: the machine, the folder or its own worktree, the branch it
// starts from, which editor opens it, and how the Mac is holding up.

/// The composer pill: the chat's folder or branch.
struct EnvironmentPill: View {
    @ObservedObject var session: HarnessSession
    let root: String?
    var compact = false

    var body: some View {
        let cwd = session.record?.cwd
        let wt = cwd.flatMap { EnvironmentCard.ownWorktree($0) }
        PickerPill {
            Image(systemName: wt != nil ? "arrow.triangle.branch" : "folder").font(.system(size: 10))
            if !compact {
                Text(wt.map { _ in cwd.flatMap(Git.branch) ?? "worktree" } ?? ((cwd ?? "~") as NSString).lastPathComponent)
                .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .leading).fixedSize(horizontal: true, vertical: false)
            }
        } content: { close in
            EnvironmentCard(session: session, root: root, close: close)
        }
        .help(((cwd ?? "~") as NSString).abbreviatingWithTildeInPath)
        .accessibilityLabel("Where this chat runs")
    }
}

struct EnvironmentCard: View {
    @ObservedObject var session: HarnessSession
    /// The workspace folder.
    let root: String?
    let close: () -> Void
    @AppStorage("openInEditor", store: UserDefaults.pitwall) private var editorID = ""
    @State private var stats = MachineStats.Sample()
    @State private var branches: [String] = []
    @State private var base: String?
    @State private var error: String?
    @State private var busy = false

    private var cwd: String { session.record?.cwd ?? root ?? NSHomeDirectory() }
    private var repo: String? { root.flatMap(Git.toplevel) }
    private var ownWorktree: Bool { Self.ownWorktree(cwd) != nil }
    /// The folder can change until the engine has a conversation going there.
    private var movable: Bool {
        session.record?.engineSessionID == nil
            && !session.items.contains { if case .user = $0.kind { return true }; return false }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                row("desktopcomputer", Host.current().localizedName ?? "This Mac", detail: "This Mac")
                if repo != nil {
                    Menu {
                        choice("Workspace folder", on: !ownWorktree) { useFolder() }
                        choice(ownWorktree ? "Fresh worktree" : "New worktree", on: ownWorktree) { newWorktree() }
                    } label: {
                        menuRow(ownWorktree ? "arrow.triangle.branch" : "folder",
                                ownWorktree ? (Git.branch(cwd) ?? "Worktree") : "Workspace folder",
                                detail: (cwd as NSString).abbreviatingWithTildeInPath)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .disabled(!movable || busy)
                    .help(movable ? "Run this chat in the workspace folder or in a worktree of its own"
                                  : "The chat has started here; start a new chat to run somewhere else")
                } else {
                    row("folder", (cwd as NSString).lastPathComponent, detail: (cwd as NSString).abbreviatingWithTildeInPath)
                }
                Menu {
                    ForEach(Editor.installed) { e in
                        Button(e.name) { editorID = e.id; e.open(cwd); close() }
                    }
                } label: {
                    let e = Editor.preferred(editorID)
                    HStack(spacing: 10) {
                        Image(nsImage: e.icon).resizable().frame(width: 16, height: 16)
                        Text("Open in \(e.name)").font(.system(size: 13))
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10).frame(height: 32)
                    .background(HoverFill())
                    .contentShape(Rectangle())
                } primaryAction: {
                    Editor.preferred(editorID).open(cwd); close()
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("Open in \(Editor.preferred(editorID).name)")
            }
            .padding(6)
            if repo != nil && movable {
                Divider()
                Menu {
                    ForEach(branches, id: \.self) { b in
                        choice(Self.baseLabel(b), on: b == (base ?? branches.first)) { base = b; if ownWorktree { newWorktree() } }
                    }
                } label: {
                    menuRow("arrow.triangle.pull", "From " + Self.baseLabel(base ?? branches.first ?? "HEAD"),
                            detail: ownWorktree ? "Branch this worktree starts from" : "For a new worktree")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .disabled(busy || branches.isEmpty)
                .padding(6)
            }
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(Color(ns: Theme.red))
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider()
            VStack(spacing: 9) {
                meter("CPU", stats.cpu, String(format: "%.0f%%", stats.cpu * 100))
                meter("Memory", stats.memTotal > 0 ? stats.memUsed / stats.memTotal : 0,
                      "\(Self.bytes(stats.memUsed)) / \(Self.bytes(stats.memTotal))")
                meter("Disk", stats.diskTotal > 0 ? stats.diskUsed / stats.diskTotal : 0,
                      "\(Self.bytes(stats.diskUsed)) / \(Self.bytes(stats.diskTotal))")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 300)
        .task {
            let dir = cwd
            base = Store.shared.board(session.boardID)?.options.base
            branches = await Task.detached { Self.bases(dir) }.value
            var probe = MachineStats()
            _ = probe.sample(disk: dir)
            try? await Task.sleep(for: .milliseconds(300))
            while !Task.isCancelled {
                stats = probe.sample(disk: dir)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Rows

    @ViewBuilder private func choice(_ title: String, on: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func row(_ icon: String, _ title: String, detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 13)).lineLimit(1)
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
        }
        .padding(.horizontal, 10).frame(height: 38)
    }

    private func menuRow(_ icon: String, _ title: String, detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 13)).lineLimit(1)
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if busy { ProgressView().controlSize(.mini) }
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10).frame(height: 38)
        .background(HoverFill())
        .contentShape(Rectangle())
    }

    private func meter(_ label: String, _ fraction: Double, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(fraction > 0.9 ? Color(ns: Theme.red) : Color.primary.opacity(0.55))
                        .frame(width: max(fraction > 0 ? 3 : 0, g.size.width * min(1, fraction)))
                }
            }
            .frame(height: 4)
            Text(value).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 96, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(value)")
    }

    // MARK: Folder

    private func useFolder() {
        guard ownWorktree, movable, let root else { return }
        let old = cwd
        let discard = session.record?.managedWorktree == old
        session.updateRecord { $0.cwd = root; $0.managedWorktree = nil }
        if discard, let repo { DispatchQueue.global().async { Git.removeWorktree(repo: repo, path: old) } }
    }

    /// A worktree of the chat's own, on a new branch from the chosen base.
    private func newWorktree() {
        guard let repo, movable else { return }
        busy = true
        error = nil
        let old = ownWorktree && session.record?.managedWorktree == cwd ? cwd : nil
        let from = base ?? branches.first
        let name = (Store.shared.board(session.boardID)?.options.prefix ?? "pw/") + "chat-" + session.id.replacingOccurrences(of: "h-", with: "") + "-" + String(UUID().uuidString.prefix(4)).lowercased()
        Task.detached {
            if let from, from.contains("/") { Git.run(["fetch", "--quiet", String(from.split(separator: "/")[0])], in: repo, timeout: 20) }
            let r = Git.addWorktree(repo: repo, name: name, base: from)
            await MainActor.run {
                busy = false
                switch r {
                case .success(let path):
                    guard movable else {
                        DispatchQueue.global().async { Git.removeWorktree(repo: repo, path: path) }
                        return
                    }
                    session.updateRecord { $0.cwd = path; $0.managedWorktree = path }
                    if let old { DispatchQueue.global().async { Git.removeWorktree(repo: repo, path: old) } }
                case .failure(let e): error = e.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }

    /// A worktree Pitwall made for a chat (`.worktrees/pw-chat-…`); its top folder.
    static func ownWorktree(_ dir: String) -> String? {
        guard dir.contains("/.worktrees/"), (dir as NSString).lastPathComponent.range(of: #"chat-[a-f0-9]{4,8}(?:-[a-f0-9]{4})?$"#, options: .regularExpression) != nil else { return nil }
        return dir
    }

    /// Branches to start from: the current one, the remote default, then recent local ones.
    static func bases(_ dir: String) -> [String] {
        var out: [String] = []
        if let b = Git.branch(dir), !TileRow.looksLikeCommit(b) { out.append(b) }
        let remoteHead = Git.run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: dir)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = remoteHead, !r.isEmpty { out.append(r) }
        let recent = Git.run(["for-each-ref", "--sort=-committerdate", "--count=8", "--format=%(refname:short)", "refs/heads"], in: dir)?
            .split(separator: "\n").map(String.init) ?? []
        for b in recent where !b.hasPrefix("pw/") && !out.contains(b) { out.append(b) }
        return out
    }

    static func baseLabel(_ ref: String) -> String {
        guard let slash = ref.firstIndex(of: "/"), ref.hasPrefix("origin/") else { return ref }
        return String(ref[ref.index(after: slash)...]) + " (remote)"
    }

    static func bytes(_ b: Double) -> String {
        let gb = b / 1_073_741_824
        return gb >= 1000 ? String(format: "%.2f TB", gb / 1024) : String(format: "%.1f GB", gb)
    }
}

// MARK: - Editors

struct Editor: Identifiable {
    let id: String   // bundle id
    let name: String
    var url: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }
    var icon: NSImage { url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(systemSymbolName: "folder", accessibilityDescription: nil)! }

    static let known = [
        Editor(id: "com.microsoft.VSCode", name: "VS Code"),
        Editor(id: "com.todesktop.230313mzl4w4u92", name: "Cursor"),
        Editor(id: "dev.zed.Zed", name: "Zed"),
        Editor(id: "com.apple.dt.Xcode", name: "Xcode"),
        Editor(id: "com.googlecode.iterm2", name: "iTerm"),
        Editor(id: "com.apple.Terminal", name: "Terminal"),
        Editor(id: "com.apple.finder", name: "Finder"),
    ]
    static var installed: [Editor] { known.filter { $0.url != nil } }
    static func preferred(_ id: String) -> Editor {
        installed.first { $0.id == id } ?? installed.first ?? known.last!
    }

    func open(_ dir: String) {
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        guard let app = url, id != "com.apple.finder" else { NSWorkspace.shared.open(folder); return }
        NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - Machine stats

struct MachineStats {
    struct Sample {
        var cpu = 0.0
        var memUsed = 0.0, memTotal = 0.0
        var diskUsed = 0.0, diskTotal = 0.0
    }
    private var lastTicks: (busy: UInt64, total: UInt64)?

    mutating func sample(disk path: String) -> Sample {
        var s = Sample()
        // CPU: busy share of ticks since the last sample.
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        if kr == KERN_SUCCESS {
            let t = load.cpu_ticks
            let user = UInt64(t.0), sys = UInt64(t.1), idle = UInt64(t.2), nice = UInt64(t.3)
            let busy = user + sys + nice, total = busy + idle
            if let last = lastTicks, total > last.total {
                s.cpu = Double(busy - last.busy) / Double(total - last.total)
            }
            lastTicks = (busy, total)
        }
        // Memory: what Activity Monitor calls "used" (app + wired + compressed).
        var vm = vm_statistics64()
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let vkr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &vmCount) }
        }
        s.memTotal = Double(ProcessInfo.processInfo.physicalMemory)
        if vkr == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            let app = Double(vm.internal_page_count) - Double(vm.purgeable_count)
            s.memUsed = (app + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
        }
        // Disk: the volume the chat's folder is on.
        if let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
           let total = v.volumeTotalCapacity {
            s.diskTotal = Double(total)
            s.diskUsed = Double(total) - Double(v.volumeAvailableCapacityForImportantUsage ?? 0)
        }
        return s
    }
}
