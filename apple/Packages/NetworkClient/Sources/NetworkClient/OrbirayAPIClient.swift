import Foundation

public enum APIClientError: Error, LocalizedError, Equatable {
    case invalidURL(String)
    case unauthorized
    case conflict(serverProgress: PlaybackProgressDTO?, message: String)
    case notFound
    case httpError(statusCode: Int, body: String)
    case decodingError(String)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let s): return "Invalid API URL: \(s)"
        case .unauthorized: return "Unauthorized (missing or expired Bearer token)"
        case .conflict(_, let msg): return "Progress conflict (409): \(msg)"
        case .notFound: return "Resource not found (404)"
        case .httpError(let code, let body): return "HTTP \(code): \(body)"
        case .decodingError(let msg): return "Decoding error: \(msg)"
        case .transportError(let msg): return "Transport error: \(msg)"
        }
    }
}

public protocol OrbirayAPIClientProtocol: Sendable {
    func setAccessToken(_ token: String?) async
    func healthz() async throws -> HealthResponse
    func register(username: String, password: String) async throws -> AuthTokenResponse
    func login(username: String, password: String) async throws -> AuthTokenResponse
    func refresh(refreshToken: String) async throws -> AuthTokenResponse
    func logout(refreshToken: String) async throws
    func listSources() async throws -> [MediaSourceDTO]
    func getSource(id: String) async throws -> MediaSourceDTO
    func createSource(_ payload: MediaSourcePayload) async throws -> MediaSourceDTO
    func updateSource(id: String, payload: MediaSourcePayload) async throws -> MediaSourceDTO
    func deleteSource(id: String) async throws
    func registerSourceFile(sourceId: String, relativePath: String) async throws -> RegisteredSourceFileDTO
    func scanSource(id: String, files: [ScanFilePayload]) async throws -> ScanSourceResponse
    func scanSourceBatched(id: String, files: [ScanFilePayload], maxItemsPerBatch: Int, maxBytesPerBatch: Int) async throws -> ScanSourceResponse
    func getLibraryHome(offset: Int, limit: Int) async throws -> LibraryHomeResponse
    func getLibraryItem(id: String) async throws -> LibraryItemDetailDTO
    func searchTMDB(query: String) async throws -> TMDBSearchResponse
    func getProgress(itemId: String) async throws -> PlaybackProgressDTO
    func putProgress(itemId: String, request: UpdatePlaybackProgressRequest) async throws -> PlaybackProgressDTO
}

public extension OrbirayAPIClientProtocol {
    func healthz() async throws -> HealthResponse { HealthResponse(status: "ok") }
    func refresh(refreshToken: String) async throws -> AuthTokenResponse { throw APIClientError.unauthorized }
    func logout(refreshToken: String) async throws {}
    func getSource(id: String) async throws -> MediaSourceDTO { throw APIClientError.notFound }
    func scanSource(id: String, files: [ScanFilePayload]) async throws -> ScanSourceResponse { ScanSourceResponse() }
    func scanSourceBatched(id: String, files: [ScanFilePayload], maxItemsPerBatch: Int = 200, maxBytesPerBatch: Int = 4 * 1024 * 1024) async throws -> ScanSourceResponse {
        ScanSourceResponse()
    }
    func getLibraryHome(offset: Int = 0, limit: Int = 60) async throws -> LibraryHomeResponse { LibraryHomeResponse() }
    func getLibraryItem(id: String) async throws -> LibraryItemDetailDTO { throw APIClientError.notFound }
    func searchTMDB(query: String) async throws -> TMDBSearchResponse { TMDBSearchResponse(cached: false, stale: false, results: []) }
}

public actor OrbirayAPIClient: OrbirayAPIClientProtocol {
    public static let defaultBaseURL = URL(string: "http://127.0.0.1:8787/api/v1")!

    public let baseURL: URL
    private let session: URLSession
    private var accessToken: String?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        baseURL: URL = OrbirayAPIClient.defaultBaseURL,
        session: URLSession = .shared,
        accessToken: String? = nil
    ) {
        self.baseURL = baseURL
        self.session = session
        self.accessToken = accessToken
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    public func setAccessToken(_ token: String?) async {
        self.accessToken = token
    }

    public func currentAccessToken() -> String? {
        accessToken
    }

    // MARK: - Health & Auth

    public func healthz() async throws -> HealthResponse {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw APIClientError.invalidURL(baseURL.absoluteString)
        }
        comps.path = "/healthz"
        guard let url = comps.url else {
            throw APIClientError.invalidURL("/healthz")
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw APIClientError.transportError("Non-HTTP response")
        }
        try validateStatus(http.statusCode, data: data)
        return try decoder.decode(HealthResponse.self, from: data)
    }

    public func register(username: String, password: String) async throws -> AuthTokenResponse {
        let req = AuthCredentialsRequest(username: username, password: password)
        let resp: AuthTokenResponse = try await send(path: "auth/register", method: "POST", body: req, requiresAuth: false)
        self.accessToken = resp.accessToken
        return resp
    }

    public func login(username: String, password: String) async throws -> AuthTokenResponse {
        let req = AuthCredentialsRequest(username: username, password: password)
        let resp: AuthTokenResponse = try await send(path: "auth/login", method: "POST", body: req, requiresAuth: false)
        self.accessToken = resp.accessToken
        return resp
    }

    public func refresh(refreshToken: String) async throws -> AuthTokenResponse {
        let req = RefreshTokenRequest(refreshToken: refreshToken)
        let resp: AuthTokenResponse = try await send(path: "auth/refresh", method: "POST", body: req, requiresAuth: false)
        self.accessToken = resp.accessToken
        return resp
    }

    public func logout(refreshToken: String) async throws {
        let req = RefreshTokenRequest(refreshToken: refreshToken)
        try await sendNoContent(path: "auth/logout", method: "POST", body: req, requiresAuth: false)
        self.accessToken = nil
    }

    // MARK: - Sources

    public func listSources() async throws -> [MediaSourceDTO] {
        try await send(path: "sources", method: "GET", body: Optional<Int>.none, requiresAuth: true)
    }

    public func getSource(id: String) async throws -> MediaSourceDTO {
        try await send(path: "sources/\(Self.escapePathComponent(id))", method: "GET", body: Optional<Int>.none, requiresAuth: true)
    }

    public func createSource(_ payload: MediaSourcePayload) async throws -> MediaSourceDTO {
        try await send(path: "sources", method: "POST", body: payload, requiresAuth: true)
    }

    public func updateSource(id: String, payload: MediaSourcePayload) async throws -> MediaSourceDTO {
        try await send(path: "sources/\(Self.escapePathComponent(id))", method: "PUT", body: payload, requiresAuth: true)
    }

    public func deleteSource(id: String) async throws {
        try await sendNoContent(path: "sources/\(Self.escapePathComponent(id))", method: "DELETE", body: Optional<Int>.none, requiresAuth: true)
    }

    public func registerSourceFile(sourceId: String, relativePath: String) async throws -> RegisteredSourceFileDTO {
        let body = RegisterSourceFileRequest(relativePath: relativePath)
        return try await send(
            path: "sources/\(Self.escapePathComponent(sourceId))/files",
            method: "POST",
            body: body,
            requiresAuth: true
        )
    }

    // MARK: - M2 Scan & Library

    public func scanSource(id: String, files: [ScanFilePayload]) async throws -> ScanSourceResponse {
        let req = ScanSourceRequest(files: files)
        return try await send(
            path: "sources/\(Self.escapePathComponent(id))/scan",
            method: "POST",
            body: req,
            requiresAuth: true
        )
    }

    public func scanSourceBatched(
        id: String,
        files: [ScanFilePayload],
        maxItemsPerBatch: Int = 200,
        maxBytesPerBatch: Int = 4 * 1024 * 1024
    ) async throws -> ScanSourceResponse {
        guard !files.isEmpty else { return ScanSourceResponse() }
        let limitItems = max(1, maxItemsPerBatch)
        let limitBytes = max(1024, maxBytesPerBatch - 32)

        var batches: [[ScanFilePayload]] = []
        var current: [ScanFilePayload] = []
        var currentBytes = 0

        for item in files {
            let itemBytes = (try? encoder.encode(item).count) ?? 256
            let projected = currentBytes + itemBytes + (current.isEmpty ? 0 : 1)
            if !current.isEmpty && (current.count >= limitItems || projected > limitBytes) {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append(item)
            currentBytes += itemBytes + (current.count > 1 ? 1 : 0)
        }
        if !current.isEmpty {
            batches.append(current)
        }

        var added = 0
        var updated = 0
        var unchanged = 0
        var skipped = 0
        var warnings = 0

        for batch in batches {
            let res = try await scanSource(id: id, files: batch)
            added += res.added
            updated += res.updated
            unchanged += res.unchanged
            skipped += res.skipped
            warnings += res.warnings
        }
        return ScanSourceResponse(added: added, updated: updated, unchanged: unchanged, skipped: skipped, warnings: warnings)
    }

    public func getLibraryHome(offset: Int = 0, limit: Int = 60) async throws -> LibraryHomeResponse {
        let clampedOffset = max(0, offset)
        let clampedLimit = max(1, min(200, limit))
        return try await send(
            path: "library/home",
            queryItems: [
                URLQueryItem(name: "offset", value: String(clampedOffset)),
                URLQueryItem(name: "limit", value: String(clampedLimit))
            ],
            method: "GET",
            body: Optional<Int>.none,
            requiresAuth: true
        )
    }

    public func getLibraryItem(id: String) async throws -> LibraryItemDetailDTO {
        try await send(
            path: "library/items/\(Self.escapePathComponent(id))",
            method: "GET",
            body: Optional<Int>.none,
            requiresAuth: true
        )
    }

    public func searchTMDB(query: String) async throws -> TMDBSearchResponse {
        try await send(
            path: "proxy/tmdb/search",
            queryItems: [URLQueryItem(name: "q", value: query)],
            method: "GET",
            body: Optional<Int>.none,
            requiresAuth: true
        )
    }

    // MARK: - Progress

    public func getProgress(itemId: String) async throws -> PlaybackProgressDTO {
        try await send(
            path: "progress/\(Self.escapePathComponent(itemId))",
            method: "GET",
            body: Optional<Int>.none,
            requiresAuth: true
        )
    }

    public func putProgress(
        itemId: String,
        request: UpdatePlaybackProgressRequest
    ) async throws -> PlaybackProgressDTO {
        try await send(
            path: "progress/\(Self.escapePathComponent(itemId))",
            method: "PUT",
            body: request,
            requiresAuth: true
        )
    }

    // MARK: - Core HTTP

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let combined = "\(trimmedBase)/\(trimmedPath)"
        guard var comps = URLComponents(string: combined) else {
            throw APIClientError.invalidURL(combined)
        }
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        guard let url = comps.url else {
            throw APIClientError.invalidURL(combined)
        }
        return url
    }

    private func send<RequestBody: Encodable, ResponseBody: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        body: RequestBody?,
        requiresAuth: Bool
    ) async throws -> ResponseBody {
        let url = try makeURL(path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if requiresAuth {
            guard let token = accessToken, !token.isEmpty else {
                throw APIClientError.unauthorized
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(body)
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw APIClientError.transportError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIClientError.transportError("Non-HTTP response")
        }

        try validateStatus(http.statusCode, data: data)

        do {
            return try decoder.decode(ResponseBody.self, from: data)
        } catch {
            throw APIClientError.decodingError(error.localizedDescription)
        }
    }

    private func sendNoContent<RequestBody: Encodable>(
        path: String,
        method: String,
        body: RequestBody?,
        requiresAuth: Bool
    ) async throws {
        let url = try makeURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        if requiresAuth {
            guard let token = accessToken, !token.isEmpty else {
                throw APIClientError.unauthorized
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(body)
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw APIClientError.transportError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIClientError.transportError("Non-HTTP response")
        }
        try validateStatus(http.statusCode, data: data)
    }

    private func validateStatus(_ statusCode: Int, data: Data) throws {
        switch statusCode {
        case 200..<300:
            return
        case 401:
            throw APIClientError.unauthorized
        case 404:
            throw APIClientError.notFound
        case 409:
            let serverProgress = try? decoder.decode(PlaybackProgressDTO.self, from: data)
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw APIClientError.conflict(serverProgress: serverProgress, message: bodyText)
        default:
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw APIClientError.httpError(statusCode: statusCode, body: bodyText)
        }
    }

    private static func escapePathComponent(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? component
    }
}
