import Foundation

/// A model served on this Mac (Ollama) for a harness agent to run on.
struct LocalModel: Codable, Equatable {
    var provider = "ollama"
    var model: String
    var baseURL = "http://localhost:11434"

    var displayName: String {
        model.isEmpty ? "No local model" : model.replacingOccurrences(of: ":latest", with: "")
    }
}

/// Ollama's HTTP API: what's installed, and whether it can hold a coding
/// agent's prompt.
enum Ollama {
    struct Model: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let sizeBytes: Int64
        let parameterSize: String?
        /// The most the model supports.
        let maxContext: Int?
        /// What Ollama actually gives it (num_ctx); the rest is cut off.
        let context: Int?
        let tools: Bool

        /// Coding agents send long system prompts (Claude Code's is ~20k tokens).
        static let neededContext = 32_768
        var contextTooSmall: Bool { (context ?? 4096) < Self.neededContext }
        var canGrow: Bool { (maxContext ?? 0) >= Self.neededContext }
    }

    /// nil when Ollama isn't running.
    static func models(base: String = "http://localhost:11434") async -> [Model]? {
        guard let url = URL(string: base + "/api/tags"),
              let (data, _) = try? await session.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tags = obj["models"] as? [[String: Any]] ?? []
        return await withTaskGroup(of: Model?.self) { g in
            for t in tags {
                guard let name = t["name"] as? String else { continue }
                g.addTask { await show(name, base: base, size: (t["size"] as? NSNumber)?.int64Value ?? 0,
                                       paramSize: (t["details"] as? [String: Any])?["parameter_size"] as? String) }
            }
            var out: [Model] = []
            for await m in g { if let m { out.append(m) } }
            return out.sorted { $0.name < $1.name }
        }
    }

    private static func show(_ name: String, base: String, size: Int64, paramSize: String?) async -> Model? {
        guard let url = URL(string: base + "/api/show") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": name])
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let info = obj["model_info"] as? [String: Any] ?? [:]
        let maxCtx = info.first { $0.key.hasSuffix(".context_length") }.flatMap { ($0.value as? NSNumber)?.intValue }
        let params = obj["parameters"] as? String ?? ""
        let numCtx = params.split(separator: "\n").first { $0.hasPrefix("num_ctx") }
            .flatMap { Int($0.split(separator: " ", omittingEmptySubsequences: true).last ?? "") }
        let caps = obj["capabilities"] as? [String] ?? []
        return Model(name: name, sizeBytes: size, parameterSize: paramSize,
                     maxContext: maxCtx, context: numCtx, tools: caps.contains("tools"))
    }

    /// Makes a copy of a model that gets a long enough context. Same weights,
    /// no extra disk. Returns the copy's name.
    static func copyWithContext(_ name: String, context: Int, base: String = "http://localhost:11434") async throws -> String {
        let stem = name.split(separator: ":").first.map(String.init) ?? name
        let copy = "\(stem)-\(context / 1024)k"
        guard let url = URL(string: base + "/api/create") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": copy, "from": name,
                                                                   "parameters": ["num_ctx": context], "stream": false])
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw NSError(domain: "Ollama", code: 1, userInfo: [NSLocalizedDescriptionKey: msg ?? "Ollama couldn't make the copy."])
        }
        return copy + ":latest"
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 4
        c.timeoutIntervalForResource = 120
        return URLSession(configuration: c)
    }()

    /// What Claude Code needs to talk to Ollama instead of Anthropic.
    static func claudeEnv(_ m: LocalModel) -> [String: String] {
        ["ANTHROPIC_BASE_URL": m.baseURL,
         "ANTHROPIC_AUTH_TOKEN": "ollama",
         "ANTHROPIC_API_KEY": "",
         // Background work (titles, summaries, subagents) must stay local too.
         "ANTHROPIC_DEFAULT_OPUS_MODEL": m.model,
         "ANTHROPIC_DEFAULT_SONNET_MODEL": m.model,
         "ANTHROPIC_DEFAULT_HAIKU_MODEL": m.model,
         "CLAUDE_CODE_SUBAGENT_MODEL": m.model,
         "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"]
    }
}
