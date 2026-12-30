import Compression
import Foundation

// MARK: - 蓝光 / DVD 原盘标题信息

public struct DiscTitleItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: Int
    public let duration: Double
    public let label: String

    public init(id: Int, duration: Double, label: String? = nil) {
        self.id = id
        self.duration = max(0, duration.isFinite ? duration : 0)
        if let label, !label.isEmpty {
            self.label = label
        } else {
            let total = Int(min(self.duration, Double(Int.max / 2)))
            let h = total / 3600
            let m = (total % 3600) / 60
            let s = total % 60
            let durText = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
            self.label = "\(uiText("标题", "Title")) \(id + 1) · \(durText)"
        }
    }
}

// MARK: - 压缩包内媒体免手动解压播放（原生 ZIP/ZIP64 解析 + macOS 安全沙盒 RAR/7z 扩展）

public struct ArchiveMediaEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64
    public let compressionMethod: UInt16
    public let localHeaderOffset: UInt64
    public let isSubtitle: Bool
    public let isEncrypted: Bool

    public init(
        id: String,
        path: String,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        compressionMethod: UInt16,
        localHeaderOffset: UInt64,
        isSubtitle: Bool,
        isEncrypted: Bool = false
    ) {
        self.id = id
        self.path = path
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
        self.compressionMethod = compressionMethod
        self.localHeaderOffset = localHeaderOffset
        self.isSubtitle = isSubtitle
        self.isEncrypted = isEncrypted
    }

    public var filename: String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

public enum ArchiveMediaExtractor {
    public static let videoExtensions: Set<String> = [
        "mp4", "mkv", "mov", "m4v", "avi", "webm", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg", "rmvb", "ogv", "3gp"
    ]
    public static let subtitleExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sub", "idx", "sup"
    ]
    public static let supportedArchiveExtensions: Set<String> = ["zip", "cbz", "rar", "7z"]

    /// 单条解压输出上限（防 zip bomb 耗尽磁盘）：最大 32 GiB。
    private static let maxSingleEntryOutputBytes: UInt64 = 32 * 1024 * 1024 * 1024
    /// 未声明大小时的保守上限：4 GiB。
    private static let maxUndeclaredOutputBytes: UInt64 = 4 * 1024 * 1024 * 1024

    public static func isSupportedArchive(_ url: URL) -> Bool {
        supportedArchiveExtensions.contains(url.pathExtension.lowercased())
    }

    /// 列出压缩包内的所有视频与字幕文件（`.zip`/`.cbz` 使用原生零依赖 Central Directory + ZIP64 解析，三端通用）。
    public static func listEntries(in archiveURL: URL) throws -> [ArchiveMediaEntry] {
        guard archiveURL.isFileURL else {
            throw PlayerError.unsupportedFeature(uiText("压缩包播放仅支持本地文件", "Archive playback requires a local file"))
        }
        let ext = archiveURL.pathExtension.lowercased()
        if ext == "zip" || ext == "cbz" {
            return try listZipEntries(in: archiveURL)
        }
        #if os(macOS)
        if ext == "rar" || ext == "7z" {
            return try listExternalArchiveEntriesOnMac(archiveURL)
        }
        #endif
        throw PlayerError.unsupportedFeature(uiText("当前平台支持 .zip 压缩包直接播放；.rar / .7z 请在 macOS 使用 bsdtar 或解压后播放", "ZIP archives are supported on all Apple platforms; RAR/7z requires macOS bsdtar"))
    }

    /// 解压选中的视频条目（及同名外挂字幕）到受控临时缓存目录并立即返回可播放文件 URL。
    /// 若中途失败自动清理临时目录，不泄漏磁盘空间。
    public static func extractPlayableMedia(
        from archiveURL: URL,
        entry: ArchiveMediaEntry? = nil
    ) throws -> (videoURL: URL, subtitleURLs: [URL], cleanupDirectory: URL) {
        let allEntries = try listEntries(in: archiveURL)
        let videos = allEntries.filter { !$0.isSubtitle }
        guard let target = entry ?? videos.max(by: { $0.uncompressedSize < $1.uncompressedSize }) else {
            throw PlayerError.loadFailed(uiText("压缩包内未找到可播放的视频文件", "No playable video found inside archive"))
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-archive-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        do {
            let ext = archiveURL.pathExtension.lowercased()
            let targetStem = URL(fileURLWithPath: target.filename).deletingPathExtension().lastPathComponent.lowercased()
            let companionSubs = allEntries.filter {
                $0.isSubtitle && URL(fileURLWithPath: $0.filename).deletingPathExtension().lastPathComponent.lowercased().hasPrefix(targetStem)
            }
            var usedNames = Set<String>()
            let videoURL: URL
            var subURLs: [URL] = []

            if ext == "zip" || ext == "cbz" {
                videoURL = try extractZipEntry(target, from: archiveURL, into: tempDir, usedNames: &usedNames)
                for sub in companionSubs.prefix(6) {
                    if let extracted = try? extractZipEntry(sub, from: archiveURL, into: tempDir, usedNames: &usedNames) {
                        subURLs.append(extracted)
                    }
                }
            } else {
                #if os(macOS)
                let extracted = try extractExternalArchiveOnMac(
                    target: target,
                    companionSubtitles: Array(companionSubs.prefix(6)),
                    from: archiveURL,
                    into: tempDir,
                    usedNames: &usedNames
                )
                videoURL = extracted.videoURL
                subURLs = extracted.subtitleURLs
                #else
                throw PlayerError.unsupportedFeature("Unsupported archive format on this platform")
                #endif
            }
            return (videoURL, subURLs, tempDir)
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
    }

    private static func makeSafeUniqueDestination(
        for rawEntryPath: String,
        in directory: URL,
        usedNames: inout Set<String>
    ) -> URL {
        let rawLeaf = URL(fileURLWithPath: rawEntryPath).lastPathComponent
        var sanitized = rawLeaf
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while sanitized.contains("..") {
            sanitized = sanitized.replacingOccurrences(of: "..", with: "_")
        }
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            sanitized = "media.bin"
        }
        var candidate = sanitized
        var suffix = 1
        while usedNames.contains(candidate.lowercased()) {
            let urlForm = URL(fileURLWithPath: sanitized)
            let stem = urlForm.deletingPathExtension().lastPathComponent
            let ext = urlForm.pathExtension
            candidate = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
            suffix += 1
        }
        usedNames.insert(candidate.lowercased())
        return directory.appendingPathComponent(candidate)
    }

    // MARK: - Native ZIP / ZIP64 Parser (Stored method 0 & Deflate method 8)

    private static func listZipEntries(in url: URL) throws -> [ArchiveMediaEntry] {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()
        guard fileSize >= 22 else {
            throw PlayerError.loadFailed("Invalid ZIP archive")
        }
        let tailWindow = min(fileSize, UInt64(65_557))
        try fh.seek(toOffset: fileSize - tailWindow)
        guard let tailData = try fh.read(upToCount: Int(tailWindow)), tailData.count >= 22 else {
            throw PlayerError.loadFailed("Unable to read ZIP end of central directory")
        }

        // 查找 EOCD 签名 0x06054b50 且严格校验 commentLen 对齐文件尾，避免 ZIP 注释内伪签名干扰。
        var eocdOffset = -1
        for i in stride(from: tailData.count - 22, through: 0, by: -1) {
            if tailData[i] == 0x50 && tailData[i + 1] == 0x4B && tailData[i + 2] == 0x05 && tailData[i + 3] == 0x06 {
                let commentLen = Int(readU16LE(tailData, at: i + 20))
                if i + 22 + commentLen == tailData.count {
                    eocdOffset = i
                    break
                }
            }
        }
        guard eocdOffset >= 0 else {
            throw PlayerError.loadFailed("ZIP central directory signature not found")
        }

        var cdSize = UInt64(readU32LE(tailData, at: eocdOffset + 12))
        var cdOffset = UInt64(readU32LE(tailData, at: eocdOffset + 16))
        let totalEntries16 = readU16LE(tailData, at: eocdOffset + 10)

        // ZIP64 End of Central Directory Locator (PK\x06\x07) & Record (PK\x06\x06)
        let needsZip64EOCD = (cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF || totalEntries16 == 0xFFFF)
        if needsZip64EOCD && eocdOffset >= 20 {
            let loc = eocdOffset - 20
            if tailData[loc] == 0x50 && tailData[loc + 1] == 0x4B && tailData[loc + 2] == 0x06 && tailData[loc + 3] == 0x07 {
                let z64Offset = readU64LE(tailData, at: loc + 8)
                guard z64Offset + 56 <= fileSize else {
                    throw PlayerError.loadFailed("ZIP64 EOCD record out of bounds")
                }
                try fh.seek(toOffset: z64Offset)
                guard let z64 = try fh.read(upToCount: 56), z64.count == 56,
                      z64[0] == 0x50, z64[1] == 0x4B, z64[2] == 0x06, z64[3] == 0x06 else {
                    throw PlayerError.loadFailed("Invalid ZIP64 EOCD signature")
                }
                cdSize = readU64LE(z64, at: 40)
                cdOffset = readU64LE(z64, at: 48)
            }
        }

        guard cdSize > 0, cdSize <= 64 * 1024 * 1024,
              cdOffset <= fileSize, cdSize <= fileSize - cdOffset else {
            throw PlayerError.loadFailed("ZIP central directory out of bounds")
        }

        try fh.seek(toOffset: cdOffset)
        guard let cdData = try fh.read(upToCount: Int(cdSize)), cdData.count == Int(cdSize) else {
            throw PlayerError.loadFailed("Failed to read ZIP central directory")
        }

        var entries: [ArchiveMediaEntry] = []
        var cursor = 0
        while cursor + 46 <= cdData.count {
            guard cdData[cursor] == 0x50 && cdData[cursor + 1] == 0x4B
                    && cdData[cursor + 2] == 0x01 && cdData[cursor + 3] == 0x02 else {
                break
            }
            let flags = readU16LE(cdData, at: cursor + 8)
            let isEncrypted = (flags & 0x0001) != 0
            let method = readU16LE(cdData, at: cursor + 10)
            var compSize = UInt64(readU32LE(cdData, at: cursor + 20))
            var uncompSize = UInt64(readU32LE(cdData, at: cursor + 24))
            let nameLen = Int(readU16LE(cdData, at: cursor + 28))
            let extraLen = Int(readU16LE(cdData, at: cursor + 30))
            let commentLen = Int(readU16LE(cdData, at: cursor + 32))
            var localOffset = UInt64(readU32LE(cdData, at: cursor + 42))
            let nameStart = cursor + 46
            guard nameStart + nameLen <= cdData.count else { break }
            let nameData = cdData.subdata(in: nameStart..<(nameStart + nameLen))
            let rawName = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? ""

            // 解析 ZIP64 Extra Field (Header ID 0x0001) 以支持 >= 4 GiB 的 HD/4K 影片与归档偏移
            let extraStart = nameStart + nameLen
            let extraEnd = min(cdData.count, extraStart + extraLen)
            if uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                var ex = extraStart
                while ex + 4 <= extraEnd {
                    let headerID = readU16LE(cdData, at: ex)
                    let fieldSize = Int(readU16LE(cdData, at: ex + 2))
                    let fieldStart = ex + 4
                    let fieldEnd = min(extraEnd, fieldStart + fieldSize)
                    if headerID == 0x0001 {
                        var pos = fieldStart
                        if uncompSize == 0xFFFF_FFFF && pos + 8 <= fieldEnd {
                            uncompSize = readU64LE(cdData, at: pos)
                            pos += 8
                        }
                        if compSize == 0xFFFF_FFFF && pos + 8 <= fieldEnd {
                            compSize = readU64LE(cdData, at: pos)
                            pos += 8
                        }
                        if localOffset == 0xFFFF_FFFF && pos + 8 <= fieldEnd {
                            localOffset = readU64LE(cdData, at: pos)
                        }
                        break
                    }
                    ex = fieldStart + fieldSize
                }
            }

            cursor = nameStart + nameLen + extraLen + commentLen

            guard !rawName.isEmpty, !rawName.hasSuffix("/"), !rawName.contains("__MACOSX/") else { continue }
            let ext = URL(fileURLWithPath: rawName).pathExtension.lowercased()
            let isVideo = videoExtensions.contains(ext)
            let isSub = subtitleExtensions.contains(ext)
            if isVideo || isSub {
                entries.append(ArchiveMediaEntry(
                    id: rawName,
                    path: rawName,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    compressionMethod: method,
                    localHeaderOffset: localOffset,
                    isSubtitle: isSub,
                    isEncrypted: isEncrypted
                ))
            }
        }
        return entries
    }

    private static func extractZipEntry(
        _ entry: ArchiveMediaEntry,
        from url: URL,
        into directory: URL,
        usedNames: inout Set<String>
    ) throws -> URL {
        if entry.isEncrypted {
            throw PlayerError.unsupportedFeature(uiText("暂不支持加密 ZIP 压缩包直接播放", "Encrypted ZIP archives are not supported"))
        }
        guard entry.uncompressedSize <= maxSingleEntryOutputBytes else {
            throw PlayerError.unsupportedFeature(uiText("压缩包内单文件体积超过允许上限", "Archive entry exceeds maximum supported size"))
        }

        let destURL = makeSafeUniqueDestination(for: entry.path, in: directory, usedNames: &usedNames)
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()
        guard entry.localHeaderOffset + 30 <= fileSize else {
            throw PlayerError.loadFailed("ZIP local header offset out of bounds")
        }
        try fh.seek(toOffset: entry.localHeaderOffset)
        guard let header = try fh.read(upToCount: 30), header.count == 30,
              header[0] == 0x50, header[1] == 0x4B, header[2] == 0x03, header[3] == 0x04 else {
            throw PlayerError.loadFailed("Invalid ZIP local file header")
        }
        let localFlags = readU16LE(header, at: 6)
        if (localFlags & 0x0001) != 0 {
            throw PlayerError.unsupportedFeature(uiText("暂不支持加密 ZIP 压缩包直接播放", "Encrypted ZIP archives are not supported"))
        }
        let localNameLen = UInt64(readU16LE(header, at: 26))
        let localExtraLen = UInt64(readU16LE(header, at: 28))
        let dataOffset = entry.localHeaderOffset + 30 + localNameLen + localExtraLen
        guard dataOffset <= fileSize, entry.compressedSize <= fileSize - dataOffset else {
            throw PlayerError.loadFailed("Truncated ZIP archive entry payload")
        }
        try fh.seek(toOffset: dataOffset)

        FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destURL)
        var succeeded = false
        defer {
            try? outHandle.close()
            if !succeeded { try? FileManager.default.removeItem(at: destURL) }
        }

        let chunkSize = 256 * 1024
        if entry.compressionMethod == 0 {
            // Stored (uncompressed) streaming copy
            if entry.uncompressedSize > 0 && entry.compressedSize != entry.uncompressedSize {
                throw PlayerError.loadFailed("Corrupted ZIP stored entry size mismatch")
            }
            var remaining = entry.compressedSize
            while remaining > 0 {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                guard let chunk = try fh.read(upToCount: toRead), !chunk.isEmpty else {
                    throw PlayerError.loadFailed("Truncated ZIP stored entry")
                }
                try outHandle.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            succeeded = true
            return destURL
        } else if entry.compressionMethod == 8 {
            // Raw DEFLATE streaming decompression via Apple Compression framework
            let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { streamPtr.deallocate() }
            guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw PlayerError.loadFailed("Unable to initialize ZIP inflate stream")
            }
            defer { compression_stream_destroy(streamPtr) }

            let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { dstBuf.deallocate() }
            let outputCap: UInt64 = entry.uncompressedSize > 0
                ? min(entry.uncompressedSize, maxSingleEntryOutputBytes)
                : maxUndeclaredOutputBytes
            var remaining = entry.compressedSize
            var totalWritten: UInt64 = 0
            var didReachEnd = false

            while remaining > 0 {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                guard let chunk = try fh.read(upToCount: toRead), !chunk.isEmpty else {
                    throw PlayerError.loadFailed("Truncated ZIP deflate entry")
                }
                remaining -= UInt64(chunk.count)
                let flags: Int32 = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                try chunk.withUnsafeBytes { rawIn in
                    guard let inBase = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    streamPtr.pointee.src_ptr = inBase
                    streamPtr.pointee.src_size = chunk.count
                    while true {
                        streamPtr.pointee.dst_ptr = dstBuf
                        streamPtr.pointee.dst_size = chunkSize
                        let status = compression_stream_process(streamPtr, flags)
                        let produced = chunkSize - streamPtr.pointee.dst_size
                        if produced > 0 {
                            totalWritten &+= UInt64(produced)
                            if totalWritten > outputCap {
                                throw PlayerError.loadFailed("ZIP entry expanded beyond declared or permitted size")
                            }
                            try outHandle.write(contentsOf: Data(bytes: dstBuf, count: produced))
                        }
                        if status == COMPRESSION_STATUS_END {
                            didReachEnd = true
                            break
                        }
                        if status == COMPRESSION_STATUS_ERROR {
                            throw PlayerError.loadFailed("Corrupted or encrypted ZIP stream")
                        }
                        if streamPtr.pointee.src_size == 0 && produced == 0 { break }
                    }
                }
                if didReachEnd { break }
            }
            guard remaining == 0, didReachEnd else {
                throw PlayerError.loadFailed("Incomplete or truncated ZIP deflate stream")
            }
            if entry.uncompressedSize > 0 && totalWritten != entry.uncompressedSize {
                throw PlayerError.loadFailed("ZIP deflate output size does not match header")
            }
            succeeded = true
            return destURL
        }
        throw PlayerError.unsupportedFeature(uiText("不支持加密或非标准压缩算法的 ZIP 条目", "Unsupported or encrypted ZIP compression method"))
    }

    private static func readU16LE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readU64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readU32LE(data, at: offset))
        let hi = UInt64(readU32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    #if os(macOS)
    /// 异步排空标准输出并丢弃 stderr 的子进程运行器，彻底杜绝 pipe 缓冲区满导致的永久死锁。
    private static func runBsdtar(arguments: [String], captureStdout: Bool) throws -> (status: Int32, stdout: Data) {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/bsdtar") else {
            throw PlayerError.unsupportedFeature("bsdtar not available")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        proc.arguments = arguments
        proc.standardError = FileHandle.nullDevice

        var captured = Data()
        let group = DispatchGroup()
        var outPipe: Pipe?
        if captureStdout {
            let pipe = Pipe()
            outPipe = pipe
            proc.standardOutput = pipe
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                captured = pipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
        } else {
            proc.standardOutput = FileHandle.nullDevice
        }

        try proc.run()
        proc.waitUntilExit()
        group.wait()
        try? outPipe?.fileHandleForReading.close()
        return (proc.terminationStatus, captured)
    }

    private static func parseVerboseLineSize(_ line: String) -> UInt64 {
        // 标准 bsdtar -tvf 输出：`-rw-r--r--  0 owner group 1234567 Jan  1 12:00 filename`
        let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard tokens.count >= 6 else { return 0 }
        // 第 5 列（索引 4）为字节大小；兼容某些条目 owner/group 缺失时回退扫前几列数字
        if let size = UInt64(tokens[4]) { return size }
        for idx in 2..<min(tokens.count, 6) {
            if let size = UInt64(tokens[idx]), idx != 1 { return size }
        }
        return 0
    }

    private static func listExternalArchiveEntriesOnMac(_ url: URL) throws -> [ArchiveMediaEntry] {
        let archivePath = url.standardizedFileURL.path
        guard archivePath.hasPrefix("/") else {
            throw PlayerError.invalidMediaURL("Invalid local archive path")
        }
        let plainRes = try runBsdtar(arguments: ["-tf", archivePath], captureStdout: true)
        guard plainRes.status == 0 else {
            throw PlayerError.loadFailed(uiText("无法读取压缩包目录（可能已加密或损坏）", "Unable to list archive contents"))
        }
        let plainLines = (String(data: plainRes.stdout, encoding: .utf8) ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
            .filter { !$0.isEmpty }

        // 同步读取 -tvf 获取真实体积，以便自动选中最大正片而非 NCOP/Sample。
        var verboseSizes: [UInt64] = []
        if let verboseRes = try? runBsdtar(arguments: ["-tvf", archivePath], captureStdout: true),
           verboseRes.status == 0 {
            let verboseLines = (String(data: verboseRes.stdout, encoding: .utf8) ?? "")
                .components(separatedBy: .newlines)
                .filter { !$0.isEmpty }
            if verboseLines.count == plainLines.count {
                verboseSizes = verboseLines.map(parseVerboseLineSize)
            }
        }

        var entries: [ArchiveMediaEntry] = []
        for (idx, line) in plainLines.enumerated() {
            guard !line.hasSuffix("/"), !line.contains("__MACOSX/") else { continue }
            let ext = URL(fileURLWithPath: line).pathExtension.lowercased()
            let isVideo = videoExtensions.contains(ext)
            let isSub = subtitleExtensions.contains(ext)
            guard isVideo || isSub else { continue }
            let size = idx < verboseSizes.count ? verboseSizes[idx] : 0
            entries.append(ArchiveMediaEntry(
                id: line,
                path: line,
                compressedSize: 0,
                uncompressedSize: size,
                compressionMethod: 0,
                localHeaderOffset: 0,
                isSubtitle: isSub
            ))
        }
        return entries
    }

    /// 安全解压 RAR / 7z：绝不把不可信的条目路径作为 CLI 参数传给 bsdtar（彻底阻断参数注入 RCE 及 `[SubGroup]` glob 失败），
    /// 全部解压到隔离 staging 目录后再做严格 `resolvingSymlinksInPath` + 常规文件校验并只保留目标媒体和同名外挂字幕。
    private static func extractExternalArchiveOnMac(
        target: ArchiveMediaEntry,
        companionSubtitles: [ArchiveMediaEntry],
        from url: URL,
        into directory: URL,
        usedNames: inout Set<String>
    ) throws -> (videoURL: URL, subtitleURLs: [URL]) {
        let archivePath = url.standardizedFileURL.path
        guard archivePath.hasPrefix("/") else {
            throw PlayerError.invalidMediaURL("Invalid local archive path")
        }
        guard target.uncompressedSize <= maxSingleEntryOutputBytes else {
            throw PlayerError.unsupportedFeature(uiText("压缩包内单文件体积超过允许上限", "Archive entry exceeds maximum supported size"))
        }

        let staging = directory.appendingPathComponent(".staging-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let res = try runBsdtar(
            arguments: ["-xf", archivePath, "-C", staging.path, "--no-same-owner", "--no-same-permissions"],
            captureStdout: false
        )
        guard res.status == 0 else {
            throw PlayerError.loadFailed(uiText("解压压缩包媒体失败（可能已加密或损坏）", "Failed to extract media from archive"))
        }

        let stagingResolved = staging.resolvingSymlinksInPath().standardizedFileURL
        let stagingPrefix = stagingResolved.path.hasSuffix("/") ? stagingResolved.path : (stagingResolved.path + "/")

        func resolveVerifiedRegularFile(for entryPath: String) -> URL? {
            let trimmed = entryPath.hasPrefix("/") ? String(entryPath.drop(while: { $0 == "/" })) : entryPath
            let candidate = staging.appendingPathComponent(trimmed).standardizedFileURL
            guard let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true else {
                return nil
            }
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path.hasPrefix(stagingPrefix) else { return nil }
            return resolved
        }

        guard let stagedVideo = resolveVerifiedRegularFile(for: target.path) else {
            throw PlayerError.loadFailed("Extracted archive entry not found or unsafe")
        }
        let destVideo = makeSafeUniqueDestination(for: target.path, in: directory, usedNames: &usedNames)
        try FileManager.default.moveItem(at: stagedVideo, to: destVideo)

        var extractedSubs: [URL] = []
        for sub in companionSubtitles {
            if let stagedSub = resolveVerifiedRegularFile(for: sub.path) {
                let destSub = makeSafeUniqueDestination(for: sub.path, in: directory, usedNames: &usedNames)
                if (try? FileManager.default.moveItem(at: stagedSub, to: destSub)) != nil {
                    extractedSubs.append(destSub)
                }
            }
        }
        return (destVideo, extractedSubs)
    }
    #endif
}
