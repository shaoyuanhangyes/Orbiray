import Foundation

/// SMB 端点配置（不含密码；凭据应仅保存在系统 Keychain）。
public struct SMBEndpoint: Equatable, Hashable, Sendable, Codable {
    public let host: String
    public let port: Int
    public let share: String
    public let rootPath: String

    public init(host: String, port: Int = 445, share: String, rootPath: String = "") {
        self.host = host
        self.port = port
        self.share = share
        self.rootPath = rootPath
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

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        try await ensureConnected()
        let normalizedRoot = try VFSPathNormalizer.normalize(endpoint.rootPath)
        let path = try resolveSMBPath(for: relativePath)
        let entries = try await client.listDirectory(smbPath: path)
        return entries.map { rewriteEntryRelativePath($0, normalizedRoot: normalizedRoot) }
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        try await ensureConnected()
        let normalizedRoot = try VFSPathNormalizer.normalize(endpoint.rootPath)
        let path = try resolveSMBPath(for: relativePath)
        let entry = try await client.stat(smbPath: path)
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
        try await ensureConnected()
        let path = try resolveSMBPath(for: relativePath)
        let entry = try await client.stat(smbPath: path)
        guard !entry.isDirectory else {
            throw VFSError.invalidPath("Cannot open SMB directory as file: \(relativePath)")
        }
        let opened = try await client.openReadOnly(smbPath: path)
        return SMBFileHandle(
            client: client,
            remoteHandle: opened.handle,
            length: opened.size,
            contentType: entry.contentType
        )
    }
}
