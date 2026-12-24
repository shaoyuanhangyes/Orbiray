import Foundation

public enum VFSProtocolKind: String, Sendable, Codable, Equatable {
    case local
    case smb
    case webdav
    case http
    case emby
    case jellyfin
    case plex
}

public struct VFSEntry: Identifiable, Hashable, Sendable, Codable {
    public var id: String { relativePath }
    public let name: String
    public let relativePath: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modifiedAt: Date?
    public let contentType: String

    public init(
        name: String,
        relativePath: String,
        isDirectory: Bool,
        size: UInt64,
        modifiedAt: Date? = nil,
        contentType: String = "application/octet-stream"
    ) {
        self.name = name
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.contentType = contentType
    }

    public var mediaContainer: String? {
        let mime = contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
        switch mime {
        case "video/x-matroska", "video/matroska", "application/x-matroska": return "mkv"
        case "video/webm": return "webm"
        case "application/vnd.apple.mpegurl", "application/x-mpegurl": return "m3u8"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        default: return nil
        }
    }

    public var isPlayableVideo: Bool {
        guard !isDirectory else { return false }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if VFSMimeType.videoExtensions.contains(ext) {
            return true
        }
        let lowerMime = contentType.lowercased()
        return mediaContainer != nil || lowerMime.hasPrefix("video/") || lowerMime.contains("mpegurl")
    }
}

public enum VFSError: Error, LocalizedError, Equatable {
    case invalidPath(String)
    case notFound(String)
    case permissionDenied(String)
    case closed
    case cancelled
    case connectionFailed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path): return "Invalid VFS path: \(path)"
        case .notFound(let path): return "VFS entry not found: \(path)"
        case .permissionDenied(let detail): return "VFS permission denied: \(detail)"
        case .closed: return "VFS file handle is already closed"
        case .cancelled: return "VFS operation cancelled"
        case .connectionFailed(let detail): return "VFS connection failed: \(detail)"
        case .unsupported(let detail): return "VFS unsupported operation: \(detail)"
        }
    }
}

/// 统一只读随机访问句柄协议：提供长度、按偏移读取、取消与关闭。
public protocol VFSFileHandle: Sendable {
    var length: UInt64 { get }
    var contentType: String { get }

    func read(at offset: UInt64, length: Int) async throws -> Data
    func cancel() async
    func close() async
}

/// 虚拟文件系统统一协议
public protocol VFSFileSystem: Sendable {
    var protocolKind: VFSProtocolKind { get }

    func listDirectory(at relativePath: String) async throws -> [VFSEntry]
    func stat(at relativePath: String) async throws -> VFSEntry
    func openFile(at relativePath: String) async throws -> any VFSFileHandle
}

public enum VFSMimeType {
    public static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "avi", "webm", "ts", "m2ts", "mts",
        "flv", "f4v", "wmv", "asf", "rm", "rmvb", "mpg", "mpeg", "vob",
        "ogm", "ogv", "3gp", "divx", "iso", "m3u8", "dnxhd", "dnxhr", "avs2", "vc1", "vvc", "h266", "266", "mpls", "bdmv"
    ]

    public static func forFilename(_ name: String) -> String {
        switch URL(fileURLWithPath: name).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "ts", "m2ts", "mts": return "video/mp2t"
        case "avi", "divx": return "video/x-msvideo"
        case "flv", "f4v": return "video/x-flv"
        case "wmv", "asf": return "video/x-ms-wmv"
        case "mpg", "mpeg", "vob": return "video/mpeg"
        case "rm", "rmvb": return "application/vnd.rn-realmedia-vbr"
        case "ogm", "ogv": return "video/ogg"
        case "3gp": return "video/3gpp"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "srt": return "application/x-subrip"
        case "ass", "ssa": return "text/x-ssa"
        case "vtt": return "text/vtt"
        default: return "application/octet-stream"
        }
    }
}

public enum VFSPathNormalizer {
    /// 归一化相对路径，禁止路径穿越（`..`）。
    public static func normalize(_ relativePath: String) throws -> String {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" || trimmed == "." {
            return ""
        }
        let replaced = trimmed.replacingOccurrences(of: "\\", with: "/")
        var components: [String] = []
        for rawPart in replaced.split(separator: "/") {
            let part = String(rawPart)
            if part.isEmpty || part == "." {
                continue
            }
            if part == ".." {
                throw VFSError.invalidPath("Path traversal is not allowed: \(relativePath)")
            }
            components.append(part)
        }
        return components.joined(separator: "/")
    }
}
