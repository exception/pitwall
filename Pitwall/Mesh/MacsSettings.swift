import SwiftUI
import AppKit
import CoreImage

/// Settings → Macs: pair your other Macs, see who's connected, and what
/// each may do here.
struct MacsSettings: View {
    @ObservedObject private var mesh = Mesh.shared
    @State private var codes: [String: String] = [:]
    @State private var confirmRemove: MeshMac?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            thisMac
            if mesh.offer != nil { joinCard }
            if mesh.adding { addCard }
            pairingNote
            if !mesh.macs.isEmpty { macsCard }
            Text("Agents on your connected Macs will find each other and share one Inbox (coming next). The Mac with your Telegram bot is the hub: it holds the tunnel, and Macs elsewhere reach it through it. Macs on the same network talk directly. Traffic between Macs is encrypted end to end with each Mac's own key, so Cloudflare only relays ciphertext.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear { mesh.adding = false; mesh.clearNote() }
    }

    private var role: String {
        if let h = mesh.hub { return "Connected to \(h.name), the hub" }
        if !mesh.satellites.isEmpty { return "The hub: holds the tunnel for \(mesh.satellites.count == 1 ? "1 Mac" : "\(mesh.satellites.count) Macs")" }
        return "Not connected to other Macs yet"
    }

    private var thisMac: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer").font(.system(size: 22)).foregroundStyle(.secondary).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mesh.me?.name ?? "This Mac").font(.system(size: 13, weight: .semibold))
                    Text(role).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if mesh.hub == nil {
                    if mesh.satellites.isEmpty, mesh.offer == nil, !mesh.adding {
                        Button("Join another Mac…") { mesh.adding = false; mesh.startJoining() }.buttonStyle(.action(.secondary))
                    }
                    if mesh.offer == nil, !mesh.adding {
                        Button("Add a Mac…") { mesh.adding = true }.buttonStyle(.action(.primary))
                    }
                }
            }
            if !mesh.hubStatus.isEmpty {
                Text(mesh.hubStatus).font(.system(size: 11)).foregroundStyle(Color(ns: Theme.amberText))
            }
        }
    }

    // MARK: Joining (this Mac shows its code)

    private var joinCard: some View {
        Card {
            Text("Join your other Macs").font(.system(size: 13, weight: .semibold))
            Text("Open Pitwall in Telegram on your phone, tap Add a Mac and scan this code. On the same Wi-Fi you can type the code into the hub's Settings → Macs instead.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let o = mesh.offer {
                HStack(alignment: .center, spacing: 22) {
                    QRView(text: o.uri).frame(width: 150, height: 150)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Or type this code").font(.system(size: 11)).foregroundStyle(.secondary)
                        Text(o.code.prefix(3) + " " + o.code.suffix(3)).font(.system(size: 28, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let left = max(0, Int(o.expires.timeIntervalSinceNow))
                            Text("Waiting · expires in \(left / 60):\(String(format: "%02d", left % 60))").font(.system(size: 11)).foregroundStyle(Color(ns: Theme.amberText))
                        }
                        Text(o.url != nil ? "Reachable on this network and through a temporary tunnel"
                             : mesh.joinTunnelStarting ? "Reachable on this network · getting a tunnel for Macs elsewhere…" : "Reachable on this network")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Cancel") { mesh.cancelJoining() }.buttonStyle(.action(.secondary)).padding(.top, 4)
                    }
                }
            }
        }
    }

    // MARK: Adding (the hub types a nearby Mac's code)

    private var addCard: some View {
        Card {
            HStack {
                Text("Add a Mac").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Done") { mesh.adding = false }.buttonStyle(.action(.secondary))
            }
            Text("On the other Mac, open Settings → Macs and choose Join another Mac. Then scan its code from Pitwall in Telegram (Workspaces → Add a Mac), or type the code here if it's on this network.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if mesh.nearby.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for Macs on this network…").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            ForEach(mesh.nearby, id: \.id) { n in
                HStack(spacing: 10) {
                    Image(systemName: "desktopcomputer").foregroundStyle(.secondary).frame(width: 20)
                    Text(n.name).font(.system(size: 13, weight: .medium))
                    Spacer()
                    TextField("6-digit code", text: Binding(get: { codes[n.id] ?? "" }, set: { codes[n.id] = $0 }))
                        .textFieldStyle(.roundedBorder).frame(width: 110)
                        .onSubmit { connect(n.id) }
                    Button("Connect") { connect(n.id) }.buttonStyle(.action(.primary))
                        .disabled((codes[n.id] ?? "").filter(\.isNumber).count != 6)
                }
            }
        }
    }

    private func connect(_ id: String) {
        if let e = mesh.pair(nearby: id, code: codes[id] ?? "") { mesh.note(e) }
        codes[id] = ""
    }

    @ViewBuilder private var pairingNote: some View {
        switch mesh.pairing {
        case .idle: EmptyView()
        case .working(let n):
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Connecting to \(n)…").font(.system(size: 12)) }
        case .done(let n, let f):
            Text("Connected to \(n). Both Macs should show \(f).").font(.system(size: 12)).foregroundStyle(Color(ns: Theme.green))
        case .failed(let e):
            Text(e).font(.system(size: 12)).foregroundStyle(Color(ns: Theme.red))
        }
    }

    // MARK: Connected Macs

    private var macsCard: some View {
        Card {
            Text("Connected Macs").font(.system(size: 13, weight: .semibold))
            ForEach(Array(mesh.macs.enumerated()), id: \.element.id) { i, m in
                if i > 0 { Divider() }
                HStack(spacing: 12) {
                    Circle().fill(Color(ns: m.online ? Theme.green : Theme.idle)).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.name + (m.isHub ? " · hub" : "")).font(.system(size: 13, weight: .medium))
                        Text(detail(m)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    .layoutPriority(1)
                    Spacer()
                    if let level = m.level {
                        Picker("", selection: Binding(get: { level }, set: { mesh.setLevel(m.id, $0) })) {
                            Text("See").tag(MeshPeer.Level.see)
                            Text("See + talk").tag(MeshPeer.Level.talk)
                            Text("Full").tag(MeshPeer.Level.full)
                        }
                        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                        .help("What \(m.name) may do on this Mac")
                        Button("Remove") { confirmRemove = m }.buttonStyle(.action(.destructive))
                    }
                }
            }
        }
        .confirmationDialog("Remove \(confirmRemove?.name ?? "")?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            Button("Remove", role: .destructive) { if let m = confirmRemove { mesh.remove(m.id) }; confirmRemove = nil }
        } message: {
            Text("Both Macs forget each other's keys. Pair again to reconnect.")
        }
    }

    private func detail(_ m: MeshMac) -> String {
        let agents = m.spaces.reduce(0) { $0 + $1.agents }, working = m.spaces.reduce(0) { $0 + $1.working }
        let spaces = m.spaces.count == 1 ? "1 workspace" : "\(m.spaces.count) workspaces"
        guard m.online else {
            if let s = m.lastSeen { return "Offline · last seen " + RelativeDateTimeFormatter().localizedString(for: s, relativeTo: Date()) }
            return "Offline"
        }
        let how = m.via == "lan" ? "Same network" : m.via == "tunnel" ? "Through the tunnel" : (m.via ?? "")
        return "\(how) · \(spaces)" + (agents > 0 ? " · \(agents) agents" : "") + (working > 0 ? " · \(working) working" : "")
    }
}

/// A QR code, drawn crisp at any size.
struct QRView: View {
    let text: String
    var body: some View {
        if let img = Self.image(text) {
            Image(nsImage: img).interpolation(.none).resizable()
                .padding(8).background(RoundedRectangle(cornerRadius: 10).fill(.white))
        }
    }

    static func image(_ s: String) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(s.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: out.extent.width, height: out.extent.height))
    }
}

/// The sidebar's list of your other Macs and their workspaces (view only for now).
struct OtherMacsSection: View {
    @ObservedObject private var mesh = Mesh.shared

    var body: some View {
        if !mesh.macs.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(mesh.macs) { m in
                    HStack(spacing: 6) {
                        Image(systemName: "desktopcomputer").font(.system(size: 10))
                        Text(m.name).lineLimit(1)
                        Spacer()
                        Circle().fill(Color(ns: m.online ? Theme.green : Theme.idle)).frame(width: 6, height: 6)
                    }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 2)
                    .help(m.online ? "\(m.name) is connected" : "\(m.name) is offline")
                    if m.online {
                        ForEach(m.spaces) { s in
                            HStack(spacing: 10) {
                                RoundedRectangle(cornerRadius: 4).fill(Color(ns: Theme.boardColors[s.color % Theme.boardColors.count]))
                                    .frame(width: 10, height: 10).frame(width: 22)
                                Text(s.name).lineLimit(1)
                                Spacer()
                                if s.needs > 0 {
                                    Text("\(s.needs)").font(.system(size: 10, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Capsule().fill(Color(ns: Theme.amber).opacity(0.25))).foregroundStyle(Color(ns: Theme.amberText))
                                } else if s.working > 0 {
                                    Circle().fill(Color(ns: Theme.green)).frame(width: 6, height: 6)
                                }
                            }
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .help("\(s.name) on \(m.name): \(s.agents) agents. Opening another Mac's workspace comes in a later update.")
                        }
                    } else {
                        Text("Offline").font(.system(size: 12)).foregroundStyle(.tertiary).padding(.horizontal, 10).padding(.vertical, 2)
                    }
                }
            }
        }
    }
}
