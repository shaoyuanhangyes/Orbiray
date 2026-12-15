import Foundation

/// 本地安全书签持久化抽象（macOS Security-Scoped Bookmarks）。
public protocol SecurityScopedBookmarkStore: Sendable {
    func saveBookmark(for url: URL, key: String) throws
    func resolveBookmark(for key: String) throws -> URL?
    func removeBookmark(for key: String)
}

public final class UserDefaultsBookmarkStore: SecurityScopedBookmarkStore, @unchecked Sendable {
    private let suiteName: String?
    private let prefix: String

    public init(suiteName: String? = nil, prefix: String = "orbiray.bookmark.") {
        self.suiteName = suiteName
        self.prefix = prefix
    }

    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func saveBookmark(for url: URL, key: String) throws {
        #if os(macOS)
        let data = try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        let data = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif
        defaults.set(data, forKey: prefix + key)
    }

    public func resolveBookmark(for key: String) throws -> URL? {
        guard let data = defaults.data(forKey: prefix + key) else { return nil }
        var isStale = false
        #if os(macOS)
        let url = try URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #else
        let url = try URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif
        if isStale {
            try? saveBookmark(for: url, key: key)
        }
        return url
    }

    public func removeBookmark(for key: String) {
        defaults.removeObject(forKey: prefix + key)
    }
}

public actor LocalFileHandle: VFSFileHandle {
    public let length: UInt64
    public let contentType: String

    private var fileHandle: FileHandle?
    private var isClosed = false
    private var cancelEpoch: UInt64 = 0

    public init(url: URL, contentType: String? = nil) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        self.length = size
        self.contentType = contentType ?? VFSMimeType.forFilename(url.lastPathComponent)
        self.fileHandle = try FileHandle(forReadingFrom: url)
    }

    public func read(at offset: UInt64, length readLength: Int) async throws -> Data {
        guard !isClosed, let handle = fileHandle else {
            throw VFSError.closed
        }
        guard readLength > 0, offset < self.length else {
            return Data()
        }
        let epoch = cancelEpoch
        try handle.seek(toOffset: offset)
        let clamped = min(UInt64(readLength), self.length - offset)
        let data = try handle.read(upToCount: Int(clamped)) ?? Data()
        if isClosed {
            throw VFSError.closed
        }
        if cancelEpoch != epoch {
            throw VFSError.cancelled
        }
        return data
    }

    public func cancel() async {
        cancelEpoch &+= 1
    }

    public func close() async {
        if !isClosed {
            try? fileHandle?.close()
            fileHandle = nil
            isClosed = true
        }
    }
}

public final class LocalVFS: VFSFileSystem, @unchecked Sendable {
    public let protocolKind: VFSProtocolKind = .local
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public func resolveURL(for relativePath: String) throws -> URL {
        let normalized = try VFSPathNormalizer.normalize(relativePath)
        let candidate = normalized.isEmpty
            ? rootURL
            : rootURL.appendingPathComponent(normalized).standardizedFileURL

        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        if candidate.path != rootURL.path && !candidate.path.hasPrefix(rootPath) {
            throw VFSError.invalidPath("Resolved path escapes root: \(relativePath)")
        }
        return candidate
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        let dirURL = try resolveURL(for: relativePath)
        let normalizedDir = try VFSPathNormalizer.normalize(relativePath)
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw VFSError.notFound(relativePath)
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        let items = try fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])

        return items.compactMap { itemURL in
            let values = try? itemURL.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            let size = UInt64(values?.fileSize ?? 0)
            let name = itemURL.lastPathComponent
            let entryRelPath = normalizedDir.isEmpty ? name : "\(normalizedDir)/\(name)"
            return VFSEntry(
                name: name,
                relativePath: entryRelPath,
                isDirectory: isDirectory,
                size: size,
                modifiedAt: values?.contentModificationDate,
                contentType: isDirectory ? "inode/directory" : VFSMimeType.forFilename(name)
            )
        }.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        let targetURL = try resolveURL(for: relativePath)
        let normalized = try VFSPathNormalizer.normalize(relativePath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
            throw VFSError.notFound(relativePath)
        }
        let attrs = try fm.attributesOfItem(atPath: targetURL.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = attrs[.modificationDate] as? Date
        let name = targetURL.lastPathComponent
        return VFSEntry(
            name: name,
            relativePath: normalized,
            isDirectory: isDir.boolValue,
            size: size,
            modifiedAt: modified,
            contentType: isDir.boolValue ? "inode/directory" : VFSMimeType.forFilename(name)
        )
    }

    public func openFile(at relativePath: String) async throws -> any VFSFileHandle {
        let entry = try await stat(at: relativePath)
        guard !entry.isDirectory else {
            throw VFSError.invalidPath("Cannot open directory as file: \(relativePath)")
        }
        let url = try resolveURL(for: relativePath)
        return try LocalFileHandle(url: url, contentType: entry.contentType)
    }
}
