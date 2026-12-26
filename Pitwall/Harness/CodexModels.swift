import Foundation

/// Codex's models, asked of `codex app-server` itself: at launch, and again
/// when a picker opens if the list is over an hour old. Cached on disk, so
/// pickers have the real list right away (new models like GPT-6.3-Astra,
/// and each model's own efforts and speeds).
final class CodexModels: ObservableObject {
    static let shared = CodexModels()

    @Published private(set) var list: [ModelOption]?
    private var fetchedAt: Date?
    private var fetching = false
    private static var cacheURL: URL { PitwallPaths.support.appendingPathComponent("codex-models.json") }

    private init() {
        if let d = try? Data(contentsOf: Self.cacheURL),
           let raw = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            let l = CodexEngine.parseModels(raw)
            if !l.isEmpty { list = l }
        }
    }

    /// A `model/list` reply's data: becomes the list and the cache.
    func adopt(_ data: [[String: Any]]) {
        let l = CodexEngine.parseModels(data)
        guard !l.isEmpty else { return }
        list = l
        fetchedAt = Date()
        if let d = try? JSONSerialization.data(withJSONObject: data) { try? d.write(to: Self.cacheURL, options: .atomic) }
    }

    /// Asks Codex again unless it answered within the hour.
    func refresh(force: Bool = false) {
        guard !fetching, force || fetchedAt.map({ Date().timeIntervalSince($0) > 3600 }) ?? true else { return }
        fetching = true
        DispatchQueue.global(qos: .utility).async {
            let data = Self.fetch()
            DispatchQueue.main.async {
                self.fetching = false
                if let data { self.adopt(data) }
            }
        }
    }

    private static func fetch() -> [[String: Any]]? {
        try? AgentProbe(.codex, arguments: CodexEngine.serverArguments, cwd: nil, timeout: .seconds(20),
                        usesStdin: true).codexList("model/list")
    }
}
