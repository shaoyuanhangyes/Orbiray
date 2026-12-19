import Foundation

/// 本机媒体源目录绑定记录：严格按 (userId, sourceId) 绑定本设备的真实目录，
/// 严禁把服务端同步的 `root_path` 当成本机文件系统路径直接打开。
public struct SourceDirectoryBinding: Codable, Equatable, Sendable {
    public let userId: String
    public let sourceId: String
    public let displayPath: String
    public let bookmarkData: Data?
    public let updatedAt: Int64

    public init(
        userId: String,
        sourceId: String,
        displayPath: String,
        bookmarkData: Data? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.userId = userId
        self.sourceId = sourceId
        self.displayPath = displayPath
        self.bookmarkData = bookmarkData
        self.updatedAt = updatedAt
    }
}

public enum SourceDirectoryResolution: Equatable, Sendable {
    case resolved(url: URL, isSecurityScoped: Bool)
    case unbound
    case missingOnDisk(lastKnownPath: String)
}

public actor SourceDirectoryBindingStore {
    private let storageURL: URL?
    private var bindings: [String: SourceDirectoryBinding] = [:]

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if let storageURL,
           let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode([String: SourceDirectoryBinding].self, from: data) {
            self.bindings = decoded
        }
    }

    private static func key(userId: String, sourceId: String) -> String {
        "\(userId)::\(sourceId)"
    }

    public func bind(url: URL, userId: String, sourceId: String) throws -> SourceDirectoryBinding {
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue else {
            throw VFSError.notFound("Selected path is not an existing directory: \(standardized.path)")
        }

        var bookmark: Data? = nil
        #if os(macOS)
        bookmark = try? standardized.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        bookmark = try? standardized.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif

        let record = SourceDirectoryBinding(
            userId: userId,
            sourceId: sourceId,
            displayPath: standardized.path,
            bookmarkData: bookmark
        )
        bindings[Self.key(userId: userId, sourceId: sourceId)] = record
        persist()
        return record
    }

    public func unbind(userId: String, sourceId: String) {
        bindings.removeValue(forKey: Self.key(userId: userId, sourceId: sourceId))
        persist()
    }

    public func binding(userId: String, sourceId: String) -> SourceDirectoryBinding? {
        bindings[Self.key(userId: userId, sourceId: sourceId)]
    }

    // Never merge distinct users' directory grants.
    public func adoptSingleProfile(on device: String) {
        guard let owner = bindings.values.first?.userId, owner != device,
              bindings.values.allSatisfy({ $0.userId == owner }) else { return }
        let old = Array(bindings.values)
        bindings.removeAll()
        for item in old {
            bindings[Self.key(userId: device, sourceId: item.sourceId)] = SourceDirectoryBinding(
                userId: device, sourceId: item.sourceId, displayPath: item.displayPath,
                bookmarkData: item.bookmarkData, updatedAt: item.updatedAt)
        }
        persist()
    }

    public func allBindings(forUserId userId: String) -> [String: SourceDirectoryBinding] {
        var result: [String: SourceDirectoryBinding] = [:]
        for record in bindings.values where record.userId == userId {
            result[record.sourceId] = record
        }
        return result
    }

    public func resolve(userId: String, sourceId: String) -> SourceDirectoryResolution {
        guard let record = bindings[Self.key(userId: userId, sourceId: sourceId)] else {
            return .unbound
        }

        if let bookmarkData = record.bookmarkData {
            var isStale = false
            #if os(macOS)
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                var isDir: ObjCBool = false
                let scoped = resolved.startAccessingSecurityScopedResource()
                defer { if scoped { resolved.stopAccessingSecurityScopedResource() } }
                if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                    if isStale {
                        _ = try? bind(url: resolved, userId: userId, sourceId: sourceId)
                    }
                    return .resolved(url: resolved.standardizedFileURL, isSecurityScoped: true)
                }
            }
            #else
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                var isDir: ObjCBool = false
                let scoped = resolved.startAccessingSecurityScopedResource()
                defer { if scoped { resolved.stopAccessingSecurityScopedResource() } }
                if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                    return .resolved(url: resolved.standardizedFileURL, isSecurityScoped: false)
                }
            }
            #endif
        }

        let fallbackURL = URL(fileURLWithPath: record.displayPath).standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: fallbackURL.path, isDirectory: &isDir), isDir.boolValue {
            return .resolved(url: fallbackURL, isSecurityScoped: false)
        }
        return .missingOnDisk(lastKnownPath: record.displayPath)
    }

    private func persist() {
        guard let storageURL else { return }
        if let data = try? JSONEncoder().encode(bindings) {
            try? FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}
