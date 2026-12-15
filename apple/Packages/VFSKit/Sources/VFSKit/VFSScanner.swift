import Foundation

/// 扫描阶段发现的媒体文件元数据（纯离线提取，不上传凭据或视频二进制）。
public struct ScannedVFSFile: Codable, Equatable, Sendable {
    public let relativePath: String
    public let sizeBytes: UInt64?
    public let modifiedAt: Int64?
    public let nfoXML: String?
    public let posterPath: String?

    enum CodingKeys: String, CodingKey {
        case relativePath = "relative_path"
        case sizeBytes = "size_bytes"
        case modifiedAt = "modified_at"
        case nfoXML = "nfo_xml"
        case posterPath = "poster_path"
    }

    public init(
        relativePath: String,
        sizeBytes: UInt64? = nil,
        modifiedAt: Int64? = nil,
        nfoXML: String? = nil,
        posterPath: String? = nil
    ) {
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.nfoXML = nfoXML
        self.posterPath = posterPath
    }
}

/// 递归 VFS 扫描器：
/// - 递归列举可播放视频文件
/// - 同目录自动匹配本地 `.nfo`（限制单文件 <= 512 KiB）与本地海报（返回源内相对路径）
/// - 提供严格符合服务端限制的分批切片（每批 <= 200 项 且 JSON 总字节 <= 4 MiB）
public struct VFSScanner: Sendable {
    public static let defaultMaxItemsPerBatch = 200
    public static let defaultMaxBytesPerBatch = 4 * 1024 * 1024
    public static let maxNFOBytes = 512 * 1024

    private static let posterExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

    public init() {}

    public func scan(
        fileSystem: any VFSFileSystem,
        rootPath: String = "",
        maxDepth: Int = 8
    ) async throws -> [ScannedVFSFile] {
        var collected: [ScannedVFSFile] = []
        try await scanDirectory(
            fileSystem: fileSystem,
            relativePath: rootPath,
            depth: 0,
            maxDepth: maxDepth,
            collected: &collected
        )
        return collected.sorted { $0.relativePath < $1.relativePath }
    }

    private func scanDirectory(
        fileSystem: any VFSFileSystem,
        relativePath: String,
        depth: Int,
        maxDepth: Int,
        collected: inout [ScannedVFSFile]
    ) async throws {
        guard depth <= maxDepth else { return }
        let entries = try await fileSystem.listDirectory(at: relativePath)

        var nfoByLowerName: [String: VFSEntry] = [:]
        var posterByLowerName: [String: VFSEntry] = [:]
        var videos: [VFSEntry] = []
        var subdirs: [VFSEntry] = []

        for entry in entries {
            if entry.isDirectory {
                subdirs.append(entry)
            } else {
                let lower = entry.name.lowercased()
                let ext = URL(fileURLWithPath: lower).pathExtension
                if entry.isPlayableVideo {
                    videos.append(entry)
                } else if ext == "nfo" {
                    nfoByLowerName[lower] = entry
                } else if Self.posterExtensions.contains(ext) {
                    posterByLowerName[lower] = entry
                }
            }
        }

        let directoryPoster = posterByLowerName["poster.jpg"]
            ?? posterByLowerName["poster.png"]
            ?? posterByLowerName["folder.jpg"]
            ?? posterByLowerName["folder.png"]
        let directoryNFO = nfoByLowerName["movie.nfo"] ?? nfoByLowerName["tvshow.nfo"]

        for video in videos {
            let stem = URL(fileURLWithPath: video.name).deletingPathExtension().lastPathComponent.lowercased()
            let matchedNFOEntry = nfoByLowerName["\(stem).nfo"] ?? directoryNFO
            let matchedPosterEntry = posterByLowerName["\(stem)-poster.jpg"]
                ?? posterByLowerName["\(stem)-poster.png"]
                ?? posterByLowerName["\(stem).jpg"]
                ?? posterByLowerName["\(stem).png"]
                ?? directoryPoster

            var nfoXML: String? = nil
            if let nfoEntry = matchedNFOEntry, nfoEntry.size > 0, nfoEntry.size <= UInt64(Self.maxNFOBytes) {
                if let handle = try? await fileSystem.openFile(at: nfoEntry.relativePath) {
                    if let data = try? await handle.read(at: 0, length: Int(nfoEntry.size)) {
                        nfoXML = String(data: data, encoding: .utf8)
                    }
                    await handle.close()
                }
            }

            let modSec = video.modifiedAt.map { Int64($0.timeIntervalSince1970) }
            collected.append(
                ScannedVFSFile(
                    relativePath: video.relativePath,
                    sizeBytes: video.size,
                    modifiedAt: modSec,
                    nfoXML: nfoXML,
                    posterPath: matchedPosterEntry?.relativePath
                )
            )
        }

        for dir in subdirs {
            try await scanDirectory(
                fileSystem: fileSystem,
                relativePath: dir.relativePath,
                depth: depth + 1,
                maxDepth: maxDepth,
                collected: &collected
            )
        }
    }

    /// 按 M2 后端契约切分扫描批次：每批 <= maxItemsPerBatch（默认 200）且 JSON 字节 <= maxBytesPerBatch（默认 4 MiB）。
    public static func makeBatches(
        from files: [ScannedVFSFile],
        maxItemsPerBatch: Int = defaultMaxItemsPerBatch,
        maxBytesPerBatch: Int = defaultMaxBytesPerBatch
    ) -> [[ScannedVFSFile]] {
        guard !files.isEmpty else { return [] }
        let limitItems = max(1, maxItemsPerBatch)
        // 为外层 {"files":[...]} 预留固定开销
        let envelopeOverhead = 32
        let limitBytes = max(1024, maxBytesPerBatch - envelopeOverhead)
        let encoder = JSONEncoder()

        var batches: [[ScannedVFSFile]] = []
        var current: [ScannedVFSFile] = []
        var currentBytes = 0

        for item in files {
            let itemBytes = (try? encoder.encode(item).count) ?? 256
            let projectedBytes = currentBytes + itemBytes + (current.isEmpty ? 0 : 1)

            if !current.isEmpty && (current.count >= limitItems || projectedBytes > limitBytes) {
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
        return batches
    }
}
