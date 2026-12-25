import Foundation

/// The optional model gets only the summary shown in the inspector. No CLI
/// session, agent tools, chat history, filesystem access or credentials.
enum LocalReviewer {
    enum Failure: Error { case unavailable, invalid }

    static func payload(_ counts: [WorkflowMetric: Int], changes: [WorkflowChange]) -> String {
        struct Input: Encodable {
            let days = 7
            let totals: [String: Int]
            let eligible: [WorkflowChange]
        }
        let input = Input(totals: Dictionary(uniqueKeysWithValues: counts.map { ($0.key.rawValue, $0.value) }),
                          eligible: changes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return (try? String(decoding: encoder.encode(input), as: UTF8.self)) ?? "{}"
    }

    static func ordered(_ findings: [WorkflowFinding], by ids: [WorkflowChange]) throws -> [WorkflowFinding] {
        guard ids.count == findings.count, Set(ids) == Set(findings.map(\.id)) else { throw Failure.invalid }
        return ids.compactMap { id in findings.first { $0.id == id } }
    }

    static func rank(_ model: String, _ summary: String) async throws -> [WorkflowChange] {
        guard !model.isEmpty, !model.lowercased().contains("cloud") else { throw Failure.unavailable }
        let info = try await request("show", ["model": model])
        guard isLocal(model, info: info),
              (info["model_info"] as? [String: Any])?["general.architecture"] is String else { throw Failure.unavailable }
        try Task.checkCancellation()
        let prompt = """
        Rank the eligible Pitwall workflow changes by the likely benefit to the user.
        worktree enables separate worktrees, notifications alerts on long approval waits,
        opus and sonnet set a frequent Claude model with high reasoning.
        Return JSON with one "order" array containing exactly the eligible IDs once each.
        \(summary)
        """
        let reply = try await request("generate", [
            "model": model, "prompt": prompt, "format": "json", "stream": false,
            "options": ["temperature": 0, "num_predict": 256]
        ])
        struct Ranking: Decodable { let order: [WorkflowChange] }
        guard let text = reply["response"] as? String,
              let result = try? JSONDecoder().decode(Ranking.self, from: Data(text.utf8)) else { throw Failure.invalid }
        return result.order
    }

    static func isLocal(_ name: String, info: [String: Any]) -> Bool {
        !name.isEmpty && !name.lowercased().contains("cloud") &&
        info["remote_host"] == nil && info["remote_model"] == nil &&
        (info["details"] as? [String: Any])?["format"] as? String == "gguf"
    }

    static func models() async throws -> [String] {
        let info = try await request("tags")
        return (info["models"] as? [[String: Any]] ?? []).compactMap { item in
            guard let name = item["name"] as? String, isLocal(name, info: item) else { return nil }
            return name
        }.sorted()
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func request(_ method: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = method == "generate" ? 90 : 6
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/" + method)!)
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4_194_304,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unavailable }
        return object
    }
}
