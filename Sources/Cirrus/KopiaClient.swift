import Foundation

enum KopiaError: LocalizedError {
    case unreachable(String)
    case http(Int, String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .unreachable: "The backup engine isn't responding."
        case .http(let code, let body):
            body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Engine error \(code)" : body
        case .decoding(let what): "Unexpected response from the engine (\(what))."
        }
    }
}

/// Talks to the Kopia server's REST API: HTTP basic auth, plus the CSRF token
/// the server embeds in its HTML page (tied to the session cookie).
actor KopiaClient {
    let config: EngineConfig
    private let session: URLSession
    private var csrfToken: String?
    private let decoder: JSONDecoder

    init(config: EngineConfig) {
        self.config = config
        // The ephemeral session's own cookie store carries Kopia's short-lived session cookie.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        session = URLSession(configuration: cfg)
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(KopiaDate.decode)
    }

    private var authHeader: String {
        "Basic " + Data("\(config.username):\(config.password)".utf8).base64EncodedString()
    }

    private func refreshToken() async throws {
        var req = URLRequest(url: config.baseURL)
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await session.data(for: req) } catch {
            throw KopiaError.unreachable(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw KopiaError.http(code, "Engine rejected the login (\(code)).") }
        let html = String(decoding: data, as: UTF8.self)
        let marker = "name=\"kopia-csrf-token\" content=\""
        guard let start = html.range(of: marker)?.upperBound,
              let end = html[start...].firstIndex(of: "\"") else {
            throw KopiaError.decoding("no CSRF token")
        }
        csrfToken = String(html[start..<end])
    }

    private func raw(_ path: String, method: String = "GET", query: [URLQueryItem] = [],
                     body: Data? = nil, retry: Bool = true) async throws -> Data {
        if csrfToken == nil { try await refreshToken() }
        var comps = URLComponents(url: config.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query
            // URLComponents leaves "+" as is, and the engine (Go) reads "+" in a query as a space,
            // so a path like ~/C++ would name a different, missing source.
            comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue(csrfToken, forHTTPHeaderField: "X-Kopia-Csrf-Token")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await session.data(for: req) } catch {
            csrfToken = nil
            throw KopiaError.unreachable(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let csrfRejected = String(decoding: data, as: UTF8.self).contains("CSRF")
        if (code == 401 || code == 403 || csrfRejected) && retry {
            csrfToken = nil
            return try await raw(path, method: method, query: query, body: body, retry: false)
        }
        guard (200..<300).contains(code) else {
            let text = String(decoding: data, as: UTF8.self)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = obj["error"] as? String {
                throw KopiaError.http(code, msg)
            }
            throw KopiaError.http(code, text)
        }
        return data
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], as type: T.Type) async throws -> T {
        let data = try await raw(path, query: query)
        do { return try decoder.decode(T.self, from: data) } catch {
            throw KopiaError.decoding(String(describing: T.self))
        }
    }

    func repoStatus() async throws -> RepoStatus {
        try await get("api/v1/repo/status", as: RepoStatus.self)
    }

    func tasks() async throws -> [EngineTask] {
        try await get("api/v1/tasks", as: TasksResponse.self).tasks
    }

    func sources() async throws -> SourcesResponse {
        try await get("api/v1/sources", as: SourcesResponse.self)
    }

    func snapshots(for source: SourceID) async throws -> [SnapshotItem] {
        try await get("api/v1/snapshots", query: source.queryItems, as: SnapshotsResponse.self).snapshots
    }

    func startUpload(_ source: SourceID) async throws {
        _ = try await raw("api/v1/sources/upload", method: "POST", query: source.queryItems, body: Data("{}".utf8))
    }

    func cancelUpload(_ source: SourceID) async throws {
        _ = try await raw("api/v1/sources/cancel", method: "POST", query: source.queryItems, body: Data("{}".utf8))
    }
}
