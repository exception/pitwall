import Foundation
import Network

/// Test instances log the mesh's traffic shape (never contents) to PITWALL_HOME/mesh.log.
func meshLog(_ s: @autoclosure () -> String) {
    guard let h = ProcessInfo.processInfo.environment["PITWALL_HOME"], !h.isEmpty else { return }
    let line = "\(Date().timeIntervalSince1970) \(s())\n"
    let u = URL(fileURLWithPath: h).appendingPathComponent("mesh.log")
    if let f = try? FileHandle(forWritingTo: u) { f.seekToEndOfFile(); f.write(Data(line.utf8)); try? f.close() }
    else { try? line.write(to: u, atomically: true, encoding: .utf8) }
}

/// One WebSocket to another Mac, either side. Text frames carry JSON; the
/// handshake is plain, everything after it is sealed (`MeshSession`).
/// Callbacks run on the main thread.
final class MeshLink {
    private let c: NWConnection
    private static let queue = DispatchQueue(label: "pitwall.mesh")
    let initiator: Bool
    let via: String
    var onText: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onClose: ((String) -> Void)?
    private var closed = false

    /// Server side: a connection the listener accepted.
    init(accepted c: NWConnection) {
        self.c = c; initiator = false; via = "lan"
    }

    /// Client side: `ws(s)://host/mesh/ws`, or a Bonjour service.
    init(to endpoint: NWEndpoint, tls: Bool, via: String) {
        let params: NWParameters = tls ? .tls : .tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 8 << 20
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        c = NWConnection(to: endpoint, using: params)
        initiator = true; self.via = via
    }

    static func url(_ u: URL) -> NWEndpoint? {
        guard let s = u.scheme, ["ws", "wss", "http", "https"].contains(s) else { return nil }
        var parts = URLComponents(url: u, resolvingAgainstBaseURL: false)
        parts?.scheme = (s == "https" || s == "wss") ? "wss" : "ws"
        if parts?.path.isEmpty != false || parts?.path == "/" { parts?.path = "/mesh/ws" }
        return parts?.url.map { NWEndpoint.url($0) }
    }

    func start() {
        c.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: meshLog("link ready \(self?.via ?? "")"); DispatchQueue.main.async { self?.onReady?() }
            case .failed(let e): self?.finish("\(e)")
            case .waiting(let e): self?.finish("\(e)")
            case .cancelled: self?.finish("closed")
            default: break
            }
        }
        c.start(queue: Self.queue)
        receive()
    }

    func send(_ text: String) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "t", metadata: [meta])
        c.send(content: Data(text.utf8), contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] e in
            if let e { self?.finish("\(e)") }
        })
    }

    func send(_ obj: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) { send(s) }
    }

    func close() { finish("closed by us") }

    private func receive() {
        c.receiveMessage { [weak self] data, ctx, _, err in
            guard let self else { return }
            if let err { self.finish("\(err)"); return }
            let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close { self.finish("closed"); return }
            if let data, let s = String(data: data, encoding: .utf8) {
                DispatchQueue.main.async { if !self.closed { self.onText?(s) } }
            }
            self.receive()
        }
    }

    private func finish(_ why: String) {
        DispatchQueue.main.async {
            guard !self.closed else { return }
            meshLog("link \(self.initiator ? "out" : "in") \(self.via) closed: \(why)")
            self.closed = true
            self.c.cancel()
            self.onClose?(why)
        }
    }
}

/// Every Mac in the mesh listens for WebSocket connections on all
/// interfaces and announces itself with Bonjour. The hub's tunnel reaches
/// the same listener through the Mini App server (`/mesh/ws`).
final class MeshListener {
    static let serviceType = "_pitwall-mesh._tcp"
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var advertise = true
    var onLink: ((MeshLink) -> Void)?

    /// `bonjour` false: reachable only through the hub's tunnel (tests of that path).
    func start(name: String, txt: [String: String], bonjour: Bool, ready: @escaping (UInt16?) -> Void) {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 8 << 20
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { ready(nil); return }
        advertise = bonjour
        if bonjour {
            l.service = NWListener.Service(name: name, type: Self.serviceType, domain: nil, txtRecord: NWTXTRecord(txt))
        }
        l.newConnectionHandler = { [weak self] c in
            let link = MeshLink(accepted: c)
            DispatchQueue.main.async { self?.onLink?(link) }
        }
        l.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: DispatchQueue.main.async { self?.port = l.port?.rawValue ?? 0; ready(l.port?.rawValue) }
            case .failed: DispatchQueue.main.async { ready(nil) }
            default: break
            }
        }
        l.start(queue: DispatchQueue(label: "pitwall.mesh.listen"))
        listener = l
    }

    /// The Bonjour TXT record changes (joining on/off) without a restart.
    func update(name: String, txt: [String: String]) {
        guard advertise else { return }
        listener?.service = NWListener.Service(name: name, type: Self.serviceType, domain: nil, txtRecord: NWTXTRecord(txt))
    }

    func stop() { listener?.cancel(); listener = nil; port = 0 }
}

/// Other Macs on this network, from Bonjour.
final class MeshBrowser {
    struct Found: Equatable {
        var service: String
        var txt: [String: String]
        var endpoint: NWEndpoint
    }
    private var browser: NWBrowser?
    var onChange: (([Found]) -> Void)?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: MeshListener.serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found: [Found] = results.compactMap { r in
                guard case let .service(name, _, _, _) = r.endpoint else { return nil }
                var txt: [String: String] = [:]
                if case let .bonjour(rec) = r.metadata { txt = rec.dictionary }
                return Found(service: name, txt: txt, endpoint: r.endpoint)
            }
            DispatchQueue.main.async { self?.onChange?(found) }
        }
        b.start(queue: DispatchQueue(label: "pitwall.mesh.browse"))
        browser = b
    }

    func stop() { browser?.cancel(); browser = nil }
}
