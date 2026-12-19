import Foundation

// MARK: - Emby / Jellyfin VFS Adapter

/// Emby / Jellyfin 媒体服务器只读适配器：
/// - 支持 API Token（`X-Emby-Token`）或用户名密码登录（`POST /Users/AuthenticateByName`）
/// - 浏览媒体库视图与分级目录，并生成带认证头的直连播放流地址
public actor EmbyJellyfinVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind

    public let baseURL: URL
    private let username: String?
    private let password: String?
    private var accessToken: String?
    private var resolvedUserId: String?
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
        self.resolvedUserId = userId?.isEmpty == true ? nil : userId
        self.customHeaders = customHeaders
        self.session = session
    }

    public func ensureAuthenticated() async throws {
        if let token = accessToken, !token.isEmpty {
            if resolvedUserId == nil {
                resolvedUserId = try? await fetchFirstUserId(token: token)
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
        self.accessToken = decoded.accessToken
        if let uid = decoded.user?.id, !uid.isEmpty {
            self.resolvedUserId = uid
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
                URLQueryItem(name: "Fields", value: "MediaSources,Path,Container"),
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
                let mediaSources: [MediaSource]?

                enum CodingKeys: String, CodingKey {
                    case id = "Id"
                    case name = "Name"
                    case isFolder = "IsFolder"
                    case type = "Type"
                    case container = "Container"
                    case mediaSources = "MediaSources"
                }
            }
            let items: [Item]
            enum CodingKeys: String, CodingKey { case items = "Items" }
        }

        let decoded = try JSONDecoder().decode(ItemsEnvelope.self, from: data)
        return decoded.items.map { item in
            let folderTypes: Set<String> = ["CollectionFolder", "Folder", "Series", "Season", "BoxSet", "UserView"]
            let isDir = item.isFolder ?? folderTypes.contains(item.type ?? "")
            if isDir {
                return VFSEntry(
                    name: item.name,
                    relativePath: "folder:\(item.id)",
                    isDirectory: true,
                    size: 0,
                    contentType: "inode/directory"
                )
            }
            let container = (item.container ?? item.mediaSources?.first?.container ?? "mp4")
                .split(separator: ",").first.map(String.init)?.lowercased() ?? "mp4"
            let size = item.mediaSources?.first?.size ?? 0
            let mime = VFSMimeType.forFilename("media.\(container)")
            return VFSEntry(
                name: item.name,
                relativePath: "item:\(item.id)|\(container)",
                isDirectory: false,
                size: size,
                contentType: mime == "application/octet-stream" ? "video/\(container)" : mime
            )
        }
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
        let size = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0
        return WebDAVFileHandle(url: url, length: size, contentType: "video/mp4", headers: headers, session: session)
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

    private func fetchFirstUserId(token: String) async throws -> String? {
        let url = baseURL.appendingPathComponent("Users")
        let data = try await sendGET(url: url, token: token)
        struct MinimalUser: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "Id" }
        }
        return try JSONDecoder().decode([MinimalUser].self, from: data).first?.id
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
        let parts = body.split(separator: "|", maxSplits: 1).map(String.init)
        let itemId = parts[0]
        let container = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "mp4"
        return (itemId, container)
    }
}

// MARK: - Plex VFS Adapter

/// Plex 媒体服务器只读适配器：基于 `X-Plex-Token` 与 JSON API 浏览媒体库分区、剧集并直连媒体分片流。
public actor PlexVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind = .plex

    public let baseURL: URL
    private let token: String
    private let customHeaders: [String: String]
    private let session: URLSession

    public init(
        baseURL: URL,
        token: String,
        customHeaders: [String: String] = [:],
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.baseURL = baseURL
        self.token = token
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
                    let media: [Media]?
                    enum CodingKeys: String, CodingKey {
                        case ratingKey, title, type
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
            if let part = item.media?.first?.part?.first {
                let container = (part.container ?? item.media?.first?.container ?? "mp4").lowercased()
                let mime = VFSMimeType.forFilename("media.\(container)")
                return VFSEntry(
                    name: item.title,
                    relativePath: "part:\(part.key)|\(container)",
                    isDirectory: false,
                    size: part.size ?? 0,
                    contentType: mime == "application/octet-stream" ? "video/\(container)" : mime
                )
            }
            return VFSEntry(
                name: item.title,
                relativePath: "children:\(item.ratingKey)",
                isDirectory: true,
                size: 0,
                contentType: "inode/directory"
            )
        }
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        let (_, container) = try parsePartDescriptor(relativePath)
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
        let size = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0
        return WebDAVFileHandle(url: url, length: size, contentType: "video/mp4", headers: headers, session: session)
    }

    public func directPlaybackTarget(for entry: VFSEntry) throws -> RemotePlaybackTarget {
        guard !token.isEmpty else {
            throw VFSError.permissionDenied("Plex 需要配置 X-Plex-Token")
        }
        let (partKey, container) = try parsePartDescriptor(entry.relativePath)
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

    private func parsePartDescriptor(_ relativePath: String) throws -> (String, String) {
        guard relativePath.hasPrefix("part:") else {
            throw VFSError.invalidPath("Invalid Plex part path: \(relativePath)")
        }
        let body = String(relativePath.dropFirst("part:".count))
        let parts = body.split(separator: "|", maxSplits: 1).map(String.init)
        let key = parts[0]
        let container = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "mp4"
        return (key, container)
    }
}

// MARK: - Unified Network Source Session

/// 统一网络媒体源连接会话：屏蔽 SMB / WebDAV / HTTP(HLS) / Emby / Jellyfin / Plex 差异，
/// 提供统一的目录浏览、点播目标解析与会话断开释放。
public actor NetworkSourceSession {
    public let config: NetworkMediaSourceConfig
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
            let parts = relativePath.split(separator: "|", maxSplits: 1).map(String.init)
            let ext = parts.count > 1 ? parts[1] : "mp4"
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
            let handle = try await playbackVFS.openFile(at: entry.relativePath)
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
            return try await vfs.directPlaybackTarget(for: entry)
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
            customHeaders: secret?.customHeaders ?? [:],
            session: session
        )
        self.plexVFS = vfs
        return vfs
    }
}
