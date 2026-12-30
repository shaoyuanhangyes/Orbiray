import CryptoKit
import Foundation

public enum OfflineDownloadState: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed
}

public struct OfflineDownloadItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let sourceId: String
    public let sourceKey: String
    public let relativePath: String
    public let filename: String
    public let title: String
    public var totalBytes: UInt64
    public var downloadedBytes: UInt64
    public var state: OfflineDownloadState
    public var errorMessage: String?
    public var localFileName: String?
    public var sourceModifiedAt: Date?
    public var headFingerprint: String?
    public var headFingerprintLength: Int
    public var updatedAt: Date

    public init(
        id: String,
        sourceId: String,
        sourceKey: String,
        relativePath: String,
        filename: String,
        title: String,
        totalBytes: UInt64 = 0,
        downloadedBytes: UInt64 = 0,
        state: OfflineDownloadState = .queued,
        errorMessage: String? = nil,
        localFileName: String? = nil,
        sourceModifiedAt: Date? = nil,
        headFingerprint: String? = nil,
        headFingerprintLength: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.sourceId = sourceId
        self.sourceKey = sourceKey
        self.relativePath = relativePath
        self.filename = filename
        self.title = title
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.state = state
        self.errorMessage = errorMessage
        self.localFileName = localFileName
        self.sourceModifiedAt = sourceModifiedAt
        self.headFingerprint = headFingerprint
        self.headFingerprintLength = headFingerprintLength
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, sourceId, sourceKey, relativePath, filename, title
        case totalBytes, downloadedBytes, state, errorMessage, localFileName
        case sourceModifiedAt, headFingerprint, headFingerprintLength, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.sourceId = try c.decode(String.self, forKey: .sourceId)
        self.sourceKey = try c.decode(String.self, forKey: .sourceKey)
        self.relativePath = try c.decode(String.self, forKey: .relativePath)
        self.filename = try c.decode(String.self, forKey: .filename)
        self.title = try c.decode(String.self, forKey: .title)
        self.totalBytes = try c.decode(UInt64.self, forKey: .totalBytes)
        self.downloadedBytes = try c.decode(UInt64.self, forKey: .downloadedBytes)
        self.state = try c.decode(OfflineDownloadState.self, forKey: .state)
        self.errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        self.localFileName = try c.decodeIfPresent(String.self, forKey: .localFileName)
        self.sourceModifiedAt = try c.decodeIfPresent(Date.self, forKey: .sourceModifiedAt)
        self.headFingerprint = try c.decodeIfPresent(String.self, forKey: .headFingerprint)
        self.headFingerprintLength = try c.decodeIfPresent(Int.self, forKey: .headFingerprintLength) ?? 0
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    public var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }

    public static func stableId(sourceKey: String, relativePath: String) -> String {
        SHA256.hash(data: Data((sourceKey + "\0" + relativePath).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

public enum OfflineDownloadError: LocalizedError, Sendable {
    case platformUnsupported
    case handleReadFailed
    case invalidRemoteLength
    case lengthMismatch(expected: UInt64, actual: UInt64)
    case prematureEOF(expected: UInt64, actual: UInt64)

    public var errorDescription: String? {
        switch self {
        case .platformUnsupported:
            return "tvOS 系统不支持永久离线下载存储。"
        case .handleReadFailed:
            return "读取远端文件失败，已保留断点以便稍后继续。"
        case .invalidRemoteLength:
            return "远端文件长度无效，无法安全离线下载。"
        case .lengthMismatch(let expected, let actual):
            return "下载文件长度校验不一致（期望 \(expected) 字节，实际 \(actual) 字节）。"
        case .prematureEOF(let expected, let actual):
            return "远端文件读取提前结束（期望 \(expected) 字节，实际 \(actual) 字节）。"
        }
    }
}

/// 跨协议（NAS SMB / WebDAV / HTTP / 媒体服务器 / 本地）分块断点续传离线下载引擎。
/// - 按任务代次隔离旧任务，杜绝取消/删除后旧任务复活条目或覆盖新任务。
/// - 严格校验远端总长度、修改时间与前 4 KiB 内容指纹，源文件变更时自动丢弃脏断点重下。
/// - tvOS 受平台临时存储回收限制，明确不承诺永久下载（默认拒绝入队）。
public actor OfflineDownloadEngine {
    public static var isPermanentDownloadSupported: Bool {
        #if os(tvOS)
        return false
        #else
        return true
        #endif
    }

    private struct QueuedJob {
        let id: String
        let generation: UInt64
        let expectedSize: UInt64
        let sourceModifiedAt: Date?
        let openHandle: @Sendable () async throws -> any VFSFileHandle
        let onChange: (@Sendable () async -> Void)?
        let previousTask: Task<Void, Never>?
    }

    private let storageDirectory: URL
    private let filesDirectory: URL
    private let subtitlesDirectory: URL
    private let manifestURL: URL
    private let downloadsAllowed: Bool
    private let maxConcurrentDownloads: Int
    private var items: [String: OfflineDownloadItem] = [:]
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var pendingQueue: [QueuedJob] = []
    private var taskGenerations: [String: UInt64] = [:]
    private var chunkSize: Int

    public init(
        storageDirectory: URL,
        chunkSize: Int = 512 * 1024,
        maxConcurrentDownloads: Int = 2,
        allowDownloadsOverride: Bool? = nil
    ) {
        self.storageDirectory = storageDirectory
        self.filesDirectory = storageDirectory.appendingPathComponent("files", isDirectory: true)
        self.subtitlesDirectory = storageDirectory.appendingPathComponent("subtitles", isDirectory: true)
        self.manifestURL = storageDirectory.appendingPathComponent("manifest.json")
        self.chunkSize = max(64 * 1024, chunkSize)
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.downloadsAllowed = allowDownloadsOverride ?? Self.isPermanentDownloadSupported
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode([String: OfflineDownloadItem].self, from: data) {
            var normalized = decoded
            for (k, var item) in normalized {
                if item.state == .downloading || item.state == .queued {
                    item.state = .paused
                    normalized[k] = item
                }
            }
            self.items = normalized
        }
    }

    public func isSupported() -> Bool {
        downloadsAllowed
    }

    public func allItems() -> [OfflineDownloadItem] {
        items.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func item(sourceKey: String, relativePath: String) -> OfflineDownloadItem? {
        items[OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: relativePath)]
    }

    public func completedFileURL(sourceKey: String, relativePath: String) -> URL? {
        guard downloadsAllowed else { return nil }
        let id = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: relativePath)
        guard let item = items[id],
              item.state == .completed,
              let fileName = item.localFileName else {
            return nil
        }
        let url = filesDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let diskSize = currentFileSize(at: url)
        if item.totalBytes > 0 && diskSize != item.totalBytes {
            return nil
        }
        return url
    }

    public func saveCompanionSubtitle(
        sourceKey: String,
        relativePath: String,
        filename: String,
        data: Data,
        requireExistingItem: Bool = false
    ) {
        guard downloadsAllowed, !data.isEmpty else { return }
        let id = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: relativePath)
        if requireExistingItem && items[id] == nil { return }
        let trimmedName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              trimmedName != ".",
              trimmedName != "..",
              !trimmedName.contains("/"),
              !trimmedName.contains("\\"),
              !trimmedName.contains("\0") else { return }
        let dir = subtitlesDirectory.appendingPathComponent(id, isDirectory: true).standardizedFileURL
        let destination = dir.appendingPathComponent(trimmedName).standardizedFileURL
        guard destination.deletingLastPathComponent() == dir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: destination, options: .atomic)
    }

    public func companionSubtitleURLs(sourceKey: String, relativePath: String) -> [URL] {
        guard downloadsAllowed else { return [] }
        let id = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: relativePath)
        let dir = subtitlesDirectory.appendingPathComponent(id, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        // VobSub (.idx + .sub) 配对过滤：有同名 .idx 时隐藏二进制 .sub；缺少同名 .sub 时隐藏孤立 .idx。
        let idxStems = Set(urls.filter { $0.pathExtension.lowercased() == "idx" }
            .map { $0.deletingPathExtension().lastPathComponent.lowercased() })
        let subStems = Set(urls.filter { $0.pathExtension.lowercased() == "sub" }
            .map { $0.deletingPathExtension().lastPathComponent.lowercased() })
        let filtered = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if ext == "sub" && idxStems.contains(stem) { return false }
            if ext == "idx" && !subStems.contains(stem) { return false }
            return true
        }
        return filtered.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public func cancelUnfinished(forSourceId sourceId: String, onChange: (@Sendable () async -> Void)? = nil) {
        let targets = items.values.filter { $0.sourceId == sourceId && $0.state != .completed }.map(\.id)
        for id in targets {
            delete(id: id, onChange: nil)
        }
        if !targets.isEmpty, let onChange {
            Task { await onChange() }
        }
    }

    public func totalStorageBytes() -> UInt64 {
        var total: UInt64 = 0
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: filesDirectory,
            includingPropertiesForKeys: nil
        ) {
            for entry in entries {
                total += currentFileSize(at: entry)
            }
        }
        if let subDirs = try? FileManager.default.contentsOfDirectory(
            at: subtitlesDirectory,
            includingPropertiesForKeys: nil
        ) {
            for subDir in subDirs {
                if let subFiles = try? FileManager.default.contentsOfDirectory(
                    at: subDir,
                    includingPropertiesForKeys: nil
                ) {
                    for f in subFiles {
                        total += currentFileSize(at: f)
                    }
                }
            }
        }
        return total
    }

    @discardableResult
    private func bumpGeneration(for id: String) -> UInt64 {
        let next = (taskGenerations[id] ?? 0) &+ 1
        taskGenerations[id] = next
        return next
    }

    private func isCurrent(id: String, generation: UInt64) -> Bool {
        taskGenerations[id] == generation && items[id] != nil
    }

    /// 入队并开始（或断点续传）下载任务。
    @discardableResult
    public func enqueueOrResume(
        sourceId: String,
        sourceKey: String,
        relativePath: String,
        filename: String,
        title: String,
        expectedSize: UInt64 = 0,
        sourceModifiedAt: Date? = nil,
        openHandle: @escaping @Sendable () async throws -> any VFSFileHandle,
        onChange: (@Sendable () async -> Void)? = nil
    ) throws -> OfflineDownloadItem {
        guard downloadsAllowed else {
            throw OfflineDownloadError.platformUnsupported
        }
        let id = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: relativePath)
        if let existing = items[id], existing.state == .completed,
           let name = existing.localFileName {
            let existingURL = filesDirectory.appendingPathComponent(name)
            let sizeMatch = expectedSize == 0 || existing.totalBytes == expectedSize
            let modMatch = sourceModifiedAt == nil || existing.sourceModifiedAt == nil || existing.sourceModifiedAt == sourceModifiedAt
            if FileManager.default.fileExists(atPath: existingURL.path),
               currentFileSize(at: existingURL) == existing.totalBytes,
               sizeMatch, modMatch {
                return existing
            }
        }

        let queuedPrev = pendingQueue.first(where: { $0.id == id })?.previousTask
        let previousTask = activeTasks.removeValue(forKey: id) ?? queuedPrev ?? inFlightTasks[id]
        previousTask?.cancel()
        if let handle = activeHandles.removeValue(forKey: id) {
            Task { await handle.cancel() }
        }
        pendingQueue.removeAll { $0.id == id }
        let generation = bumpGeneration(for: id)

        let partURL = partFileURL(for: id)
        var existingBytes = currentFileSize(at: partURL)
        var existingRecord = items[id]

        // 若预期大小或修改时间已变化，立即丢弃旧分片信息，避免续传拼出损坏文件。
        if let prev = existingRecord {
            let sizeChanged = expectedSize > 0 && prev.totalBytes > 0 && prev.totalBytes != expectedSize
            let modChanged = sourceModifiedAt != nil && prev.sourceModifiedAt != nil && prev.sourceModifiedAt != sourceModifiedAt
            if sizeChanged || modChanged {
                try? FileManager.default.removeItem(at: partURL)
                existingBytes = 0
                existingRecord?.headFingerprint = nil
                existingRecord?.headFingerprintLength = 0
            }
        }

        var record = existingRecord ?? OfflineDownloadItem(
            id: id,
            sourceId: sourceId,
            sourceKey: sourceKey,
            relativePath: relativePath,
            filename: filename,
            title: title,
            totalBytes: expectedSize,
            downloadedBytes: existingBytes,
            state: .queued,
            sourceModifiedAt: sourceModifiedAt,
            updatedAt: Date()
        )
        if expectedSize > 0 {
            record.totalBytes = expectedSize
        }
        if let sourceModifiedAt {
            record.sourceModifiedAt = sourceModifiedAt
        }
        record.downloadedBytes = existingBytes
        record.state = .queued
        record.errorMessage = nil
        record.updatedAt = Date()
        items[id] = record
        persistManifest()

        pendingQueue.removeAll { $0.id == id }
        let job = QueuedJob(
            id: id,
            generation: generation,
            expectedSize: expectedSize,
            sourceModifiedAt: sourceModifiedAt,
            openHandle: openHandle,
            onChange: onChange,
            previousTask: previousTask
        )
        pendingQueue.append(job)
        drainPendingQueue()
        return record
    }

    private var inFlightTasks: [String: Task<Void, Never>] = [:]
    private var activeHandles: [String: any VFSFileHandle] = [:]

    private func drainPendingQueue() {
        while activeTasks.count < maxConcurrentDownloads, !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            guard isCurrent(id: next.id, generation: next.generation) else { continue }
            let task = Task { [weak self] in
                if let prev = next.previousTask {
                    await prev.value
                }
                await self?.runDownload(
                    id: next.id,
                    generation: next.generation,
                    expectedSize: next.expectedSize,
                    sourceModifiedAt: next.sourceModifiedAt,
                    openHandle: next.openHandle,
                    onChange: next.onChange
                )
            }
            activeTasks[next.id] = task
            inFlightTasks[next.id] = task
        }
    }

    public func pause(id: String, onChange: (@Sendable () async -> Void)? = nil) {
        let newGen = bumpGeneration(for: id)
        pendingQueue.removeAll { $0.id == id }
        let oldTask = activeTasks.removeValue(forKey: id) ?? inFlightTasks[id]
        oldTask?.cancel()
        if let handle = activeHandles.removeValue(forKey: id) {
            Task { await handle.cancel() }
        }
        if let oldTask {
            Task { [weak self] in
                await oldTask.value
                await self?.clearInFlightIfUnchanged(id: id, generation: newGen)
            }
        } else {
            inFlightTasks[id] = nil
        }
        guard var item = items[id], item.state != .completed else { return }
        item.downloadedBytes = currentFileSize(at: partFileURL(for: id))
        item.state = .paused
        item.updatedAt = Date()
        items[id] = item
        persistManifest()
        drainPendingQueue()
        if let onChange {
            Task { await onChange() }
        }
    }

    public func delete(id: String, onChange: (@Sendable () async -> Void)? = nil) {
        let newGen = bumpGeneration(for: id)
        pendingQueue.removeAll { $0.id == id }
        let oldTask = activeTasks.removeValue(forKey: id) ?? inFlightTasks[id]
        oldTask?.cancel()
        if let handle = activeHandles.removeValue(forKey: id) {
            Task { await handle.cancel() }
        }
        let existing = items.removeValue(forKey: id)
        persistManifest()
        let partURL = partFileURL(for: id)
        let finalURL = existing?.localFileName.map { filesDirectory.appendingPathComponent($0) }
        let subDir = subtitlesDirectory.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.removeItem(at: partURL)
        if let finalURL {
            try? FileManager.default.removeItem(at: finalURL)
        }
        try? FileManager.default.removeItem(at: subDir)
        if let oldTask {
            // 若旧任务正在退出，等它释放句柄后再补删文件并清理 inFlightTasks / taskGenerations 避免内存滞留。
            Task { [weak self] in
                await oldTask.value
                await self?.cleanupFilesIfDeleted(id: id, generation: newGen, partURL: partURL, finalURL: finalURL)
            }
        } else {
            inFlightTasks.removeValue(forKey: id)
            taskGenerations.removeValue(forKey: id)
        }
        drainPendingQueue()
        if let onChange {
            Task { await onChange() }
        }
    }

    private func clearInFlightIfUnchanged(id: String, generation: UInt64) {
        if taskGenerations[id] == generation {
            inFlightTasks.removeValue(forKey: id)
        }
    }

    private func cleanupFilesIfDeleted(id: String, generation: UInt64, partURL: URL, finalURL: URL?) {
        guard items[id] == nil else { return }
        try? FileManager.default.removeItem(at: partURL)
        if let finalURL {
            try? FileManager.default.removeItem(at: finalURL)
        }
        if taskGenerations[id] == generation {
            inFlightTasks.removeValue(forKey: id)
            taskGenerations.removeValue(forKey: id)
        }
    }

    private func runDownload(
        id: String,
        generation: UInt64,
        expectedSize: UInt64,
        sourceModifiedAt: Date?,
        openHandle: @escaping @Sendable () async throws -> any VFSFileHandle,
        onChange: (@Sendable () async -> Void)?
    ) async {
        defer {
            if taskGenerations[id] == generation {
                activeTasks[id] = nil
                inFlightTasks[id] = nil
                activeHandles[id] = nil
            }
            drainPendingQueue()
        }
        guard !Task.isCancelled, isCurrent(id: id, generation: generation), var item = items[id] else { return }
        item.state = .downloading
        item.errorMessage = nil
        item.updatedAt = Date()
        items[id] = item
        persistManifest()
        await onChange?()

        var remoteHandle: (any VFSFileHandle)?
        var fileHandle: FileHandle?
        defer {
            try? fileHandle?.close()
            if let handle = remoteHandle {
                Task {
                    await handle.cancel()
                    await handle.close()
                }
            }
        }

        do {
            try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
            let handle = try await openHandle()
            remoteHandle = handle
            if isCurrent(id: id, generation: generation) {
                activeHandles[id] = handle
            }
            guard !Task.isCancelled, isCurrent(id: id, generation: generation) else { return }

            let total = handle.length
            guard total > 0 else {
                throw OfflineDownloadError.invalidRemoteLength
            }
            if expectedSize > 0 && total != expectedSize {
                // 远端真实长度与记录的期望长度不一致：以远端最新长度为准并强制丢弃旧断点。
                item.headFingerprint = nil
                item.headFingerprintLength = 0
            }

            let partURL = partFileURL(for: id)
            var offset = currentFileSize(at: partURL)
            var mustRestart = false

            if offset > total {
                mustRestart = true
            } else if item.totalBytes > 0 && item.totalBytes != total {
                mustRestart = true
            } else if let prevMod = item.sourceModifiedAt, let currMod = sourceModifiedAt, prevMod != currMod {
                mustRestart = true
            } else if offset > 0 {
                // 校验已下载分片头部与远端当前文件头部是否一致，防止源文件同长度被替换导致拼接损坏。
                let probeLen = Int(min(offset, min(total, 4096)))
                let remoteHead = try await handle.read(at: 0, length: probeLen)
                guard !Task.isCancelled, isCurrent(id: id, generation: generation) else { return }
                let remoteHeadHash = Self.sha256Hex(remoteHead)
                if remoteHead.count != probeLen {
                    mustRestart = true
                } else if let savedHash = item.headFingerprint, item.headFingerprintLength == probeLen {
                    if savedHash != remoteHeadHash {
                        mustRestart = true
                    }
                } else {
                    // 无保存指纹时直接比对磁盘 .part 头部字节。
                    let localHead = readFilePrefix(at: partURL, length: probeLen)
                    if localHead != remoteHead {
                        mustRestart = true
                    } else {
                        item.headFingerprint = remoteHeadHash
                        item.headFingerprintLength = probeLen
                    }
                }
            }

            guard !Task.isCancelled, isCurrent(id: id, generation: generation) else { return }

            if mustRestart || !FileManager.default.fileExists(atPath: partURL.path) {
                try Data().write(to: partURL, options: .atomic)
                offset = 0
                item.headFingerprint = nil
                item.headFingerprintLength = 0
            }

            let writer = try FileHandle(forWritingTo: partURL)
            fileHandle = writer
            try writer.seek(toOffset: offset)

            item.totalBytes = total
            item.downloadedBytes = offset
            if let sourceModifiedAt { item.sourceModifiedAt = sourceModifiedAt }
            items[id] = item
            persistManifest()
            await onChange?()

            var lastNotifiedAt = Date.distantPast
            while !Task.isCancelled && isCurrent(id: id, generation: generation) {
                if offset >= total { break }
                let remaining = min(UInt64(chunkSize), total - offset)
                let toRead = Int(max(1, remaining))
                let chunk = try await handle.read(at: offset, length: toRead)
                if Task.isCancelled || !isCurrent(id: id, generation: generation) { break }
                if chunk.isEmpty {
                    throw OfflineDownloadError.prematureEOF(expected: total, actual: offset)
                }
                if chunk.count > toRead {
                    throw OfflineDownloadError.lengthMismatch(expected: UInt64(toRead), actual: UInt64(chunk.count))
                }
                try writer.write(contentsOf: chunk)
                if offset == 0 {
                    let prefixLen = min(chunk.count, 4096)
                    item.headFingerprint = Self.sha256Hex(chunk.prefix(prefixLen))
                    item.headFingerprintLength = prefixLen
                }
                offset += UInt64(chunk.count)
                guard isCurrent(id: id, generation: generation) else { break }
                if var current = items[id] {
                    current.downloadedBytes = offset
                    current.totalBytes = total
                    current.headFingerprint = item.headFingerprint
                    current.headFingerprintLength = item.headFingerprintLength
                    current.updatedAt = Date()
                    items[id] = current
                }
                if Date().timeIntervalSince(lastNotifiedAt) >= 0.4 {
                    lastNotifiedAt = Date()
                    persistManifest()
                    await onChange?()
                }
            }

            try writer.synchronize()
            try writer.close()
            fileHandle = nil

            // 代次变更或条目已删除：绝对不修改 items 或磁盘成品。
            guard isCurrent(id: id, generation: generation) else { return }

            if Task.isCancelled {
                if var paused = items[id], paused.state != .completed {
                    paused.downloadedBytes = currentFileSize(at: partURL)
                    paused.state = .paused
                    paused.updatedAt = Date()
                    items[id] = paused
                    persistManifest()
                    await onChange?()
                }
                return
            }

            let actualDiskSize = currentFileSize(at: partURL)
            guard offset == total, actualDiskSize == total else {
                try? FileManager.default.removeItem(at: partURL)
                throw OfflineDownloadError.lengthMismatch(expected: total, actual: actualDiskSize)
            }

            func validatedExtension(_ candidate: String) -> String? {
                let lower = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                switch lower {
                case "matroska": return "mkv"
                case "mpegts": return "ts"
                default:
                    guard !lower.isEmpty, lower.count <= 8,
                          lower.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
                        return nil
                    }
                    return lower
                }
            }
            var safeExt: String?
            if item.relativePath.hasPrefix("item:") || item.relativePath.hasPrefix("part:") {
                let parts = item.relativePath.split(separator: "|", maxSplits: 2).map(String.init)
                if parts.count > 1, let candidate = validatedExtension(parts[1]) {
                    safeExt = candidate
                }
            }
            if safeExt == nil {
                let fileExt = URL(fileURLWithPath: item.filename).pathExtension.lowercased()
                if VFSMimeType.videoExtensions.contains(fileExt), let candidate = validatedExtension(fileExt) {
                    safeExt = candidate
                }
            }
            let finalExt = safeExt ?? "mkv"
            let finalName = "\(id).\(finalExt)"
            let finalURL = filesDirectory.appendingPathComponent(finalName)
            guard isCurrent(id: id, generation: generation) else { return }
            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: partURL, to: finalURL)

            guard isCurrent(id: id, generation: generation), var done = items[id] else {
                try? FileManager.default.removeItem(at: finalURL)
                return
            }
            done.totalBytes = total
            done.downloadedBytes = total
            done.localFileName = finalName
            done.headFingerprint = item.headFingerprint
            done.headFingerprintLength = item.headFingerprintLength
            done.state = .completed
            done.errorMessage = nil
            done.updatedAt = Date()
            items[id] = done
            persistManifest()
            await onChange?()
        } catch {
            // 严格代次与存活检查：取消或删除后旧任务的错误绝不能复活已删条目或覆盖新任务！
            guard isCurrent(id: id, generation: generation) else { return }
            if Task.isCancelled {
                if var paused = items[id], paused.state != .completed {
                    paused.downloadedBytes = currentFileSize(at: partFileURL(for: id))
                    paused.state = .paused
                    paused.updatedAt = Date()
                    items[id] = paused
                    persistManifest()
                    await onChange?()
                }
                return
            }
            if var failed = items[id] {
                failed.downloadedBytes = currentFileSize(at: partFileURL(for: id))
                failed.state = .failed
                failed.errorMessage = error.localizedDescription
                failed.updatedAt = Date()
                items[id] = failed
                persistManifest()
                await onChange?()
            }
        }
    }

    private func partFileURL(for id: String) -> URL {
        filesDirectory.appendingPathComponent("\(id).part")
    }

    private func currentFileSize(at url: URL) -> UInt64 {
        // 使用 FileManager.attributesOfItem 直接查询文件系统实时字节数，避免 URL.resourceValues 缓存写入前的旧大小。
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            return 0
        }
        let value = sizeNum.int64Value
        return value > 0 ? UInt64(value) : 0
    }

    private func readFilePrefix(at url: URL, length: Int) -> Data? {
        guard length > 0, let reader = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? reader.close() }
        return try? reader.read(upToCount: length)
    }

    private static func sha256Hex<D: DataProtocol>(_ data: D) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func persistManifest() {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(items) {
            try? encoded.write(to: manifestURL, options: .atomic)
        }
    }
}
