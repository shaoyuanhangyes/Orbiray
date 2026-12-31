import Foundation

/// SMB2/SMB3 协议方言版本偏好（对应 `libsmb2` `enum smb2_negotiate_version`）。
/// 注：`libsmb2` 仅支持 SMB2/SMB3；较老 NAS 建议选择「SMB 2.0.2 兼容」。
public enum SMBDialectVersion: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case auto
    case smb2
    case smb3
    case smb2_02
    case smb2_10
    case smb3_00
    case smb3_02
    case smb3_11

    public var id: String { rawValue }

    public var libsmb2Value: UInt32 {
        switch self {
        case .auto: return 0
        case .smb2: return 2
        case .smb3: return 3
        case .smb2_02: return 0x0202
        case .smb2_10: return 0x0210
        case .smb3_00: return 0x0300
        case .smb3_02: return 0x0302
        case .smb3_11: return 0x0311
        }
    }

    public var displayName: String {
        switch self {
        case .auto: return "自动协商 (SMB2/3)"
        case .smb2: return "仅 SMB 2.x"
        case .smb3: return "仅 SMB 3.x"
        case .smb2_02: return "SMB 2.0.2（老 NAS 兼容）"
        case .smb2_10: return "SMB 2.1"
        case .smb3_00: return "SMB 3.0"
        case .smb3_02: return "SMB 3.0.2"
        case .smb3_11: return "SMB 3.1.1"
        }
    }
}

/// SMB 端点配置（不含密码；凭据应仅保存在系统 Keychain）。
public struct SMBEndpoint: Equatable, Hashable, Sendable, Codable {
    public let host: String
    public let port: Int
    public let share: String
    public let rootPath: String
    public let dialectVersion: SMBDialectVersion
    public let requireEncryption: Bool
    public let requireSigning: Bool

    public init(
        host: String,
        port: Int = 445,
        share: String,
        rootPath: String = "",
        dialectVersion: SMBDialectVersion = .auto,
        requireEncryption: Bool = false,
        requireSigning: Bool = false
    ) {
        self.host = host
        self.port = port
        self.share = share
        self.rootPath = rootPath
        self.dialectVersion = dialectVersion
        self.requireEncryption = requireEncryption
        self.requireSigning = requireSigning
    }

    private enum CodingKeys: String, CodingKey {
        case host, port, share, rootPath, dialectVersion, requireEncryption, requireSigning
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 445
        share = try c.decode(String.self, forKey: .share)
        rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath) ?? ""
        dialectVersion = try c.decodeIfPresent(SMBDialectVersion.self, forKey: .dialectVersion) ?? .auto
        requireEncryption = try c.decodeIfPresent(Bool.self, forKey: .requireEncryption) ?? false
        requireSigning = try c.decodeIfPresent(Bool.self, forKey: .requireSigning) ?? false
    }
}

/// 仅存于本机 Keychain / 内存中的 SMB 凭据，严禁上传至后端 `/sources`。
public struct SMBCredentials: Equatable, Sendable {
    public let username: String
    public let password: String
    public let domain: String?

    public init(username: String, password: String, domain: String? = nil) {
        self.username = username
        self.password = password
        self.domain = domain
    }
}

public struct SMBRemoteFileHandleID: Hashable, Sendable {
    public let rawValue: UInt64
    public init(_ rawValue: UInt64) { self.rawValue = rawValue }
}

/// LGPL-2.1 `libsmb2` 动态库桥接边界协议。
/// 经 `verify_lgpl_xcframework.sh` 验证动态 `.xcframework` 后，注入真实 C ABI 客户端实现。
public protocol LibSMB2ClientProtocol: Sendable {
    func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws
    func listDirectory(smbPath: String) async throws -> [VFSEntry]
    func stat(smbPath: String) async throws -> VFSEntry
    func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64)
    func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data
    func cancelInFlight(handle: SMBRemoteFileHandleID) async
    func close(handle: SMBRemoteFileHandleID) async
    func disconnect() async
    func deleteFile(smbPath: String) async throws
    func rename(from oldPath: String, to newPath: String) async throws
}

public extension LibSMB2ClientProtocol {
    func deleteFile(smbPath: String) async throws {
        throw VFSError.unsupported("SMB delete not supported by this client")
    }

    func rename(from oldPath: String, to newPath: String) async throws {
        throw VFSError.unsupported("SMB rename not supported by this client")
    }
}

/// 未链接动态 `libsmb2.xcframework` 时的明确占位实现。
public final class UnlinkedLibSMB2Client: LibSMB2ClientProtocol {
    public init() {}

    private var reason: String {
        "LGPL-2.1 dynamic libsmb2.xcframework is not linked yet. Build/verify dynamic libsmb2 with apple/Scripts/verify_lgpl_xcframework.sh first."
    }

    public func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws {
        throw VFSError.unsupported(reason)
    }

    public func listDirectory(smbPath: String) async throws -> [VFSEntry] {
        throw VFSError.unsupported(reason)
    }

    public func stat(smbPath: String) async throws -> VFSEntry {
        throw VFSError.unsupported(reason)
    }

    public func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64) {
        throw VFSError.unsupported(reason)
    }

    public func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data {
        throw VFSError.unsupported(reason)
    }

    public func cancelInFlight(handle: SMBRemoteFileHandleID) async {}
    public func close(handle: SMBRemoteFileHandleID) async {}
    public func disconnect() async {}
}

public actor SMBFileHandle: VFSFileHandle {
    public let length: UInt64
    public let contentType: String

    private let client: any LibSMB2ClientProtocol
    private let remoteHandle: SMBRemoteFileHandleID
    private var isClosed = false
    private var cancelEpoch: UInt64 = 0

    public init(
        client: any LibSMB2ClientProtocol,
        remoteHandle: SMBRemoteFileHandleID,
        length: UInt64,
        contentType: String
    ) {
        self.client = client
        self.remoteHandle = remoteHandle
        self.length = length
        self.contentType = contentType
    }

    public func read(at offset: UInt64, length readLength: Int) async throws -> Data {
        guard !isClosed else { throw VFSError.closed }
        if Task.isCancelled {
            throw VFSError.cancelled
        }
        guard readLength > 0, offset < self.length else { return Data() }

        let epoch = cancelEpoch
        let clamped = Int(min(UInt64(readLength), self.length - offset))
        let data = try await client.pread(handle: remoteHandle, offset: offset, length: clamped)
        if isClosed {
            throw VFSError.closed
        }
        if cancelEpoch != epoch || Task.isCancelled {
            throw VFSError.cancelled
        }
        return data
    }

    public func cancel() async {
        cancelEpoch &+= 1
        await client.cancelInFlight(handle: remoteHandle)
    }

    public func close() async {
        if !isClosed {
            isClosed = true
            await client.close(handle: remoteHandle)
        }
    }
}

public actor SMBVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind = .smb
    public let endpoint: SMBEndpoint
    private let credentials: SMBCredentials?
    private let client: any LibSMB2ClientProtocol
    private var isConnected = false
    private var connectionRevision: UInt64 = 0

    public init(
        endpoint: SMBEndpoint,
        credentials: SMBCredentials? = nil,
        client: (any LibSMB2ClientProtocol)? = nil
    ) {
        self.endpoint = endpoint
        self.credentials = credentials
        if let client {
            self.client = client
        } else {
            let dynamic = DynamicLibSMB2Client()
            self.client = dynamic.isDynamicLibraryAvailable ? dynamic : UnlinkedLibSMB2Client()
        }
    }

    public func ensureConnected() async throws {
        guard !isConnected else { return }
        let revision = connectionRevision
        // macOS may return EHOSTUNREACH while the local network prompt is open.
        // libsmb2 wraps the socket errno inside a generic -EIO message.
        let delays = [250, 500, 1000, 2000, 3000, 4000, 5000]
        var attempt = 0
        while !isConnected {
            try Task.checkCancellation()
            guard revision == connectionRevision else { throw CancellationError() }
            do {
                try await client.connect(endpoint: endpoint, credentials: credentials)
                guard revision == connectionRevision else {
                    await client.disconnect()
                    throw CancellationError()
                }
                isConnected = true
            } catch VFSError.connectionFailed(let reason) {
                let transient = reason.contains("No route to host") ||
                    reason.contains("Network is unreachable") || reason.contains("Network is down")
                guard transient, attempt < delays.count else { throw VFSError.connectionFailed(reason) }
                try await Task.sleep(for: .milliseconds(delays[attempt]))
                attempt += 1
            }
        }
    }

    public func disconnect() async {
        connectionRevision &+= 1
        if isConnected {
            isConnected = false
            await client.disconnect()
        }
    }

    public func resolveSMBPath(for relativePath: String) throws -> String {
        let normalizedRoot = try VFSPathNormalizer.normalize(endpoint.rootPath)
        let normalizedRel = try VFSPathNormalizer.normalize(relativePath)
        switch (normalizedRoot.isEmpty, normalizedRel.isEmpty) {
        case (true, true): return ""
        case (false, true): return normalizedRoot
        case (true, false): return normalizedRel
        case (false, false): return "\(normalizedRoot)/\(normalizedRel)"
        }
    }

    private func withReconnectRetry<T>(_ operation: () async throws -> T) async throws -> T {
        try await ensureConnected()
        do {
            return try await operation()
        } catch VFSError.connectionFailed {
            isConnected = false
            await client.disconnect()
            try await ensureConnected()
            return try await operation()
        }
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        let normalizedRoot = try VFSPathNormalizer.normalize(endpoint.rootPath)
        let path = try resolveSMBPath(for: relativePath)
        let entries = try await withReconnectRetry {
            try await self.client.listDirectory(smbPath: path)
        }
        return entries.map { rewriteEntryRelativePath($0, normalizedRoot: normalizedRoot) }
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        let normalizedRoot = try VFSPathNormalizer.normalize(endpoint.rootPath)
        let path = try resolveSMBPath(for: relativePath)
        let entry = try await withReconnectRetry {
            try await self.client.stat(smbPath: path)
        }
        return rewriteEntryRelativePath(entry, normalizedRoot: normalizedRoot)
    }

    private func rewriteEntryRelativePath(_ entry: VFSEntry, normalizedRoot: String) -> VFSEntry {
        let stripped = stripRootPrefix(from: entry.relativePath, normalizedRoot: normalizedRoot)
        guard stripped != entry.relativePath else { return entry }
        return VFSEntry(
            name: entry.name,
            relativePath: stripped,
            isDirectory: entry.isDirectory,
            size: entry.size,
            modifiedAt: entry.modifiedAt,
            contentType: entry.contentType
        )
    }

    private func stripRootPrefix(from smbPath: String, normalizedRoot: String) -> String {
        let trimmed = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedRoot.isEmpty else { return trimmed }
        if trimmed == normalizedRoot {
            return ""
        }
        let prefix = normalizedRoot + "/"
        if trimmed.hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count))
        }
        return trimmed
    }

    public func openFile(at relativePath: String) async throws -> any VFSFileHandle {
        let path = try resolveSMBPath(for: relativePath)
        return try await withReconnectRetry {
            let entry = try await self.client.stat(smbPath: path)
            guard !entry.isDirectory else {
                throw VFSError.invalidPath("Cannot open SMB directory as file: \(relativePath)")
            }
            let opened = try await self.client.openReadOnly(smbPath: path)
            return SMBFileHandle(
                client: self.client,
                remoteHandle: opened.handle,
                length: opened.size,
                contentType: entry.contentType
            )
        }
    }

    public func deleteFile(at relativePath: String) async throws {
        let path = try resolveSMBPath(for: relativePath)
        guard !path.isEmpty else {
            throw VFSError.invalidPath("Cannot delete SMB root path")
        }
        try await withReconnectRetry {
            try await self.client.deleteFile(smbPath: path)
        }
    }

    public func renameItem(at relativePath: String, to newName: String) async throws -> String {
        let cleanedNewName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedNewName.isEmpty,
              !cleanedNewName.contains("/"),
              !cleanedNewName.contains("\\"),
              cleanedNewName != ".", cleanedNewName != ".." else {
            throw VFSError.invalidPath("Invalid destination filename: \(newName)")
        }
        let normalizedRel = try VFSPathNormalizer.normalize(relativePath)
        let parentRel = (normalizedRel as NSString).deletingLastPathComponent
        let newRel = (parentRel.isEmpty || parentRel == ".") ? cleanedNewName : "\(parentRel)/\(cleanedNewName)"
        let oldSMB = try resolveSMBPath(for: normalizedRel)
        let newSMB = try resolveSMBPath(for: newRel)
        try await withReconnectRetry {
            try await self.client.rename(from: oldSMB, to: newSMB)
        }
        return newRel
    }
}
