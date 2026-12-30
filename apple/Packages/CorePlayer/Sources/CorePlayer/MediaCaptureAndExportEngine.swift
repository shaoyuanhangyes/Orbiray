@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 故事板 / 缩略图拼图（Contact Sheet）

public enum StoryboardGridLayout: String, CaseIterable, Identifiable, Sendable, Codable {
    case grid3x3 = "3x3"
    case grid4x4 = "4x4"
    case grid4x5 = "4x5"
    case grid5x5 = "5x5"

    public var id: String { rawValue }

    public var columns: Int {
        switch self {
        case .grid3x3: return 3
        case .grid4x4, .grid4x5: return 4
        case .grid5x5: return 5
        }
    }

    public var rows: Int {
        switch self {
        case .grid3x3: return 3
        case .grid4x4: return 4
        case .grid4x5, .grid5x5: return 5
        }
    }

    public var totalFrames: Int { columns * rows }

    public var displayName: String {
        switch self {
        case .grid3x3: return "3 × 3 (9 帧)"
        case .grid4x4: return "4 × 4 (16 帧)"
        case .grid4x5: return "4 × 5 (20 帧)"
        case .grid5x5: return "5 × 5 (25 帧)"
        }
    }
}

public struct StoryboardOptions: Equatable, Sendable {
    public var layout: StoryboardGridLayout
    public var tileWidth: Int
    public var includeHeader: Bool
    public var includeTimestamps: Bool

    public init(
        layout: StoryboardGridLayout = .grid4x4,
        tileWidth: Int = 320,
        includeHeader: Bool = true,
        includeTimestamps: Bool = true
    ) {
        self.layout = layout
        self.tileWidth = min(max(tileWidth, 160), 640)
        self.includeHeader = includeHeader
        self.includeTimestamps = includeTimestamps
    }
}

public enum StoryboardGenerator {
    /// 生成整片缩略图故事板拼图（支持 MP4/MOV 与 MKV 等多容器本地文件，输出无损 PNG）。
    public static func generate(
        from mediaURL: URL,
        title: String,
        duration: Double,
        options: StoryboardOptions = StoryboardOptions(),
        outputDirectory: URL,
        thumbnailGenerator: VideoThumbnailGenerator? = nil
    ) async throws -> URL {
        guard mediaURL.isFileURL else {
            throw PlayerError.unsupportedFeature(uiText("故事板拼图目前支持本地或已离线缓存的视频文件", "Storyboard contact sheet requires a local or offline-cached video file"))
        }
        let resolvedDuration: Double
        if duration.isFinite && duration > 0.5 {
            resolvedDuration = duration
        } else {
            let asset = AVURLAsset(url: mediaURL)
            let loaded = (try? await asset.load(.duration).seconds) ?? 0
            resolvedDuration = (loaded.isFinite && loaded > 0.5) ? loaded : 10.0
        }

        let count = options.layout.totalFrames
        let step = resolvedDuration / Double(count + 1)
        let tileW = options.tileWidth
        let tileH = max(90, Int((Double(tileW) * 9.0 / 16.0).rounded()))
        let thumbGen = thumbnailGenerator ?? VideoThumbnailGenerator(maxEntries: count + 4)

        var tiles: [(time: Double, image: CGImage)] = []
        tiles.reserveCapacity(count)
        let isAVNative = ["mp4", "mov", "m4v"].contains(mediaURL.pathExtension.lowercased())
        let avGenerator: AVAssetImageGenerator? = isAVNative ? {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: mediaURL))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: tileW * 2, height: tileH * 2)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            return gen
        }() : nil

        for idx in 1...count {
            try Task.checkCancellation()
            let t = min(max(0.05, step * Double(idx)), max(0.05, resolvedDuration - 0.1))
            var frame: CGImage?
            if let avGenerator {
                let cm = CMTime(seconds: t, preferredTimescale: 600)
                frame = try? await withCheckedThrowingContinuation { cont in
                    avGenerator.generateCGImageAsynchronously(for: cm) { img, _, err in
                        if let img { cont.resume(returning: img) }
                        else { cont.resume(throwing: err ?? PlayerError.loadFailed("frame failed")) }
                    }
                }
            }
            if frame == nil {
                frame = await thumbGen.exactThumbnail(for: mediaURL, at: t, maxSize: CGSize(width: tileW, height: tileH), exactSeek: false)
            }
            if let frame {
                tiles.append((t, frame))
            }
        }
        guard !tiles.isEmpty else {
            throw PlayerError.loadFailed(uiText("无法从该视频抽取缩略图帧", "Unable to extract storyboard frames from video"))
        }

        let composite = try compositeGrid(
            tiles: tiles,
            title: title.isEmpty ? mediaURL.lastPathComponent : title,
            duration: resolvedDuration,
            options: options,
            tileWidth: tileW,
            tileHeight: tileH
        )
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let stem = mediaURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .prefix(40)
        let uniq = String(UUID().uuidString.prefix(6)).lowercased()
        let outURL = outputDirectory.appendingPathComponent("\(stem)_storyboard_\(options.layout.rawValue)_\(uniq).png")
        try ScreenshotImageHelper.write(composite, to: outURL, format: .png)
        return outURL
    }

    public static func compositeGrid(
        tiles: [(time: Double, image: CGImage)],
        title: String,
        duration: Double,
        options: StoryboardOptions,
        tileWidth: Int,
        tileHeight: Int
    ) throws -> CGImage {
        let cols = options.layout.columns
        let rows = options.layout.rows
        let padding = 14
        let gap = 10
        let headerH = options.includeHeader ? 54 : 0
        let canvasW = padding * 2 + cols * tileWidth + (cols - 1) * gap
        let canvasH = padding * 2 + headerH + rows * tileHeight + (rows - 1) * gap

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw PlayerError.loadFailed("Unable to allocate storyboard canvas")
        }

        // 深色影院背景
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.08, 0.085, 0.10, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        // 顶部标题信息条（使用纯 CoreGraphics 绘制标题条背景与简洁分隔线；时间角标用矢量胶囊背景+CoreText）
        if options.includeHeader {
            let headerRect = CGRect(x: padding, y: canvasH - padding - headerH + 8, width: canvasW - padding * 2, height: headerH - 12)
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.14, 0.15, 0.18, 1.0])!)
            ctx.fill(headerRect)
            drawText(
                "\(title)   ·   \(formatHMS(duration))   ·   \(options.layout.rawValue)",
                in: ctx,
                rect: headerRect.insetBy(dx: 14, dy: 8),
                fontSize: 16,
                color: CGColor(colorSpace: cs, components: [0.95, 0.96, 0.98, 1.0])!
            )
        }

        for (idx, tile) in tiles.prefix(cols * rows).enumerated() {
            let col = idx % cols
            let row = idx / cols
            let x = padding + col * (tileWidth + gap)
            let yFromTop = padding + headerH + row * (tileHeight + gap)
            let y = canvasH - yFromTop - tileHeight
            let tileRect = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)

            // 等比铺满绘制
            ctx.saveGState()
            ctx.clip(to: tileRect)
            let imgAspect = Double(tile.image.width) / max(1.0, Double(tile.image.height))
            let boxAspect = Double(tileWidth) / max(1.0, Double(tileHeight))
            let drawRect: CGRect
            if imgAspect > boxAspect {
                let drawW = CGFloat(Double(tileHeight) * imgAspect)
                drawRect = CGRect(x: tileRect.midX - drawW / 2, y: tileRect.minY, width: drawW, height: tileRect.height)
            } else {
                let drawH = CGFloat(Double(tileWidth) / imgAspect)
                drawRect = CGRect(x: tileRect.minX, y: tileRect.midY - drawH / 2, width: tileRect.width, height: drawH)
            }
            ctx.interpolationQuality = .high
            ctx.draw(tile.image, in: drawRect)
            ctx.restoreGState()

            // 边框与右下角时间戳胶囊
            ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.18])!)
            ctx.setLineWidth(1)
            ctx.stroke(tileRect)

            if options.includeTimestamps {
                let stamp = formatHMS(tile.time)
                let badgeW: CGFloat = 76
                let badgeH: CGFloat = 20
                let badgeRect = CGRect(x: tileRect.maxX - badgeW - 6, y: tileRect.minY + 6, width: badgeW, height: badgeH)
                ctx.setFillColor(CGColor(colorSpace: cs, components: [0, 0, 0, 0.72])!)
                ctx.fill(badgeRect)
                drawText(
                    stamp,
                    in: ctx,
                    rect: badgeRect.insetBy(dx: 6, dy: 2),
                    fontSize: 12,
                    color: CGColor(colorSpace: cs, components: [1, 1, 1, 0.96])!
                )
            }
        }

        guard let out = ctx.makeImage() else {
            throw PlayerError.loadFailed("Failed to finalize storyboard image")
        }
        return out
    }

    private static func drawText(_ text: String, in ctx: CGContext, rect: CGRect, fontSize: CGFloat, color: CGColor) {
        guard rect.width > 4, rect.height > 4 else { return }
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, fontSize, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary) else { return }
        let fullLine = CTLineCreateWithAttributedString(attrStr)
        let line: CTLine
        if CTLineGetTypographicBounds(fullLine, nil, nil, nil) > Double(rect.width),
           let ellipsisAttr = CFAttributedStringCreate(kCFAllocatorDefault, "…" as CFString, attrs as CFDictionary),
           let truncated = CTLineCreateTruncatedLine(fullLine, Double(rect.width), .end, CTLineCreateWithAttributedString(ellipsisAttr)) {
            line = truncated
        } else {
            line = fullLine
        }
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: rect.minX, y: rect.minY + max(2, (rect.height - fontSize) * 0.5))
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func formatHMS(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - 片段无损裁剪、音频提取与动态 GIF 导出

public enum MediaClipExportKind: String, CaseIterable, Identifiable, Sendable {
    case videoClip
    case audioOnly
    case animatedGIF

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .videoClip: return uiText("无损裁剪视频片段 (MP4)", "Trim Video Clip (MP4)")
        case .audioOnly: return uiText("提取音频片段 (M4A)", "Extract Audio (M4A)")
        case .animatedGIF: return uiText("导出动态图 (GIF)", "Export Animated GIF")
        }
    }
}

public enum MediaClipExporter {
    /// 裁剪 `[startTime, endTime]` 视频片段（优先无损透传 `Passthrough`，不兼容时回退高质量重编码）或提取 M4A 音频。
    public static func exportClip(
        from mediaURL: URL,
        startTime: Double,
        endTime: Double,
        audioOnly: Bool,
        outputDirectory: URL
    ) async throws -> URL {
        guard mediaURL.isFileURL else {
            throw PlayerError.unsupportedFeature(uiText("片段裁剪与音频提取仅支持本地或已缓存文件", "Clip trim and audio extraction require a local file"))
        }
        let s = max(0, startTime.isFinite ? startTime : 0)
        let e = max(s + 0.25, endTime.isFinite ? endTime : s + 5.0)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let asset = AVURLAsset(url: mediaURL)
        let isPlayable = (try? await asset.load(.isPlayable)) ?? false
        guard isPlayable else {
            throw PlayerError.unsupportedFeature(uiText("当前容器不支持原生无损裁剪，可改用 GIF 导出或转为 MP4/MOV", "Native clip trim requires an AVFoundation-readable container (MP4/MOV/M4V)"))
        }

        let stem = mediaURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .prefix(36)
        let uniq = String(UUID().uuidString.prefix(6)).lowercased()
        let ext = audioOnly ? "m4a" : "mp4"
        let outURL = outputDirectory.appendingPathComponent("\(stem)_\(Int(s))s-\(Int(e))s_\(uniq).\(ext)")
        try? FileManager.default.removeItem(at: outURL)

        let timeRange = CMTimeRange(
            start: CMTime(seconds: s, preferredTimescale: 600),
            end: CMTime(seconds: e, preferredTimescale: 600)
        )
        let presets = audioOnly
            ? [AVAssetExportPresetAppleM4A]
            : [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        let fileType: AVFileType = audioOnly ? .m4a : .mp4

        var lastError: Error?
        for preset in presets {
            try Task.checkCancellation()
            guard let session = AVAssetExportSession(asset: asset, presetName: preset),
                  session.supportedFileTypes.contains(fileType) else {
                continue
            }
            try? FileManager.default.removeItem(at: outURL)
            session.outputURL = outURL
            session.outputFileType = fileType
            session.timeRange = timeRange
            session.shouldOptimizeForNetworkUse = true
            await withTaskCancellationHandler {
                await session.export()
            } onCancel: {
                session.cancelExport()
            }
            if Task.isCancelled || session.status == .cancelled {
                try? FileManager.default.removeItem(at: outURL)
                throw CancellationError()
            }
            if session.status == .completed && FileManager.default.fileExists(atPath: outURL.path) {
                return outURL
            }
            lastError = session.error
        }
        throw lastError ?? PlayerError.loadFailed(uiText("片段导出失败", "Clip export failed"))
    }

    /// 导出 `[startTime, endTime]` 为标准动态 GIF（基于 Apple ImageIO 逐帧流式编码，支持 MP4/MOV 与 MKV 精确逐帧抽帧）。
    public static func exportAnimatedGIF(
        from mediaURL: URL,
        startTime: Double,
        endTime: Double,
        fps: Int = 10,
        maxWidth: Int = 480,
        outputDirectory: URL,
        thumbnailGenerator: VideoThumbnailGenerator? = nil
    ) async throws -> URL {
        guard mediaURL.isFileURL else {
            throw PlayerError.unsupportedFeature(uiText("导出动态 GIF 需要本地或已离线缓存文件", "GIF export requires a local or offline-cached video file"))
        }
        let s = max(0, startTime.isFinite ? startTime : 0)
        let safeEnd = endTime.isFinite ? endTime : (s + 5.0)
        let clampedSpan = min(max(0.4, safeEnd - s), 15.0)
        let clampedFPS = min(max(fps, 5), 15)
        let clampedWidth = min(max(maxWidth, 240), 800)
        let frameCount = max(2, Int((clampedSpan * Double(clampedFPS)).rounded()))
        let frameDelay = 1.0 / Double(clampedFPS)

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let stem = mediaURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .prefix(36)
        let uniq = String(UUID().uuidString.prefix(6)).lowercased()
        let outURL = outputDirectory.appendingPathComponent("\(stem)_\(Int(s))s_\(uniq).gif")

        let isAVNative = ["mp4", "mov", "m4v"].contains(mediaURL.pathExtension.lowercased())
        let avGen: AVAssetImageGenerator? = isAVNative ? {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: mediaURL))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: clampedWidth, height: clampedWidth)
            gen.requestedTimeToleranceBefore = CMTime(seconds: frameDelay * 0.4, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: frameDelay * 0.4, preferredTimescale: 600)
            return gen
        }() : nil
        let thumbGen = thumbnailGenerator ?? VideoThumbnailGenerator(maxEntries: 8)
        let maxSize = CGSize(width: clampedWidth, height: max(135, Int(Double(clampedWidth) * 9.0 / 16.0)))

        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else {
            throw PlayerError.loadFailed("Unable to create GIF destination")
        }
        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
                kCGImagePropertyGIFDelayTime: frameDelay
            ]
        ]

        var writtenFrames = 0
        do {
            for i in 0..<frameCount {
                try Task.checkCancellation()
                let t = s + Double(i) * frameDelay
                var cg: CGImage?
                if let avGen {
                    let cm = CMTime(seconds: t, preferredTimescale: 600)
                    cg = try? await withCheckedThrowingContinuation { cont in
                        avGen.generateCGImageAsynchronously(for: cm) { img, _, err in
                            if let img { cont.resume(returning: img) }
                            else { cont.resume(throwing: err ?? PlayerError.loadFailed("gif frame failed")) }
                        }
                    }
                }
                if cg == nil {
                    cg = await thumbGen.exactThumbnail(for: mediaURL, at: t, maxSize: maxSize, exactSeek: true)
                }
                if let cg {
                    CGImageDestinationAddImage(dest, cg, frameProps as CFDictionary)
                    writtenFrames += 1
                }
            }
            guard writtenFrames > 0 else {
                throw PlayerError.loadFailed(uiText("无法抽取用于生成 GIF 的视频帧", "Unable to extract video frames for GIF"))
            }
            guard CGImageDestinationFinalize(dest) else {
                throw PlayerError.loadFailed("Failed to finalize GIF file")
            }
            return outURL
        } catch {
            try? FileManager.default.removeItem(at: outURL)
            throw error
        }
    }

    public static func encodeGIF(frames: [CGImage], frameDelay: Double, to url: URL) throws {
        guard !frames.isEmpty else {
            throw PlayerError.loadFailed("No frames to encode as GIF")
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else {
            throw PlayerError.loadFailed("Unable to create GIF destination")
        }
        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
                kCGImagePropertyGIFDelayTime: frameDelay
            ]
        ]
        for frame in frames {
            CGImageDestinationAddImage(dest, frame, frameProps as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else {
            throw PlayerError.loadFailed("Failed to finalize GIF file")
        }
    }
}

// MARK: - 远程媒体服务器缩略图（Plex BIF / Jellyfin & Emby Trickplay）与场景浏览器

public protocol RemoteVideoThumbnailProvider: Sendable {
    func thumbnail(at seconds: Double) async -> CGImage?
}

/// 标准 Roku / Plex `.bif` 二进制缩略图索引解析器（零外部依赖）。
public struct BIFIndex: Sendable {
    public struct Entry: Equatable, Sendable {
        public let timestampSeconds: Double
        public let offset: Int
        public let length: Int
    }

    public let data: Data
    public let entries: [Entry]
    public let timestampMultiplierMs: UInt32

    private static let magic: [UInt8] = [0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A]

    public init?(data: Data) {
        guard data.count >= 64, data.starts(with: Self.magic) else { return nil }
        let frameCount = Int(Self.readU32LE(data, at: 12))
        let rawMultiplier = Self.readU32LE(data, at: 16)
        let multiplier = rawMultiplier == 0 ? 1000 : rawMultiplier
        guard frameCount > 0, frameCount <= 100_000 else { return nil }
        let indexTableBytes = (frameCount + 1) * 8
        guard 64 + indexTableBytes <= data.count else { return nil }

        var rawEntries: [(ts: UInt32, offset: Int)] = []
        rawEntries.reserveCapacity(frameCount + 1)
        for i in 0...frameCount {
            let base = 64 + i * 8
            let ts = Self.readU32LE(data, at: base)
            let off = Int(Self.readU32LE(data, at: base + 4))
            rawEntries.append((ts, off))
        }

        var parsed: [Entry] = []
        parsed.reserveCapacity(frameCount)
        for i in 0..<frameCount {
            let cur = rawEntries[i]
            let next = rawEntries[i + 1]
            guard cur.ts != 0xFFFF_FFFF,
                  cur.offset >= 64 + indexTableBytes,
                  next.offset > cur.offset,
                  next.offset <= data.count else { continue }
            let sec = Double(cur.ts) * Double(multiplier) / 1000.0
            parsed.append(Entry(timestampSeconds: sec, offset: cur.offset, length: next.offset - cur.offset))
        }
        guard !parsed.isEmpty else { return nil }
        parsed.sort { $0.timestampSeconds < $1.timestampSeconds }
        self.data = data
        self.entries = parsed
        self.timestampMultiplierMs = multiplier
    }

    public func image(at seconds: Double) -> CGImage? {
        guard !entries.isEmpty else { return nil }
        let target = max(0, seconds.isFinite ? seconds : 0)
        // 二分查找最近时间戳
        var lo = 0
        var hi = entries.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if entries[mid].timestampSeconds <= target {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let entry = entries[lo]
        let start = data.startIndex + entry.offset
        let end = start + entry.length
        guard start >= data.startIndex, end <= data.endIndex else { return nil }
        let slice = data.subdata(in: start..<end)
        guard let src = CGImageSourceCreateWithData(slice as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}

/// Jellyfin / Emby Trickplay 雪碧图（Tile Sprite）解析与裁剪器。
public actor TrickplaySpriteThumbnailProvider: RemoteVideoThumbnailProvider {
    public struct Spec: Equatable, Sendable {
        public let baseURL: URL
        public let itemID: String
        public let width: Int
        public let height: Int
        public let tileWidth: Int
        public let tileHeight: Int
        public let intervalMs: Int
        public let headers: [String: String]

        public init(
            baseURL: URL,
            itemID: String,
            width: Int = 320,
            height: Int = 180,
            tileWidth: Int = 10,
            tileHeight: Int = 10,
            intervalMs: Int = 10_000,
            headers: [String: String] = [:]
        ) {
            self.baseURL = baseURL
            self.itemID = itemID
            self.width = min(max(32, width), 1920)
            self.height = min(max(18, height), 1080)
            self.tileWidth = min(max(1, tileWidth), 64)
            self.tileHeight = min(max(1, tileHeight), 64)
            self.intervalMs = max(1000, intervalMs)
            self.headers = headers
        }
    }

    private let spec: Spec
    private let session: URLSession
    private var sheetCache: [Int: CGImage] = [:]
    private var sheetOrder: [Int] = []
    private var inFlightSheets: [Int: Task<CGImage?, Never>] = [:]

    public init(spec: Spec, session: URLSession = .shared) {
        self.spec = spec
        self.session = session
    }

    public func thumbnail(at seconds: Double) async -> CGImage? {
        guard seconds.isFinite && seconds >= 0 && seconds <= 1_000_000 else { return nil }
        let rawIndex = (seconds * 1000.0) / Double(spec.intervalMs)
        guard rawIndex.isFinite && rawIndex >= 0 && rawIndex < Double(Int.max / 2) else { return nil }
        let frameIndex = Int(rawIndex)
        let tilesPerSheet = spec.tileWidth * spec.tileHeight
        let sheetIndex = frameIndex / tilesPerSheet
        let indexInSheet = frameIndex % tilesPerSheet
        let row = indexInSheet / spec.tileWidth
        let col = indexInSheet % spec.tileWidth

        guard let sheet = await loadSheet(index: sheetIndex) else { return nil }
        // 按服务端实际返回雪碧图尺寸均分瓦片，避免 4:3 或竖屏视频按默认 180 高度误裁相邻行。
        let tileW = max(1, sheet.width / spec.tileWidth)
        let tileH = max(1, sheet.height / spec.tileHeight)
        let rect = CGRect(x: col * tileW, y: row * tileH, width: tileW, height: tileH)
        return sheet.cropping(to: rect)
    }

    private func loadSheet(index: Int) async -> CGImage? {
        if let cached = sheetCache[index] { return cached }
        if let pending = inFlightSheets[index] {
            return await pending.value
        }
        let tileURL = spec.baseURL
            .appendingPathComponent("Videos")
            .appendingPathComponent(spec.itemID)
            .appendingPathComponent("Trickplay")
            .appendingPathComponent("\(spec.width)")
            .appendingPathComponent("\(index).jpg")
        var req = URLRequest(url: tileURL)
        req.timeoutInterval = 10
        for (k, v) in spec.headers { req.setValue(v, forHTTPHeaderField: k) }
        let session = self.session
        let task = Task<CGImage?, Never> {
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return nil
            }
            return img
        }
        inFlightSheets[index] = task
        let img = await task.value
        inFlightSheets.removeValue(forKey: index)
        guard let img else { return nil }
        sheetCache[index] = img
        sheetOrder.removeAll { $0 == index }
        sheetOrder.append(index)
        if sheetOrder.count > 8, let oldest = sheetOrder.first {
            sheetOrder.removeFirst()
            sheetCache.removeValue(forKey: oldest)
        }
        return img
    }
}

/// Plex / Emby 远程 `.bif` 缩略图提供器（去重并发拉取，取消或瞬时失败后允许自动重试）。
public actor RemoteBIFThumbnailProvider: RemoteVideoThumbnailProvider {
    private let bifURL: URL
    private let headers: [String: String]
    private let session: URLSession
    private var loadedIndex: BIFIndex?
    private var inFlightLoad: Task<BIFIndex?, Never>?

    public init(bifURL: URL, headers: [String: String] = [:], session: URLSession = .shared) {
        self.bifURL = bifURL
        self.headers = headers
        self.session = session
    }

    public init(preloadedIndex: BIFIndex) {
        self.bifURL = URL(fileURLWithPath: "/dev/null")
        self.headers = [:]
        self.session = .shared
        self.loadedIndex = preloadedIndex
    }

    public func thumbnail(at seconds: Double) async -> CGImage? {
        if let loadedIndex {
            return loadedIndex.image(at: seconds)
        }
        let task: Task<BIFIndex?, Never>
        if let existing = inFlightLoad {
            task = existing
        } else {
            var req = URLRequest(url: bifURL)
            req.timeoutInterval = 15
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let session = self.session
            let created = Task<BIFIndex?, Never> {
                guard let (data, resp) = try? await session.data(for: req),
                      let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      data.count <= 32 * 1024 * 1024 else {
                    return nil
                }
                return BIFIndex(data: data)
            }
            inFlightLoad = created
            task = created
        }
        let parsed = await task.value
        inFlightLoad = nil
        if let parsed {
            loadedIndex = parsed
            return parsed.image(at: seconds)
        }
        return nil
    }
}

/// 场景浏览器缩略图条目。
public struct SceneThumbnailItem: Identifiable, Sendable {
    public let id: Int
    public let timestamp: Double
    public let image: CGImage?

    public init(id: Int, timestamp: Double, image: CGImage?) {
        self.id = id
        self.timestamp = timestamp
        self.image = image
    }
}
