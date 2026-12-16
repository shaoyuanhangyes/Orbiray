import Foundation
import Security
#if os(macOS)
import LocalAuthentication
#endif

public struct StoredAuthSession: Codable, Equatable, Sendable {
    public let userId: String
    public let username: String
    public let refreshToken: String
    public let serverBaseURL: String?

    public init(userId: String, username: String, refreshToken: String, serverBaseURL: String? = nil) {
        self.userId = userId
        self.username = username
        self.refreshToken = refreshToken
        self.serverBaseURL = serverBaseURL
    }
}

public protocol AuthTokenStoreProtocol: Sendable {
    func load() throws -> StoredAuthSession?
    func save(_ session: StoredAuthSession) throws
    func clear() throws
}

public enum AuthTokenStoreError: Error, LocalizedError, Equatable {
    case keychainFailure(OSStatus)
    case encodingFailure

    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let status):
            return "Keychain operation failed (OSStatus \(status))"
        case .encodingFailure:
            return "Failed to encode or decode stored auth session"
        }
    }
}

/// 生产默认：使用系统 Keychain 保存刷新令牌（严禁明文落盘 UserDefaults）。
public final class KeychainAuthTokenStore: AuthTokenStoreProtocol, @unchecked Sendable {
    private let service: String
    private let account: String

    public init(service: String = "com.orbiray.player.auth", account: String = "refresh-session") {
        self.service = service
        self.account = account
    }

    public func load() throws -> StoredAuthSession? {
        try read(interactive: true)
    }

    #if os(macOS)
    /// The macOS login keychain uses legacy ACLs. Scope the interaction flag to
    /// this synchronous read and restore the prior setting before any await.
    @MainActor public func loadSilently() throws -> StoredAuthSession? {
        var allowed: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
            throw AuthTokenStoreError.keychainFailure(errSecInteractionNotAllowed)
        }
        defer { SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
        return try read(interactive: false)
    }
    #endif

    private func read(interactive: Bool) throws -> StoredAuthSession? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        #if os(macOS)
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        #endif
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw AuthTokenStoreError.keychainFailure(status)
        }
        guard let decoded = try? JSONDecoder().decode(StoredAuthSession.self, from: data) else {
            throw AuthTokenStoreError.encodingFailure
        }
        return decoded
    }

    public func save(_ session: StoredAuthSession) throws {
        guard let data = try? JSONEncoder().encode(session) else {
            throw AuthTokenStoreError.encodingFailure
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let updateAttrs: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw AuthTokenStoreError.keychainFailure(updateStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw AuthTokenStoreError.keychainFailure(addStatus)
        }
    }

    public func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AuthTokenStoreError.keychainFailure(status)
        }
    }
}

/// 仅用于 DEBUG 隔离自动化验收与单元测试的隔离文件令牌存储（0600 权限，不污染系统 Keychain）。
public final class FileAuthTokenStore: AuthTokenStoreProtocol, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() throws -> StoredAuthSession? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(StoredAuthSession.self, from: data)
    }

    public func save(_ session: StoredAuthSession) throws {
        lock.lock()
        defer { lock.unlock() }
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(session)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}
