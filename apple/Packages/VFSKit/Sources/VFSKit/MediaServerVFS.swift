import Foundation

/// 媒体服务器（Emby / Jellyfin / Plex）用户级播放进度与已看状态快照。
public struct MediaServerPlaybackState: Codable, Equatable, Sendable {
    public let positionSeconds: Double
    public let durationSeconds: Double
    public let played: Bool
    public let updatedAt: Date?
    public let userIdentity: String

    public init(
        positionSeconds: Double,
        durationSeconds: Double,
        played: Bool,
        updatedAt: Date? = nil,
        userIdentity: String
    ) {
        self.positionSeconds = (positionSeconds.isFinite && positionSeconds > 0) ? positionSeconds : 0
        self.durationSeconds = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : 0
        self.played = played
        self.updatedAt = updatedAt
        self.userIdentity = userIdentity
    }
}

// MARK: - Emby / Jellyfin VFS Adapter

/// Emby / Jellyfin 媒体服务器只读适配器：
/// - 支持 API Token（`X-Emby-Token`）或用户名密码登录（`POST /Users/AuthenticateByName`）
/// - 浏览媒体库视图与分级目录，并生成带认证头的直连播放流地址
public actor EmbyJellyfinVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind

    public let baseURL: URL
    private let username: String?
    private let password: String?
    private let configuredUserId: String?
    private var accessToken: String?
    private var resolvedUserId: String?
    private var hasVerifiedTokenUser: Bool = false
    private var markedPlayedItems: Set<String> = []
    private var activePlaySessions: [String: String] = [:]
    private let customHeaders: [String: String]
    private let session: URLSession

    public init(
        kind: VFSProtocolKind,
        baseURL: URL,
        username: String? = nil,
        password: String? = nil,
        apiToken: String? = nil,
        userId: String? = nil,
        customHeaders: [String: String] = [:],
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.protocolKind = (kind == .emby) ? .emby : .jellyfin
        self.baseURL = baseURL
        self.username = username?.isEmpty == true ? nil : username
        self.password = password?.isEmpty == true ? nil : password
        self.accessToken = apiToken?.isEmpty == true ? nil : apiToken
        let trimmedUser = userId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.configuredUserId = trimmedUser?.isEmpty == true ? nil : trimmedUser
        self.resolvedUserId = self.configuredUserId
        self.customHeaders = customHeaders
        self.session = session
    }

    public func ensureAuthenticated() async throws {
        if let token = accessToken, !token.isEmpty {
            if !hasVerifiedTokenUser {
                // 即使已配置显式 User ID，使用 API Token 时也必须通过 /Users/Me 核验当前 Token 真实所属用户，拒绝写错他人。
                let meUserId = try await fetchCurrentTokenUserId(token: token)
                if let configured = configuredUserId {
                    guard let meUserId, meUserId.caseInsensitiveCompare(configured) == .orderedSame else {
                        resolvedUserId = nil
                        throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) Token 对应用户与配置的 User ID 不一致，拒绝访问与同步。")
                    }
                    resolvedUserId = meUserId
                    hasVerifiedTokenUser = true
                } else if let meUserId {
                    resolvedUserId = meUserId
                    hasVerifiedTokenUser = true
                } else {
                    resolvedUserId = nil
                }
            }
            return
        }

        guard let user = username, !user.isEmpty else {
            throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 需要配置 API Token 或用户名/密码")
        }

        let authURL = baseURL.appendingPathComponent("Users/AuthenticateByName")
        var req = URLRequest(url: authURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &req, token: nil)
        for (k, v) in customHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let body: [String: String] = ["Username": user, "Pw": password ?? ""]
        req.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin auth response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 登录失败（HTTP \(http.statusCode)）")
        }

        struct AuthResp: Decodable {
            struct UserInfo: Decodable {
                let id: String
                enum CodingKeys: String, CodingKey { case id = "Id" }
            }
            let accessToken: String
            let user: UserInfo?

            enum CodingKeys: String, CodingKey {
                case accessToken = "AccessToken"
                case user = "User"
            }
        }
        let decoded = try JSONDecoder().decode(AuthResp.self, from: data)
        let loginUid = decoded.user?.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if let configured = configuredUserId {
            guard let loginUid, !loginUid.isEmpty,
                  loginUid.caseInsensitiveCompare(configured) == .orderedSame else {
                throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 登录账号与配置的 User ID 不一致，拒绝同步。")
            }
        }
        self.accessToken = decoded.accessToken
        if let loginUid, !loginUid.isEmpty {
            self.resolvedUserId = loginUid
            self.hasVerifiedTokenUser = true
        }
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        try await ensureAuthenticated()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }

        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let url: URL
        if trimmed.isEmpty {
            if let uid = resolvedUserId {
                url = baseURL.appendingPathComponent("Users/\(uid)/Views")
            } else {
                url = baseURL.appendingPathComponent("Items")
            }
        } else if trimmed.hasPrefix("folder:") {
            let parentId = String(trimmed.dropFirst("folder:".count))
            var comps: URLComponents?
            if let uid = resolvedUserId {
                comps = URLComponents(url: baseURL.appendingPathComponent("Users/\(uid)/Items"), resolvingAgainstBaseURL: false)
            } else {
                comps = URLComponents(url: baseURL.appendingPathComponent("Items"), resolvingAgainstBaseURL: false)
            }
            comps?.queryItems = [
                URLQueryItem(name: "ParentId", value: parentId),
                URLQueryItem(name: "Fields", value: "MediaSources,Path,Container,SeriesName,ParentIndexNumber,IndexNumber,ProductionYear,DateCreated"),
                URLQueryItem(name: "SortBy", value: "IsFolder,SortName")
            ]
            guard let built = comps?.url else {
                throw VFSError.invalidPath("Invalid Emby/Jellyfin parentId: \(parentId)")
            }
            url = built
        } else {
            throw VFSError.invalidPath("Unsupported Emby/Jellyfin browse path: \(relativePath)")
        }

        let data = try await sendGET(url: url, token: token)
        struct ItemsEnvelope: Decodable {
            struct MediaSource: Decodable {
                let container: String?
                let size: UInt64?
                enum CodingKeys: String, CodingKey {
                    case container = "Container"
                    case size = "Size"
                }
            }
            struct Item: Decodable {
                let id: String
                let name: String
                let isFolder: Bool?
                let type: String?
                let container: String?
                let seriesName: String?
                let parentIndexNumber: Int?
                let indexNumber: Int?
                let productionYear: Int?
                let dateCreated: String?
                let mediaSources: [MediaSource]?

                enum CodingKeys: String, CodingKey {
                    case id = "Id"
                    case name = "Name"
                    case isFolder = "IsFolder"
                    case type = "Type"
                    case container = "Container"
                    case seriesName = "SeriesName"
                    case parentIndexNumber = "ParentIndexNumber"
                    case indexNumber = "IndexNumber"
                    case productionYear = "ProductionYear"
                    case dateCreated = "DateCreated"
                    case mediaSources = "MediaSources"
                }
            }
            let items: [Item]
            enum CodingKeys: String, CodingKey { case items = "Items" }
        }

        let isoFracFormatter = ISO8601DateFormatter()
        isoFracFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFormatter = ISO8601DateFormatter()
        let decoded = try JSONDecoder().decode(ItemsEnvelope.self, from: data)
        return decoded.items.map { item in
            let folderTypes: Set<String> = ["CollectionFolder", "Folder", "Series", "Season", "BoxSet", "UserView"]
            let isDir = item.isFolder ?? folderTypes.contains(item.type ?? "")
            let createdDate: Date? = item.dateCreated.flatMap {
                isoFracFormatter.date(from: $0) ?? isoFormatter.date(from: $0)
            }
            if isDir {
                return VFSEntry(
                    name: item.name,
                    relativePath: "folder:\(item.id)",
                    isDirectory: true,
                    size: 0,
                    modifiedAt: createdDate,
                    contentType: "inode/directory"
                )
            }
            let rawContainer = (item.container ?? item.mediaSources?.first?.container ?? "mp4")
                .split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "mp4"
            let container = Self.sanitizeContainer(rawContainer)
            let size = item.mediaSources?.first?.size ?? 0
            let mime = VFSMimeType.forFilename("media.\(container)")
            let cleanTitle = Self.sanitizeFilenameComponent(item.name)
            // Preserve TV show / season / episode structure so TMDB scraper groups episodes properly instead of mis-scraping each episode as a movie.
            let displayName: String
            if item.type == "Episode",
               let rawSeries = item.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSeries.isEmpty {
                let series = Self.sanitizeFilenameComponent(rawSeries)
                if let ep = item.indexNumber, ep > 0 {
                    let seasonNum = max(0, item.parentIndexNumber ?? 1)
                    let epTag = String(format: "S%02dE%02d", seasonNum, ep)
                    displayName = Self.appendContainer("\(series) \(epTag) - \(cleanTitle)", container: container)
                } else {
                    displayName = Self.appendContainer("\(series) - \(cleanTitle)", container: container)
                }
            } else if let year = item.productionYear, year > 1800,
                      !cleanTitle.contains(String(year)) {
                displayName = "\(cleanTitle) (\(year))"
            } else {
                displayName = cleanTitle
            }
            return VFSEntry(
                name: displayName,
                relativePath: "item:\(item.id)|\(container)",
                isDirectory: false,
                size: size,
                modifiedAt: createdDate,
                contentType: mime == "application/octet-stream" ? "video/\(container)" : mime
            )
        }
    }

    private static func sanitizeFilenameComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "/", with: " - ")
            .replacingOccurrences(of: "\\", with: " - ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    fileprivate static func sanitizeContainer(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let ext = String(String.UnicodeScalarView(allowed)).lowercased()
        switch ext {
        case "matroska": return "mkv"
        case "mpegts": return "ts"
        default:
            return (!ext.isEmpty && ext.count <= 8) ? ext : "mp4"
        }
    }

    private static func appendContainer(_ stem: String, container: String) -> String {
        let suffix = ".\(container)"
        if stem.lowercased().hasSuffix(suffix) {
            return stem
        }
        return stem + suffix
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        let (itemId, container) = try parseItemDescriptor(relativePath)
        return VFSEntry(
            name: itemId,
            relativePath: relativePath,
            isDirectory: false,
            size: 0,
            contentType: VFSMimeType.forFilename("media.\(container)")
        )
    }

    public func openFile(at relativePath: String) async throws -> any VFSFileHandle {
        try await ensureAuthenticated()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let target = try await directPlaybackTarget(for: VFSEntry(name: relativePath, relativePath: relativePath, isDirectory: false, size: 0))
        guard case .directURL(let url, let headers, _, _, _) = target else {
            throw VFSError.unsupported("Unexpected Emby/Jellyfin target")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        let (_, resp) = try await session.data(for: req)
        guard let headHTTP = resp as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin HEAD response")
        }
        let headCode = headHTTP.statusCode
        if headCode == 401 || headCode == 403 {
            throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 认证失败（HTTP \(headCode)）")
        }
        if headCode == 404 {
            throw VFSError.notFound(relativePath)
        }
        let headAllowed = (200...299).contains(headCode)
        if !headAllowed && headCode != 405 && headCode != 501 {
            throw VFSError.connectionFailed("\(protocolKind.rawValue.capitalized) HEAD failed (HTTP \(headCode))")
        }
        var size = headAllowed ? (headHTTP.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0) : 0
        if size == 0 {
            size = try await Self.probeRangeTotalLength(
                url: url,
                headers: headers.merging(["X-Emby-Token": token]) { _, r in r },
                session: session
            )
        }
        return WebDAVFileHandle(url: url, length: size, contentType: "video/mp4", headers: headers, session: session)
    }

    fileprivate static func probeRangeTotalLength(url: URL, headers: [String: String], session: URLSession) async throws -> UInt64 {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (bytes, resp) = try await session.bytes(for: req)
        defer { bytes.task.cancel() }
        guard let http = resp as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Range probe response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VFSError.permissionDenied("媒体服务器认证失败（HTTP \(http.statusCode)）")
        }
        if http.statusCode == 404 {
            throw VFSError.notFound(url.lastPathComponent)
        }
        if (http.statusCode == 206 || http.statusCode == 416),
           let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
           rangeHeader.lowercased().hasPrefix("bytes "),
           let slash = rangeHeader.lastIndex(of: "/") {
            let tail = rangeHeader[rangeHeader.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            return tail == "*" ? 0 : (UInt64(tail) ?? 0)
        }
        if http.statusCode == 200,
           let cl = http.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) {
            return cl
        }
        guard (200...299).contains(http.statusCode) else {
            throw VFSError.connectionFailed("Range probe failed (HTTP \(http.statusCode))")
        }
        return 0
    }

    public func directPlaybackTarget(for entry: VFSEntry) async throws -> RemotePlaybackTarget {
        try await ensureAuthenticated()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let (itemId, container) = try parseItemDescriptor(entry.relativePath)
        // 令牌仅通过内存态 HTTP Header 传递，绝不写入播放 URL（防泄露至窗口状态或错误提示）
        var comps = URLComponents(
            url: baseURL.appendingPathComponent("Videos/\(itemId)/stream"),
            resolvingAgainstBaseURL: false
        )
        comps?.queryItems = [
            URLQueryItem(name: "static", value: "true")
        ]
        guard let streamURL = comps?.url else {
            throw VFSError.invalidPath("Cannot construct Emby/Jellyfin stream URL for \(itemId)")
        }
        var headers = customHeaders
        headers["X-Emby-Token"] = token
        if protocolKind == .jellyfin {
            headers["Authorization"] = authHeaderValue(token: token)
        } else {
            headers["X-Emby-Authorization"] = authHeaderValue(token: token)
            headers["Authorization"] = authHeaderValue(token: token)
        }
        return .directURL(
            url: streamURL,
            headers: headers,
            title: entry.name,
            hintsExtension: container,
            onRelease: nil
        )
    }

    /// 强制要求明确的 Emby/Jellyfin 用户身份；绝不允许猜测用户列表第一人。
    public func explicitUserId() async throws -> String {
        try await ensureAuthenticated()
        guard let uid = resolvedUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty else {
            throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 未指定明确的用户 ID，请使用账号密码登录或在来源设置中填写 User ID。")
        }
        return uid
    }

    public func fetchPlaybackState(for relativePath: String) async throws -> MediaServerPlaybackState {
        let uid = try await explicitUserId()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let (itemId, _) = try parseItemDescriptor(relativePath)
        let url = baseURL.appendingPathComponent("Users/\(uid)/Items/\(itemId)")
        let data = try await sendGET(url: url, token: token)
        struct ItemPlaybackResp: Decodable {
            struct UserData: Decodable {
                let playbackPositionTicks: Int64?
                let played: Bool?
                let lastPlayedDate: String?
                enum CodingKeys: String, CodingKey {
                    case playbackPositionTicks = "PlaybackPositionTicks"
                    case played = "Played"
                    case lastPlayedDate = "LastPlayedDate"
                }
            }
            let runTimeTicks: Int64?
            let userData: UserData?
            enum CodingKeys: String, CodingKey {
                case runTimeTicks = "RunTimeTicks"
                case userData = "UserData"
            }
        }
        let decoded = try JSONDecoder().decode(ItemPlaybackResp.self, from: data)
        let posSec = Double(decoded.userData?.playbackPositionTicks ?? 0) / 10_000_000.0
        let durSec = Double(decoded.runTimeTicks ?? 0) / 10_000_000.0
        let played = decoded.userData?.played ?? false
        let updated: Date? = decoded.userData?.lastPlayedDate.flatMap { raw in
            let isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = isoFrac.date(from: raw) { return d }
            return ISO8601DateFormatter().date(from: raw)
        }
        return MediaServerPlaybackState(
            positionSeconds: posSec,
            durationSeconds: durSec,
            played: played,
            updatedAt: updated,
            userIdentity: uid
        )
    }

    public func reportPlaybackStarted(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double
    ) async throws {
        let uid = try await explicitUserId()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let (itemId, _) = try parseItemDescriptor(relativePath)
        let ticks = Self.safeTicks(fromSeconds: positionSeconds)
        let playSessionId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        activePlaySessions[itemId] = playSessionId
        var req = URLRequest(url: baseURL.appendingPathComponent("Sessions/Playing"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &req, token: token)
        for (k, v) in customHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let payload: [String: Any] = [
            "ItemId": itemId,
            "UserId": uid,
            "PositionTicks": ticks,
            "IsPaused": false,
            "PlayMethod": "DirectStream",
            "PlaySessionId": playSessionId
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin playback start response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 同步认证失败（HTTP \(http.statusCode)）")
            }
            throw VFSError.connectionFailed("\(protocolKind.rawValue.capitalized) playback start sync failed (HTTP \(http.statusCode))")
        }
    }

    public func reportPlaybackProgress(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double,
        isPaused: Bool
    ) async throws {
        let uid = try await explicitUserId()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let (itemId, _) = try parseItemDescriptor(relativePath)
        let ticks = Self.safeTicks(fromSeconds: positionSeconds)
        var req = URLRequest(url: baseURL.appendingPathComponent("Sessions/Playing/Progress"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &req, token: token)
        for (k, v) in customHeaders { req.setValue(v, forHTTPHeaderField: k) }
        var payload: [String: Any] = [
            "ItemId": itemId,
            "UserId": uid,
            "PositionTicks": ticks,
            "IsPaused": isPaused,
            "PlayMethod": "DirectStream"
        ]
        if let playSessionId = activePlaySessions[itemId] {
            payload["PlaySessionId"] = playSessionId
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin progress response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 同步认证失败（HTTP \(http.statusCode)）")
            }
            throw VFSError.connectionFailed("\(protocolKind.rawValue.capitalized) progress sync failed (HTTP \(http.statusCode))")
        }
        if durationSeconds.isFinite, durationSeconds > 0, positionSeconds.isFinite,
           positionSeconds / durationSeconds >= 0.90 {
            if !markedPlayedItems.contains(itemId) {
                try await setPlayed(true, for: relativePath)
            }
        } else {
            markedPlayedItems.remove(itemId)
        }
    }

    public func reportPlaybackStopped(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double
    ) async throws {
        let uid = try await explicitUserId()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let (itemId, _) = try parseItemDescriptor(relativePath)
        let ticks = Self.safeTicks(fromSeconds: positionSeconds)
        var req = URLRequest(url: baseURL.appendingPathComponent("Sessions/Playing/Stopped"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &req, token: token)
        for (k, v) in customHeaders { req.setValue(v, forHTTPHeaderField: k) }
        var payload: [String: Any] = [
            "ItemId": itemId,
            "UserId": uid,
            "PositionTicks": ticks
        ]
        if let playSessionId = activePlaySessions.removeValue(forKey: itemId) {
            payload["PlaySessionId"] = playSessionId
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin stopped response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 同步认证失败（HTTP \(http.statusCode)）")
            }
            throw VFSError.connectionFailed("\(protocolKind.rawValue.capitalized) playback stop sync failed (HTTP \(http.statusCode))")
        }
        if durationSeconds.isFinite, durationSeconds > 0, positionSeconds.isFinite,
           positionSeconds / durationSeconds >= 0.90 {
            if !markedPlayedItems.contains(itemId) {
                try await setPlayed(true, for: relativePath)
            }
        }
    }

    public func setPlayed(_ played: Bool, for relativePath: String) async throws {
        let uid = try await explicitUserId()
        guard let token = accessToken else {
            throw VFSError.permissionDenied("Missing Emby/Jellyfin access token")
        }
        let (itemId, _) = try parseItemDescriptor(relativePath)
        var req = URLRequest(url: baseURL.appendingPathComponent("Users/\(uid)/PlayedItems/\(itemId)"))
        req.httpMethod = played ? "POST" : "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &req, token: token)
        for (k, v) in customHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin played state response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 同步认证失败（HTTP \(http.statusCode)）")
            }
            throw VFSError.connectionFailed("\(protocolKind.rawValue.capitalized) played state update failed (HTTP \(http.statusCode))")
        }
        if played {
            markedPlayedItems.insert(itemId)
        } else {
            markedPlayedItems.remove(itemId)
        }
    }

    private static func safeTicks(fromSeconds seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        // 钳制到 10 亿秒以内，避免乘以 10_000_000 转换 Int64 溢出崩溃。
        let clamped = min(seconds, 1_000_000_000.0)
        return Int64((clamped * 10_000_000.0).rounded())
    }

    /// 仅解析当前认证 Token 自身对应的用户（`GET /Users/Me`），绝不读取 `/Users` 列表猜测第一人。
    private func fetchCurrentTokenUserId(token: String) async throws -> String? {
        let url = baseURL.appendingPathComponent("Users/Me")
        let data = try await sendGET(url: url, token: token)
        struct MinimalUser: Decodable {
            let id: String?
            enum CodingKeys: String, CodingKey { case id = "Id" }
        }
        let user = try JSONDecoder().decode(MinimalUser.self, from: data)
        let trimmed = user.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func sendGET(url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &req, token: token)
        for (k, v) in customHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Emby/Jellyfin HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("\(protocolKind.rawValue.capitalized) 认证失败（HTTP \(http.statusCode)）")
            }
            throw VFSError.connectionFailed("\(protocolKind.rawValue.capitalized) request failed (HTTP \(http.statusCode))")
        }
        return data
    }

    private func applyAuthHeaders(to req: inout URLRequest, token: String?) {
        let mediaBrowserHeader = authHeaderValue(token: token)
        if protocolKind == .jellyfin {
            // Jellyfin 官方服务端要求标准 Authorization: MediaBrowser ...
            req.setValue(mediaBrowserHeader, forHTTPHeaderField: "Authorization")
        } else {
            req.setValue(mediaBrowserHeader, forHTTPHeaderField: "X-Emby-Authorization")
            req.setValue(mediaBrowserHeader, forHTTPHeaderField: "Authorization")
        }
        if let token, !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }
    }

    private func authHeaderValue(token: String?) -> String {
        var base = #"MediaBrowser Client="Orbiray", Device="Apple", DeviceId="orbiray-apple", Version="1.0""#
        if let token, !token.isEmpty {
            base += #", Token="\#(token)""#
        }
        return base
    }

    private func parseItemDescriptor(_ relativePath: String) throws -> (String, String) {
        guard relativePath.hasPrefix("item:") else {
            throw VFSError.invalidPath("Invalid Emby/Jellyfin item path: \(relativePath)")
        }
        let body = String(relativePath.dropFirst("item:".count))
        let parts = body.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let rawId = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawId.isEmpty else {
            throw VFSError.invalidPath("Empty Emby/Jellyfin item id: \(relativePath)")
        }
        let container = parts.count > 1 && !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            : "mp4"
        return (rawId, container)
    }
}

// MARK: - Plex VFS Adapter

/// Plex 媒体服务器只读适配器：基于 `X-Plex-Token` 与 JSON API 浏览媒体库分区、剧集并直连媒体分片流。
public actor PlexVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind = .plex

    public let baseURL: URL
    private let token: String
    private let explicitUserId: String?
    private var verifiedAccountIdentity: String?
    private var markedPlayedKeys: Set<String> = []
    private let customHeaders: [String: String]
    private let session: URLSession

    public init(
        baseURL: URL,
        token: String,
        userId: String? = nil,
        customHeaders: [String: String] = [:],
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.baseURL = baseURL
        self.token = token
        self.explicitUserId = userId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : userId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customHeaders = customHeaders
        self.session = session
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        guard !token.isEmpty else {
            throw VFSError.permissionDenied("Plex 需要配置 X-Plex-Token")
        }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        if trimmed.isEmpty {
            let url = baseURL.appendingPathComponent("library/sections")
            let data = try await sendGET(url: url)
            struct SectionsResp: Decodable {
                struct Container: Decodable {
                    struct Dir: Decodable {
                        let key: String
                        let title: String
                    }
                    let directory: [Dir]?
                    enum CodingKeys: String, CodingKey { case directory = "Directory" }
                }
                let mediaContainer: Container
                enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
            }
            let decoded = try JSONDecoder().decode(SectionsResp.self, from: data)
            return (decoded.mediaContainer.directory ?? []).map { dir in
                VFSEntry(
                    name: dir.title,
                    relativePath: "section:\(dir.key)",
                    isDirectory: true,
                    size: 0,
                    contentType: "inode/directory"
                )
            }
        }

        let endpointPath: String
        if trimmed.hasPrefix("section:") {
            let key = String(trimmed.dropFirst("section:".count))
            endpointPath = "library/sections/\(key)/all"
        } else if trimmed.hasPrefix("children:") {
            let ratingKey = String(trimmed.dropFirst("children:".count))
            endpointPath = "library/metadata/\(ratingKey)/children"
        } else {
            throw VFSError.invalidPath("Unsupported Plex browse path: \(relativePath)")
        }

        let data = try await sendGET(url: baseURL.appendingPathComponent(endpointPath))
        struct MetadataResp: Decodable {
            struct Container: Decodable {
                struct Part: Decodable {
                    let key: String
                    let size: UInt64?
                    let container: String?
                }
                struct Media: Decodable {
                    let container: String?
                    let part: [Part]?
                    enum CodingKeys: String, CodingKey {
                        case container
                        case part = "Part"
                    }
                }
                struct Item: Decodable {
                    let ratingKey: String
                    let title: String
                    let type: String?
                    let grandparentTitle: String?
                    let parentIndex: Int?
                    let index: Int?
                    let year: Int?
                    let addedAt: TimeInterval?
                    let media: [Media]?
                    enum CodingKeys: String, CodingKey {
                        case ratingKey, title, type, grandparentTitle, parentIndex, index, year, addedAt
                        case media = "Media"
                    }
                }
                let metadata: [Item]?
                enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
            }
            let mediaContainer: Container
            enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
        }

        let decoded = try JSONDecoder().decode(MetadataResp.self, from: data)
        return (decoded.mediaContainer.metadata ?? []).compactMap { item in
            let addedDate: Date? = item.addedAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            if let part = item.media?.first?.part?.first {
                let rawContainer = (part.container ?? item.media?.first?.container ?? "mp4").lowercased()
                let container = EmbyJellyfinVFS.sanitizeContainer(rawContainer)
                let mime = VFSMimeType.forFilename("media.\(container)")
                let cleanTitle = item.title
                    .replacingOccurrences(of: "\0", with: "")
                    .replacingOccurrences(of: "/", with: " - ")
                    .replacingOccurrences(of: "\\", with: " - ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let safeTitle = cleanTitle.isEmpty ? "Untitled" : cleanTitle
                let suffix = ".\(container)"
                let withExt: (String) -> String = { stem in
                    stem.lowercased().hasSuffix(suffix) ? stem : stem + suffix
                }
                let displayName: String
                if item.type == "episode",
                   let rawShow = item.grandparentTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !rawShow.isEmpty {
                    let show = rawShow
                        .replacingOccurrences(of: "\0", with: "")
                        .replacingOccurrences(of: "/", with: " - ")
                        .replacingOccurrences(of: "\\", with: " - ")
                    if let ep = item.index, ep > 0 {
                        let seasonNum = max(0, item.parentIndex ?? 1)
                        displayName = withExt("\(show) \(String(format: "S%02dE%02d", seasonNum, ep)) - \(safeTitle)")
                    } else {
                        displayName = withExt("\(show) - \(safeTitle)")
                    }
                } else if let year = item.year, year > 1800, !safeTitle.contains(String(year)) {
                    displayName = "\(safeTitle) (\(year))"
                } else {
                    displayName = safeTitle
                }
                return VFSEntry(
                    name: displayName,
                    relativePath: "part:\(part.key)|\(container)|\(item.ratingKey)",
                    isDirectory: false,
                    size: part.size ?? 0,
                    modifiedAt: addedDate,
                    contentType: mime == "application/octet-stream" ? "video/\(container)" : mime
                )
            }
            return VFSEntry(
                name: item.title,
                relativePath: "children:\(item.ratingKey)",
                isDirectory: true,
                size: 0,
                modifiedAt: addedDate,
                contentType: "inode/directory"
            )
        }
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        let (_, container, _) = try parsePartDescriptor(relativePath)
        return VFSEntry(
            name: URL(fileURLWithPath: relativePath).lastPathComponent,
            relativePath: relativePath,
            isDirectory: false,
            size: 0,
            contentType: VFSMimeType.forFilename("media.\(container)")
        )
    }

    public func openFile(at relativePath: String) async throws -> any VFSFileHandle {
        let target = try directPlaybackTarget(for: VFSEntry(name: relativePath, relativePath: relativePath, isDirectory: false, size: 0))
        guard case .directURL(let url, let headers, _, _, _) = target else {
            throw VFSError.unsupported("Unexpected Plex playback target")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (_, resp) = try await session.data(for: req)
        guard let headHTTP = resp as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Plex HEAD response")
        }
        let headCode = headHTTP.statusCode
        if headCode == 401 || headCode == 403 {
            throw VFSError.permissionDenied("Plex 认证失败（HTTP \(headCode)）")
        }
        if headCode == 404 {
            throw VFSError.notFound(relativePath)
        }
        let headAllowed = (200...299).contains(headCode)
        if !headAllowed && headCode != 405 && headCode != 501 {
            throw VFSError.connectionFailed("Plex HEAD failed (HTTP \(headCode))")
        }
        var size = headAllowed ? (headHTTP.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0) : 0
        if size == 0 {
            size = try await EmbyJellyfinVFS.probeRangeTotalLength(url: url, headers: headers, session: session)
        }
        return WebDAVFileHandle(url: url, length: size, contentType: "video/mp4", headers: headers, session: session)
    }

    public func directPlaybackTarget(for entry: VFSEntry) throws -> RemotePlaybackTarget {
        guard !token.isEmpty else {
            throw VFSError.permissionDenied("Plex 需要配置 X-Plex-Token")
        }
        let (partKey, container, _) = try parsePartDescriptor(entry.relativePath)
        let cleanedKey = partKey.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // 令牌仅通过内存态 X-Plex-Token HTTP Header 传递，绝不写入播放 URL
        let streamURL = baseURL.appendingPathComponent(cleanedKey)
        var headers = customHeaders
        headers["X-Plex-Token"] = token
        return .directURL(
            url: streamURL,
            headers: headers,
            title: entry.name,
            hintsExtension: container,
            onRelease: nil
        )
    }

    /// 校验当前 `X-Plex-Token` 对应的明确账户身份；若同时配置了 `explicitUserId`，必须与 Token 真实账户一致，严禁写错用户或猜测第一人。
    public func explicitAccountIdentity() async throws -> String {
        guard !token.isEmpty else {
            throw VFSError.permissionDenied("Plex 需要配置 X-Plex-Token")
        }
        if let verified = verifiedAccountIdentity, !verified.isEmpty {
            return verified
        }
        let data = try await sendGET(url: baseURL.appendingPathComponent("myplex/account"))
        struct MyPlexResp: Decodable {
            struct MyPlex: Decodable {
                let id: String?
                let username: String?
                let title: String?
                let email: String?

                private enum CodingKeys: String, CodingKey {
                    case id, username, title, email
                }

                init(from decoder: Decoder) throws {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    if let s = try? c.decode(String.self, forKey: .id) {
                        self.id = s
                    } else if let n = try? c.decode(Int.self, forKey: .id) {
                        self.id = String(n)
                    } else {
                        self.id = nil
                    }
                    self.username = try c.decodeIfPresent(String.self, forKey: .username)
                    self.title = try c.decodeIfPresent(String.self, forKey: .title)
                    self.email = try c.decodeIfPresent(String.self, forKey: .email)
                }
            }
            let myPlex: MyPlex?
            enum CodingKeys: String, CodingKey { case myPlex = "MyPlex" }
        }
        guard let decoded = try? JSONDecoder().decode(MyPlexResp.self, from: data),
              let account = decoded.myPlex else {
            throw VFSError.permissionDenied("Plex 无法确认当前 Token 对应的明确账户身份，拒绝同步。")
        }
        let aliases = [account.username, account.title, account.email, account.id]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let primaryIdentity = aliases.first else {
            throw VFSError.permissionDenied("Plex 无法确认当前 Token 对应的明确账户身份，拒绝同步。")
        }
        if let configured = explicitUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            let matches = aliases.contains { $0.caseInsensitiveCompare(configured) == .orderedSame }
            guard matches else {
                throw VFSError.permissionDenied("Plex Token 对应账户（\(primaryIdentity)）与配置的 User ID 不一致，拒绝同步。")
            }
        }
        verifiedAccountIdentity = primaryIdentity
        return primaryIdentity
    }

    public func fetchPlaybackState(for relativePath: String) async throws -> MediaServerPlaybackState {
        let identity = try await explicitAccountIdentity()
        let (_, _, ratingKey) = try parsePartDescriptor(relativePath)
        guard let ratingKey, !ratingKey.isEmpty else {
            throw VFSError.invalidPath("Plex 条目缺少 ratingKey，无法同步进度")
        }
        let data = try await sendGET(url: baseURL.appendingPathComponent("library/metadata/\(ratingKey)"))
        struct MetadataResp: Decodable {
            struct Container: Decodable {
                struct Item: Decodable {
                    let viewOffset: Int64?
                    let duration: Int64?
                    let viewCount: Int?
                    let lastViewedAt: Double?
                }
                let metadata: [Item]?
                enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
            }
            let mediaContainer: Container
            enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
        }
        let decoded = try JSONDecoder().decode(MetadataResp.self, from: data)
        let first = decoded.mediaContainer.metadata?.first
        let posSec = Double(first?.viewOffset ?? 0) / 1000.0
        let durSec = Double(first?.duration ?? 0) / 1000.0
        let played = (first?.viewCount ?? 0) > 0
        let updated = first?.lastViewedAt.map { Date(timeIntervalSince1970: $0) }
        return MediaServerPlaybackState(
            positionSeconds: posSec,
            durationSeconds: durSec,
            played: played,
            updatedAt: updated,
            userIdentity: identity
        )
    }

    public func reportPlaybackStarted(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double
    ) async throws {
        try await sendTimeline(
            for: relativePath,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            state: "playing"
        )
    }

    public func reportPlaybackProgress(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double,
        isPaused: Bool
    ) async throws {
        try await sendTimeline(
            for: relativePath,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            state: isPaused ? "paused" : "playing"
        )
    }

    public func reportPlaybackStopped(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double
    ) async throws {
        try await sendTimeline(
            for: relativePath,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            state: "stopped"
        )
    }

    private func sendTimeline(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double,
        state: String
    ) async throws {
        _ = try await explicitAccountIdentity()
        let (_, _, ratingKey) = try parsePartDescriptor(relativePath)
        guard let ratingKey, !ratingKey.isEmpty else {
            throw VFSError.invalidPath("Plex 条目缺少 ratingKey，无法上报进度")
        }
        var comps = URLComponents(url: baseURL.appendingPathComponent(":/timeline"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "ratingKey", value: ratingKey),
            URLQueryItem(name: "key", value: "/library/metadata/\(ratingKey)"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "time", value: String(Self.safeMilliseconds(fromSeconds: positionSeconds))),
            URLQueryItem(name: "duration", value: String(Self.safeMilliseconds(fromSeconds: durationSeconds)))
        ]
        guard let url = comps?.url else {
            throw VFSError.invalidPath("Invalid Plex timeline URL")
        }
        _ = try await sendGET(url: url)
        if durationSeconds.isFinite, durationSeconds > 0, positionSeconds.isFinite,
           positionSeconds / durationSeconds >= 0.90 {
            if !markedPlayedKeys.contains(ratingKey) {
                try await setPlayed(true, for: relativePath)
            }
        } else {
            markedPlayedKeys.remove(ratingKey)
        }
    }

    public func setPlayed(_ played: Bool, for relativePath: String) async throws {
        _ = try await explicitAccountIdentity()
        let (_, _, ratingKey) = try parsePartDescriptor(relativePath)
        guard let ratingKey, !ratingKey.isEmpty else {
            throw VFSError.invalidPath("Plex 条目缺少 ratingKey，无法更新已看状态")
        }
        let endpoint = played ? ":/scrobble" : ":/unscrobble"
        var comps = URLComponents(url: baseURL.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            URLQueryItem(name: "key", value: ratingKey)
        ]
        guard let url = comps?.url else {
            throw VFSError.invalidPath("Invalid Plex scrobble URL")
        }
        _ = try await sendGET(url: url)
        if played {
            markedPlayedKeys.insert(ratingKey)
        } else {
            markedPlayedKeys.remove(ratingKey)
        }
    }

    private static func safeMilliseconds(fromSeconds seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let clamped = min(seconds, 1_000_000_000.0)
        return Int64((clamped * 1000.0).rounded())
    }

    private func sendGET(url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        for (k, v) in customHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid Plex HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("Plex 认证失败（HTTP \(http.statusCode)）")
            }
            throw VFSError.connectionFailed("Plex request failed (HTTP \(http.statusCode))")
        }
        return data
    }

    private func parsePartDescriptor(_ relativePath: String) throws -> (String, String, String?) {
        guard relativePath.hasPrefix("part:") else {
            throw VFSError.invalidPath("Invalid Plex part path: \(relativePath)")
        }
        let body = String(relativePath.dropFirst("part:".count))
        let parts = body.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard let rawKey = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawKey.isEmpty else {
            throw VFSError.invalidPath("Empty Plex part key: \(relativePath)")
        }
        let container = parts.count > 1 && !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            : "mp4"
        let ratingKey = parts.count > 2 && !parts[2].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        return (rawKey, container, ratingKey)
    }
}

// MARK: - Unified Network Source Session

/// 统一网络媒体源连接会话：屏蔽 SMB / WebDAV / HTTP(HLS) / Emby / Jellyfin / Plex 差异，
/// 提供统一的目录浏览、点播目标解析与会话断开释放。
public actor NetworkSourceSession {
    public nonisolated let config: NetworkMediaSourceConfig
    private let secret: NetworkSourceSecret?
    private let session: URLSession

    private var smbVFS: SMBVFS?
    private var webdavVFS: WebDAVVFS?
    private var httpVFS: HTTPMediaVFS?
    private var embyVFS: EmbyJellyfinVFS?
    private var plexVFS: PlexVFS?

    public init(
        config: NetworkMediaSourceConfig,
        secret: NetworkSourceSecret?,
        urlSession: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.config = config
        self.secret = secret
        self.session = urlSession
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        switch config.protocolKind {
        case .smb:
            let vfs = try getOrCreateSMBVFS()
            return try await vfs.listDirectory(at: relativePath)
        case .webdav:
            let vfs = try getOrCreateWebDAVVFS()
            return try await vfs.listDirectory(at: relativePath)
        case .http:
            let vfs = try getOrCreateHTTPVFS()
            return try await vfs.listDirectory(at: relativePath)
        case .emby, .jellyfin:
            let vfs = try getOrCreateEmbyVFS()
            return try await vfs.listDirectory(at: relativePath)
        case .plex:
            let vfs = try getOrCreatePlexVFS()
            return try await vfs.listDirectory(at: relativePath)
        case .local:
            throw VFSError.unsupported("Use LocalVFS for local sources")
        }
    }

    public func deleteItem(at relativePath: String, isDirectory: Bool = false) async throws {
        switch config.protocolKind {
        case .smb:
            let vfs = try getOrCreateSMBVFS()
            try await vfs.deleteFile(at: relativePath)
        case .webdav:
            let vfs = try getOrCreateWebDAVVFS()
            try await vfs.deleteItem(at: relativePath, isDirectory: isDirectory)
        default:
            throw VFSError.unsupported("此媒体源协议不支持远端删除")
        }
    }

    public func renameItem(at relativePath: String, to newName: String, isDirectory: Bool = false) async throws -> String {
        switch config.protocolKind {
        case .smb:
            let vfs = try getOrCreateSMBVFS()
            return try await vfs.renameItem(at: relativePath, to: newName)
        case .webdav:
            let vfs = try getOrCreateWebDAVVFS()
            return try await vfs.renameItem(at: relativePath, to: newName, isDirectory: isDirectory)
        default:
            throw VFSError.unsupported("此媒体源协议不支持远端重命名")
        }
    }

    /// 递归扫描当前网络源内的可播视频、同目录 `.nfo` 与本地海报相对路径（用于海报墙入库）。
    public func scan(maxDepth: Int = 6) async throws -> [ScannedVFSFile] {
        let vfs: any VFSFileSystem
        switch config.protocolKind {
        case .smb:
            vfs = try getOrCreateSMBVFS()
        case .webdav:
            vfs = try getOrCreateWebDAVVFS()
        case .http:
            vfs = try getOrCreateHTTPVFS()
        case .emby, .jellyfin:
            vfs = try getOrCreateEmbyVFS()
        case .plex:
            vfs = try getOrCreatePlexVFS()
        case .local:
            throw VFSError.unsupported("Use LocalVFS for local sources")
        }
        return try await VFSScanner().scan(fileSystem: vfs, maxDepth: maxDepth)
    }

    /// 读取远端小文件（如海报图片）以缓存至本机海报墙，限制单文件最大字节数。
    public func subtitleReader() -> NetworkSourceSession {
        NetworkSourceSession(config: config, secret: secret, urlSession: session)
    }

    public func fetchFileData(relativePath: String, maxBytes: Int = 4 * 1024 * 1024) async -> Data? {
        let vfs: any VFSFileSystem
        switch config.protocolKind {
        case .smb:
            guard let s = try? getOrCreateSMBVFS() else { return nil }
            vfs = s
        case .webdav:
            guard let w = try? getOrCreateWebDAVVFS() else { return nil }
            vfs = w
        case .http:
            guard let h = try? getOrCreateHTTPVFS() else { return nil }
            vfs = h
        default:
            return nil
        }

        guard let handle = try? await vfs.openFile(at: relativePath) else { return nil }
        defer { Task { await handle.close() } }
        guard handle.length > 0, handle.length <= UInt64(maxBytes) else { return nil }

        var result = Data()
        result.reserveCapacity(Int(handle.length))
        var offset: UInt64 = 0
        let chunkSize = 256 * 1024
        while offset < handle.length {
            let remaining = Int(min(UInt64(chunkSize), handle.length - offset))
            guard let chunk = try? await handle.read(at: offset, length: remaining), !chunk.isEmpty else {
                break
            }
            result.append(chunk)
            offset += UInt64(chunk.count)
        }
        return result.isEmpty ? nil : result
    }

    /// 按媒体库记录的 `relativePath` 直接构造点播目标（供海报墙与详情页续播使用）。
    public func preparePlaybackTarget(relativePath: String, title: String? = nil) async throws -> RemotePlaybackTarget {
        let resolvedName: String
        if relativePath.hasPrefix("item:") || relativePath.hasPrefix("part:") {
            let parts = relativePath.split(separator: "|", maxSplits: 2).map(String.init)
            let ext = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "mp4"
            resolvedName = title.map { "\($0).\(ext)" } ?? "media.\(ext)"
        } else {
            let last = URL(fileURLWithPath: relativePath).lastPathComponent
            resolvedName = last.isEmpty ? (title ?? "media.bin") : last
        }
        let syntheticEntry = VFSEntry(
            name: resolvedName,
            relativePath: relativePath,
            isDirectory: false,
            size: 0,
            contentType: VFSMimeType.forFilename(resolvedName)
        )
        let target = try await preparePlaybackTarget(for: syntheticEntry)
        guard let customTitle = title, !customTitle.isEmpty else {
            return target
        }
        switch target {
        case .directURL(let url, let headers, _, let hintsExt, let onRelease):
            return .directURL(url: url, headers: headers, title: customTitle, hintsExtension: hintsExt, onRelease: onRelease)
        case .proxiedFile(let handle, let filename, _, let hintsExt, let onRelease):
            return .proxiedFile(handle: handle, filename: filename, title: customTitle, hintsExtension: hintsExt, onRelease: onRelease)
        }
    }

    /// 为点播条目构造播放目标：
    /// - SMB：建立独立只读 SMB 连接与句柄，交由 `LocalHTTPStreamProxy` 代理并在关窗时关闭句柄与断开连接
    /// - WebDAV / HTTP(HLS) / Emby / Jellyfin / Plex：返回带认证头的直连播放 URL
    public func preparePlaybackTarget(for entry: VFSEntry) async throws -> RemotePlaybackTarget {
        if [.smb, .webdav].contains(config.protocolKind),
           ["iso","bdmv","mpls"].contains((entry.name as NSString).pathExtension.lowercased()) {
            let vfs: any VFSFileSystem
            if config.protocolKind == .smb {
                vfs = SMBVFS(endpoint: try config.resolvedSMBEndpoint(), credentials: makeSMBCredentials())
            } else { vfs = try getOrCreateWebDAVVFS() }
            do {
                let handle = try await NetworkDisc.open(vfs: vfs, path: entry.relativePath)
                return .proxiedFile(handle: handle, filename: "main.m2ts", title: entry.name, hintsExtension: "m2ts", onRelease: {
                    await handle.close()
                    await (vfs as? SMBVFS)?.disconnect()
                })
            } catch {
                await (vfs as? SMBVFS)?.disconnect()
                throw error
            }
        }
        switch config.protocolKind {
        case .smb:
            let endpoint = try config.resolvedSMBEndpoint()
            let creds = makeSMBCredentials()
            let playbackVFS = SMBVFS(endpoint: endpoint, credentials: creds)
            let handle: any VFSFileHandle
            do {
                handle = try await playbackVFS.openFile(at: entry.relativePath)
            } catch {
                await playbackVFS.disconnect()
                throw error
            }
            let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
            return .proxiedFile(
                handle: handle,
                filename: entry.name,
                title: entry.name,
                hintsExtension: ext.isEmpty ? nil : ext,
                onRelease: {
                    await handle.cancel()
                    await handle.close()
                    await playbackVFS.disconnect()
                }
            )
        case .webdav:
            let vfs = try getOrCreateWebDAVVFS()
            let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
            if ext == "m3u8" || entry.mediaContainer == "m3u8" {
                return try await vfs.directPlaybackTarget(for: entry)
            }
            do {
                let handle = try await vfs.openFileWithRangeProbe(at: entry.relativePath)
                return .proxiedFile(
                    handle: handle,
                    filename: entry.name,
                    title: entry.name,
                    hintsExtension: ext.isEmpty ? nil : ext,
                    onRelease: {
                        await handle.cancel()
                        await handle.close()
                    }
                )
            } catch VFSError.unsupported {
                // 服务端不支持 Range 随机读或无法通过 HEAD/Range 探测长度时，安全回退至带鉴权头的直连播放
                return try await vfs.directPlaybackTarget(for: entry)
            } catch let urlError as URLError where Self.isOfflineReachabilityError(urlError) {
                // 断网或网络不可达时允许回退返回可准备的直连 URL（保留 401/403/404 与服务端 5xx 错误不吞掉）
                return try await vfs.directPlaybackTarget(for: entry)
            }
        case .http:
            let vfs = try getOrCreateHTTPVFS()
            return try await vfs.directPlaybackTarget(for: entry)
        case .emby, .jellyfin:
            let vfs = try getOrCreateEmbyVFS()
            return try await vfs.directPlaybackTarget(for: entry)
        case .plex:
            let vfs = try getOrCreatePlexVFS()
            return try await vfs.directPlaybackTarget(for: entry)
        case .local:
            throw VFSError.unsupported("Use LocalVFS for local sources")
        }
    }

    /// 打开远端可读文件句柄，供离线下载队列按字节偏移断点续传（支持 SMB / WebDAV / HTTP / Emby / Jellyfin / Plex）。
    /// 关闭返回的句柄时会自动释放底层网络会话连接，避免 SMB 等长连接泄漏。
    public func openFileForDownload(relativePath: String) async throws -> any VFSFileHandle {
        let underlying: any VFSFileHandle
        do {
            switch config.protocolKind {
            case .smb:
                underlying = try await getOrCreateSMBVFS().openFile(at: relativePath)
            case .webdav:
                underlying = try await getOrCreateWebDAVVFS().openFile(at: relativePath)
            case .http:
                underlying = try await getOrCreateHTTPVFS().openFile(at: relativePath)
            case .emby, .jellyfin:
                underlying = try await getOrCreateEmbyVFS().openFile(at: relativePath)
            case .plex:
                underlying = try await getOrCreatePlexVFS().openFile(at: relativePath)
            case .local:
                throw VFSError.unsupported("Local source does not require network download session")
            }
        } catch {
            await disconnect()
            throw error
        }
        // 强捕获 self（SessionReleasingFileHandle.close() 内部执行后立即置空 onClose，无循环引用），
        // 防止临时 session 提前析构导致 SMB smb2_context 与 TCP 连接永久泄漏。
        return SessionReleasingFileHandle(underlying: underlying, onClose: {
            await self.disconnect()
        })
    }

    public func fetchServerPlaybackState(for relativePath: String) async throws -> MediaServerPlaybackState? {
        switch config.protocolKind {
        case .emby, .jellyfin:
            return try await getOrCreateEmbyVFS().fetchPlaybackState(for: relativePath)
        case .plex:
            return try await getOrCreatePlexVFS().fetchPlaybackState(for: relativePath)
        default:
            return nil
        }
    }

    public func reportServerPlaybackStarted(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double
    ) async throws {
        switch config.protocolKind {
        case .emby, .jellyfin:
            try await getOrCreateEmbyVFS().reportPlaybackStarted(
                for: relativePath,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds
            )
        case .plex:
            try await getOrCreatePlexVFS().reportPlaybackStarted(
                for: relativePath,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds
            )
        default:
            break
        }
    }

    public func reportServerPlaybackProgress(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double,
        isPaused: Bool
    ) async throws {
        switch config.protocolKind {
        case .emby, .jellyfin:
            try await getOrCreateEmbyVFS().reportPlaybackProgress(
                for: relativePath,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds,
                isPaused: isPaused
            )
        case .plex:
            try await getOrCreatePlexVFS().reportPlaybackProgress(
                for: relativePath,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds,
                isPaused: isPaused
            )
        default:
            break
        }
    }

    public func reportServerPlaybackStopped(
        for relativePath: String,
        positionSeconds: Double,
        durationSeconds: Double
    ) async throws {
        switch config.protocolKind {
        case .emby, .jellyfin:
            try await getOrCreateEmbyVFS().reportPlaybackStopped(
                for: relativePath,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds
            )
        case .plex:
            try await getOrCreatePlexVFS().reportPlaybackStopped(
                for: relativePath,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds
            )
        default:
            break
        }
    }

    public func setServerPlayed(_ played: Bool, for relativePath: String) async throws {
        switch config.protocolKind {
        case .emby, .jellyfin:
            try await getOrCreateEmbyVFS().setPlayed(played, for: relativePath)
        case .plex:
            try await getOrCreatePlexVFS().setPlayed(played, for: relativePath)
        default:
            break
        }
    }

    public func disconnect() async {
        if let smbVFS {
            await smbVFS.disconnect()
            self.smbVFS = nil
        }
        webdavVFS = nil
        httpVFS = nil
        embyVFS = nil
        plexVFS = nil
    }

    // MARK: - Private Builders

    private static func isOfflineReachabilityError(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private func makeSMBCredentials() -> SMBCredentials? {
        let user = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = secret?.password ?? ""
        if user.isEmpty && pass.isEmpty {
            return nil
        }
        return SMBCredentials(username: user, password: pass, domain: config.domain)
    }

    private func getOrCreateSMBVFS() throws -> SMBVFS {
        if let existing = smbVFS { return existing }
        let endpoint = try config.resolvedSMBEndpoint()
        let vfs = SMBVFS(endpoint: endpoint, credentials: makeSMBCredentials())
        self.smbVFS = vfs
        return vfs
    }

    private func getOrCreateWebDAVVFS() throws -> WebDAVVFS {
        if let existing = webdavVFS { return existing }
        let url = try config.resolvedBaseURL()
        let vfs = WebDAVVFS(
            baseURL: url,
            rootPath: config.rootPath,
            username: config.username.isEmpty ? nil : config.username,
            password: secret?.password,
            bearerToken: secret?.apiToken,
            customHeaders: secret?.customHeaders ?? [:],
            session: session
        )
        self.webdavVFS = vfs
        return vfs
    }

    private func getOrCreateHTTPVFS() throws -> HTTPMediaVFS {
        if let existing = httpVFS { return existing }
        let url = try config.resolvedBaseURL()
        let vfs = HTTPMediaVFS(
            baseURL: url,
            rootPath: config.rootPath,
            username: config.username.isEmpty ? nil : config.username,
            password: secret?.password,
            bearerToken: secret?.apiToken,
            customHeaders: secret?.customHeaders ?? [:],
            session: session
        )
        self.httpVFS = vfs
        return vfs
    }

    private func getOrCreateEmbyVFS() throws -> EmbyJellyfinVFS {
        if let existing = embyVFS { return existing }
        let url = try config.resolvedBaseURL()
        let vfs = EmbyJellyfinVFS(
            kind: config.protocolKind,
            baseURL: url,
            username: config.username.isEmpty ? nil : config.username,
            password: secret?.password,
            apiToken: secret?.apiToken,
            userId: config.remoteUserId,
            customHeaders: secret?.customHeaders ?? [:],
            session: session
        )
        self.embyVFS = vfs
        return vfs
    }

    private func getOrCreatePlexVFS() throws -> PlexVFS {
        if let existing = plexVFS { return existing }
        let url = try config.resolvedBaseURL()
        let vfs = PlexVFS(
            baseURL: url,
            token: secret?.apiToken ?? secret?.password ?? "",
            userId: config.remoteUserId,
            customHeaders: secret?.customHeaders ?? [:],
            session: session
        )
        self.plexVFS = vfs
        return vfs
    }
}

private actor SessionReleasingFileHandle: VFSFileHandle {
    nonisolated let length: UInt64
    nonisolated let contentType: String
    private let underlying: any VFSFileHandle
    private var onClose: (@Sendable () async -> Void)?

    init(underlying: any VFSFileHandle, onClose: @escaping @Sendable () async -> Void) {
        self.length = underlying.length
        self.contentType = underlying.contentType
        self.underlying = underlying
        self.onClose = onClose
    }

    func read(at offset: UInt64, length: Int) async throws -> Data {
        try await underlying.read(at: offset, length: length)
    }

    func cancel() async {
        await underlying.cancel()
    }

    func close() async {
        await underlying.close()
        if let release = onClose {
            onClose = nil
            await release()
        }
    }
}
