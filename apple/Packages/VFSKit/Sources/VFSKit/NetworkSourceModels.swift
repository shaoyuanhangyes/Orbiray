import Foundation
import Security

/// 网络媒体源配置（仅保存非敏感元数据；密码、API Token、敏感请求头必须存于系统 Keychain）。
public struct NetworkMediaSourceConfig: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var protocolKind: VFSProtocolKind
    public var host: String
    public var port: Int?
    public var useHTTPS: Bool
    /// SMB 共享名（如 `media`）；其他协议可留空。
    public var shareName: String
    /// 源内根路径（如 `/movies`、`live/stream.m3u8` 或留空）。
    public var rootPath: String
    /// 非敏感用户名（用于界面回显和认证用户名字段）。
    public var username: String
    /// SMB 可选域 / 工作组。
    public var domain: String?
    /// SMB 可选协议方言版本与加密/签名选项（缺省为自动协商、不强制加密签名，兼容旧配置）。
    public var smbDialectVersion: SMBDialectVersion?
    public var smbRequireEncryption: Bool?
    public var smbRequireSigning: Bool?
    /// Emby / Jellyfin 可选 User ID（留空时可通过用户名密码登录自动获取）。
    public var remoteUserId: String?
    /// 是否已同步到 Orbiray 后端 `/sources`。
    public var isSyncedWithBackend: Bool
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        protocolKind: VFSProtocolKind,
        host: String,
        port: Int? = nil,
        useHTTPS: Bool = false,
        shareName: String = "",
        rootPath: String = "",
        username: String = "",
        domain: String? = nil,
        smbDialectVersion: SMBDialectVersion? = nil,
        smbRequireEncryption: Bool? = nil,
        smbRequireSigning: Bool? = nil,
        remoteUserId: String? = nil,
        isSyncedWithBackend: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.protocolKind = protocolKind
        self.host = host
        self.port = port
        self.useHTTPS = useHTTPS
        self.shareName = shareName
        self.rootPath = rootPath
        self.username = username
        self.domain = domain
        self.smbDialectVersion = smbDialectVersion
        self.smbRequireEncryption = smbRequireEncryption
        self.smbRequireSigning = smbRequireSigning
        self.remoteUserId = remoteUserId
        self.isSyncedWithBackend = isSyncedWithBackend
        self.createdAt = createdAt
    }

    public static func defaultPort(for kind: VFSProtocolKind, useHTTPS: Bool) -> Int? {
        switch kind {
        case .local: return nil
        case .smb: return 445
        case .webdav, .http: return useHTTPS ? 443 : 80
        case .emby, .jellyfin: return useHTTPS ? 8920 : 8096
        case .plex: return 32400
        }
    }

    /// 构造规范化的 HTTP(S) 基础地址（自动兼容用户在 host 中直接粘贴完整 URL 的情况）。
    public func resolvedBaseURL() throws -> URL {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw VFSError.invalidPath("Host cannot be empty")
        }

        if trimmedHost.lowercased().hasPrefix("http://") || trimmedHost.lowercased().hasPrefix("https://") {
            guard var comps = URLComponents(string: trimmedHost) else {
                throw VFSError.invalidPath("Invalid URL: \(trimmedHost)")
            }
            if let explicitPort = port, comps.port == nil {
                comps.port = explicitPort
            }
            guard let url = comps.url else {
                throw VFSError.invalidPath("Invalid URL components: \(trimmedHost)")
            }
            return url
        }

        var comps = URLComponents()
        comps.scheme = useHTTPS ? "https" : "http"
        comps.host = trimmedHost
        if let port, port > 0 {
            comps.port = port
        }
        guard let url = comps.url else {
            throw VFSError.invalidPath("Invalid host/port: \(trimmedHost)")
        }
        return url
    }

    /// 返回 SMB 端点配置（当 `protocolKind == .smb`）。
    public func resolvedSMBEndpoint() throws -> SMBEndpoint {
        let cleanedHost = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "smb://", with: "", options: [.caseInsensitive, .anchored])
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanedHost.isEmpty else {
            throw VFSError.invalidPath("SMB host cannot be empty")
        }

        let explicitShare = shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let normalizedRoot = rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        let resolvedShare: String
        let resolvedSubpath: String
        if !explicitShare.isEmpty {
            resolvedShare = explicitShare
            resolvedSubpath = normalizedRoot
        } else {
            let parts = normalizedRoot.split(separator: "/", maxSplits: 1).map(String.init)
            guard let first = parts.first, !first.isEmpty else {
                throw VFSError.invalidPath("SMB share name cannot be empty")
            }
            resolvedShare = first
            resolvedSubpath = parts.count > 1 ? parts[1] : ""
        }

        return SMBEndpoint(
            host: cleanedHost,
            port: port ?? 445,
            share: resolvedShare,
            rootPath: resolvedSubpath,
            dialectVersion: smbDialectVersion ?? .auto,
            requireEncryption: smbRequireEncryption ?? false,
            requireSigning: smbRequireSigning ?? false
        )
    }

    /// 供 UI 展示的安全地址摘要（绝不含密码或 Token）。
    public var displayAddress: String {
        switch protocolKind {
        case .local:
            return rootPath
        case .smb:
            let p = (port != nil && port != 445) ? ":\(port!)" : ""
            let sharePart = shareName.isEmpty ? "" : "/\(shareName)"
            let pathPart = rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let suffix = pathPart.isEmpty ? "" : "/\(pathPart)"
            return "smb://\(host)\(p)\(sharePart)\(suffix)"
        case .webdav, .http, .emby, .jellyfin, .plex:
            if let base = try? resolvedBaseURL() {
                let pathPart = rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if pathPart.isEmpty {
                    return base.absoluteString
                }
                return base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/\(pathPart)"
            }
            return host
        }
    }
}

/// 仅保存在本机 Keychain（或 DEBUG 隔离凭据文件）中的敏感信息，严禁写入普通配置或上传后端。
public struct NetworkSourceSecret: Codable, Equatable, Sendable {
    public var password: String?
    public var apiToken: String?
    public var customHeaders: [String: String]

    public init(
        password: String? = nil,
        apiToken: String? = nil,
        customHeaders: [String: String] = [:]
    ) {
        self.password = password?.isEmpty == true ? nil : password
        self.apiToken = apiToken?.isEmpty == true ? nil : apiToken
        self.customHeaders = customHeaders
    }

    public var isEmpty: Bool {
        (password == nil || password?.isEmpty == true)
            && (apiToken == nil || apiToken?.isEmpty == true)
            && customHeaders.isEmpty
    }
}

public protocol NetworkSourceCredentialStoreProtocol: Sendable {
    func saveSecret(_ secret: NetworkSourceSecret, for sourceId: String) throws
    func loadSecret(for sourceId: String) throws -> NetworkSourceSecret?
    func deleteSecret(for sourceId: String) throws
}

/// Apple Keychain 网络媒体源凭据存储（按 `sourceId` 隔离）。
public final class KeychainNetworkSourceCredentialStore: NetworkSourceCredentialStoreProtocol, @unchecked Sendable {
    private let service: String

    public init(service: String = "com.orbiray.network-source-credentials") {
        self.service = service
    }

    public func saveSecret(_ secret: NetworkSourceSecret, for sourceId: String) throws {
        if secret.isEmpty {
            try deleteSecret(for: sourceId)
            return
        }
        let data = try JSONEncoder().encode(secret)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw VFSError.permissionDenied("Keychain save failed (OSStatus \(addStatus))")
            }
        } else if status != errSecSuccess {
            throw VFSError.permissionDenied("Keychain update failed (OSStatus \(status))")
        }
    }

    /// Checking a badge must not read the stored password or API token.
    public func containsSecret(for sourceId: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var attributes: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &attributes) == errSecSuccess
    }

    public func loadSecret(for sourceId: String) throws -> NetworkSourceSecret? {
        try readSecret(for: sourceId, interactive: true)
    }

    public func silentSecret(for sourceId: String) throws -> NetworkSourceSecret? {
        try readSecret(for: sourceId, interactive: false)
    }

    #if os(macOS)
    private static let readLock = NSLock()
    #endif

    private func readSecret(for sourceId: String, interactive: Bool) throws -> NetworkSourceSecret? {
        #if os(macOS)
        // Legacy login-keychain ACL dialogs are independent of LocalAuthentication.
        // Scope suppression to this synchronous read and restore the previous state.
        Self.readLock.lock()
        defer { Self.readLock.unlock() }
        var previous: DarwinBoolean = false
        if !interactive {
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
                throw VFSError.permissionDenied("钥匙串暂不可用")
            }
        }
        defer { if !interactive { SecKeychainSetUserInteractionAllowed(previous.boolValue) } }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw VFSError.permissionDenied("Keychain load failed (OSStatus \(status))")
        }
        return try JSONDecoder().decode(NetworkSourceSecret.self, from: data)
    }

    public func deleteSecret(for sourceId: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VFSError.permissionDenied("Keychain delete failed (OSStatus \(status))")
        }
    }
}

/// 隔离目录凭据存储（仅用于 DEBUG 自动化验收与单元测试，不污染系统 Keychain）。
public final class FileNetworkSourceCredentialStore: NetworkSourceCredentialStoreProtocol, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func saveSecret(_ secret: NetworkSourceSecret, for sourceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = loadMapUnlocked()
        if secret.isEmpty {
            map.removeValue(forKey: sourceId)
        } else {
            map[sourceId] = secret
        }
        try saveMapUnlocked(map)
    }

    public func loadSecret(for sourceId: String) throws -> NetworkSourceSecret? {
        lock.lock()
        defer { lock.unlock() }
        return loadMapUnlocked()[sourceId]
    }

    public func deleteSecret(for sourceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = loadMapUnlocked()
        map.removeValue(forKey: sourceId)
        try saveMapUnlocked(map)
    }

    private func loadMapUnlocked() -> [String: NetworkSourceSecret] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: NetworkSourceSecret].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveMapUnlocked(_ map: [String: NetworkSourceSecret]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(map)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

/// 本地网络媒体源配置表持久化（不含密码/Token，离线未登录也可独立管理与点播）。
/// 全平台统一读写 `storageURL`，由上层有界镜像在 tvOS 缓存回收或文件损坏时恢复，避免与标准 UserDefaults 域产生双轨冲突。
public actor LocalNetworkSourceStore {
    public static let legacyTVOSDefaultsKey = "Orbiray.networkSources"

    private let storageURL: URL?
    private var configs: [NetworkMediaSourceConfig] = []

    public init(storageURL: URL?) {
        self.storageURL = storageURL
        if let storageURL,
           let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode([NetworkMediaSourceConfig].self, from: data) {
            self.configs = decoded
        }
    }

    public func all() -> [NetworkMediaSourceConfig] {
        configs.sorted { $0.createdAt < $1.createdAt }
    }

    public func source(id: String) -> NetworkMediaSourceConfig? {
        configs.first { $0.id == id }
    }

    public func upsert(_ config: NetworkMediaSourceConfig) throws {
        if let idx = configs.firstIndex(where: { $0.id == config.id }) {
            configs[idx] = config
        } else {
            configs.append(config)
        }
        try persist()
    }

    public func delete(id: String) throws {
        configs.removeAll { $0.id == id }
        try persist()
    }

    private func persist() throws {
        guard let storageURL else { return }
        let dir = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(configs)
        try data.write(to: storageURL, options: .atomic)
    }
}

/// 远程媒体源点播目标：直连 HTTP(S)/HLS（带请求头）或经本机回环代理（如 SMB2/3）并在关窗时释放资源。
public enum RemotePlaybackTarget: Sendable {
    case directURL(
        url: URL,
        headers: [String: String],
        title: String,
        hintsExtension: String?,
        onRelease: (@Sendable () async -> Void)?
    )
    case proxiedFile(
        handle: any VFSFileHandle,
        filename: String,
        title: String,
        hintsExtension: String?,
        onRelease: @Sendable () async -> Void
    )
}
