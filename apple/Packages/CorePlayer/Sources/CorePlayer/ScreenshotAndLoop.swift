import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// 截图输出格式。
public enum ScreenshotFormat: String, CaseIterable, Identifiable, Sendable, Codable {
    case png
    case jpg
    case webp

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .png: return "PNG"
        case .jpg: return "JPEG"
        case .webp: return "WebP"
        }
    }

    public var mpvFormatValue: String {
        switch self {
        case .png: return "png"
        case .jpg: return "jpg"
        case .webp: return "webp"
        }
    }

    public var utTypeIdentifier: CFString {
        switch self {
        case .png: return UTType.png.identifier as CFString
        case .jpg: return UTType.jpeg.identifier as CFString
        case .webp: return UTType.webP.identifier as CFString
        }
    }

    public var isEncodingSupported: Bool {
        guard let supported = CGImageDestinationCopyTypeIdentifiers() as? [String] else {
            return self != .webp
        }
        return supported.contains(utTypeIdentifier as String)
    }

    public var effectiveWritableFormat: ScreenshotFormat {
        isEncodingSupported ? self : .png
    }

    public static var writableCases: [ScreenshotFormat] {
        let supported = allCases.filter(\.isEncodingSupported)
        return supported.isEmpty ? [.png, .jpg] : supported
    }
}

/// 持久化截图偏好。
public struct ScreenshotPreferences: Equatable, Sendable, Codable {
    public var format: ScreenshotFormat = .png
    public var includeSubtitles: Bool = true
    public var copyToClipboard: Bool = true
    public var customDirectoryPath: String = ""

    public init() {}

    public static let persistenceKey = "Orbiray.screenshot.prefs.v1"

    public static func load(defaults: UserDefaults = .standard) -> ScreenshotPreferences {
        guard let data = defaults.data(forKey: persistenceKey),
              let decoded = try? JSONDecoder().decode(ScreenshotPreferences.self, from: data) else {
            return ScreenshotPreferences()
        }
        return decoded
    }

    public func save(defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.persistenceKey)
        }
    }

    public func resolvedDirectoryURL() -> URL {
        let trimmed = customDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        #if os(macOS)
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("Orbiray Screenshots", isDirectory: true)
        #elseif os(iOS)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Screenshots", isDirectory: true)
        #else
        return FileManager.default.temporaryDirectory.appendingPathComponent("OrbirayScreenshots", isDirectory: true)
        #endif
    }
}

public struct ScreenshotImageInfo: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let colorSpaceName: String?

    public init(width: Int, height: Int, bitsPerComponent: Int, colorSpaceName: String?) {
        self.width = width
        self.height = height
        self.bitsPerComponent = bitsPerComponent
        self.colorSpaceName = colorSpaceName
    }

    public init(image: CGImage) {
        self.width = image.width
        self.height = image.height
        self.bitsPerComponent = image.bitsPerComponent
        self.colorSpaceName = image.colorSpace?.name as String?
    }
}

public struct ScreenshotResult: Equatable, Sendable {
    public let fileURL: URL
    public let copiedToClipboard: Bool
    public let format: ScreenshotFormat
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let colorSpaceName: String?

    public init(
        fileURL: URL,
        copiedToClipboard: Bool,
        format: ScreenshotFormat,
        width: Int = 0,
        height: Int = 0,
        bitsPerComponent: Int = 0,
        colorSpaceName: String? = nil
    ) {
        self.fileURL = fileURL
        self.copiedToClipboard = copiedToClipboard
        self.format = format
        self.width = width
        self.height = height
        self.bitsPerComponent = bitsPerComponent
        self.colorSpaceName = colorSpaceName
    }

    /// 供播放器 OSD 展示的简短无损规格标签（如 `16-bit HDR PQ`、`16-bit P3`）。
    public var shortQualityBadge: String? {
        guard format == .png, bitsPerComponent > 0 else { return nil }
        let csLabel: String?
        if let name = colorSpaceName {
            if name == (CGColorSpace.itur_2100_PQ as String) {
                csLabel = "HDR PQ"
            } else if name == (CGColorSpace.itur_2100_HLG as String) {
                csLabel = "HDR HLG"
            } else if name == (CGColorSpace.displayP3 as String) {
                csLabel = "Display P3"
            } else if name == (CGColorSpace.itur_2020 as String) {
                csLabel = "BT.2020"
            } else if name == (CGColorSpace.itur_709 as String) {
                csLabel = "BT.709"
            } else {
                csLabel = nil
            }
        } else {
            csLabel = nil
        }
        if let csLabel {
            return "\(bitsPerComponent)-bit \(csLabel)"
        }
        return "\(bitsPerComponent)-bit"
    }
}

/// 播放循环模式（无循环 / 单曲循环 / 列表循环 / 随机播放）。
public enum PlaybackLoopMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case single
    case playlist
    case shuffle

    public var id: String { rawValue }

    public static let persistenceKey = "Orbiray.playback.loopMode.v1"

    public var displayName: String {
        switch self {
        case .none: return uiText("不循环", "Loop Off")
        case .single: return uiText("单集循环", "Loop One")
        case .playlist: return uiText("列表循环", "Loop Playlist")
        case .shuffle: return uiText("随机播放", "Shuffle")
        }
    }

    public var systemImage: String {
        switch self {
        case .none: return "repeat"
        case .single: return "repeat.1"
        case .playlist: return "repeat"
        case .shuffle: return "shuffle"
        }
    }

    public var next: PlaybackLoopMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .none }
        return all[(idx + 1) % all.count]
    }

    public static func load(defaults: UserDefaults = .standard) -> PlaybackLoopMode {
        guard let raw = defaults.string(forKey: persistenceKey),
              let mode = PlaybackLoopMode(rawValue: raw) else {
            return .none
        }
        return mode
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.persistenceKey)
    }
}

public enum ScreenshotImageHelper {
    public static func makeDestinationURL(
        in directory: URL,
        mediaName: String,
        timestampSeconds: Double,
        format: ScreenshotFormat
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trimmedInput = mediaName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBase: String
        if trimmedInput.isEmpty || trimmedInput == "/" || trimmedInput == "." || trimmedInput == ".." {
            rawBase = ""
        } else {
            rawBase = URL(fileURLWithPath: trimmedInput).deletingPathExtension().lastPathComponent
        }
        let cleanBase = rawBase
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." })
        let prefix = cleanBase.isEmpty ? "Orbiray" : String(cleanBase.prefix(48))
        let safeTimestamp = timestampSeconds.isFinite ? min(max(0, timestampSeconds), Double(Int.max / 2)) : 0
        let totalSec = Int(safeTimestamp)
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        let stamp = String(format: "%02dh%02dm%02ds", h, m, s)
        let uniq = String(UUID().uuidString.prefix(6)).lowercased()
        return directory.appendingPathComponent("\(prefix)_\(stamp)_\(uniq).\(format.fileExtension)")
    }

    private static let losslessNormalizationContext = CIContext(options: [
        .workingFormat: CIFormat.RGBAh,
        .workingColorSpace: NSNull(),
        .useSoftwareRenderer: false
    ])

    /// 根据 libmpv 的源色彩元数据与采集路径解析精确的 `CGColorSpace`，
    /// 避免使用未标注的 `DeviceRGB`，确保 PNG 写入标准 `cICP` 与 ICC 色彩配置。
    public static func resolveMPVColorSpace(
        primaries: String?,
        gamma: String?,
        colormatrix: String?,
        usedSoftwareCapture: Bool,
        flag: String = "video"
    ) -> CGColorSpace {
        let p = primaries?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let g = gamma?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let m = colormatrix?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let isHDRTransfer = g == "pq" || g == "st2084" || g == "hlg" || g == "arib-std-b67"
        let isDolbyVision = m == "dolbyvision"

        // gpu-next（sw=no）或 window 截图在 HDR/DoVi 下输出的是经色调映射后的 SDR 帧，绝不误标为 PQ/HLG。
        if !usedSoftwareCapture || flag == "window" {
            if isHDRTransfer || isDolbyVision {
                return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            }
            if p == "bt.709" || g == "bt.1886" || g == "bt.709" {
                return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }

        // software 采集（screenshot-sw=yes）直接输出未经色调映射与色域裁切的原始解码帧。
        if g == "pq" || g == "st2084" {
            return CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpace(name: CGColorSpace.itur_2020) ?? CGColorSpaceCreateDeviceRGB()
        }
        if g == "hlg" || g == "arib-std-b67" {
            return CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpace(name: CGColorSpace.itur_2020) ?? CGColorSpaceCreateDeviceRGB()
        }
        if p == "display-p3" {
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        }
        if p == "dci-p3" {
            return CGColorSpace(name: CGColorSpace.dcip3) ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        }
        if p == "bt.2020" {
            return CGColorSpace(name: CGColorSpace.itur_2020) ?? CGColorSpaceCreateDeviceRGB()
        }
        if p == "bt.709" || g == "bt.1886" || g == "bt.709" {
            return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        if g == "srgb" {
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// 根据 `CVPixelBuffer` 附件解析标准命名 `CGColorSpace`（优先标准 `cICP` 命名空间，保留 HDR PQ/HLG 与 Display P3/BT.2020）。
    public static func resolveCVPixelBufferColorSpace(_ pixelBuffer: CVPixelBuffer) -> CGColorSpace {
        let attachments = CVBufferCopyAttachments(pixelBuffer, .shouldPropagate) as? [String: Any] ?? [:]
        let prim = attachments[kCVImageBufferColorPrimariesKey as String] as? String
        let trc = attachments[kCVImageBufferTransferFunctionKey as String] as? String
        if let mapped = mapCVColorProperties(primaries: prim, transfer: trc) {
            return mapped
        }
        if let existing = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue(),
           existing.name != nil {
            return existing
        }
        return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// 根据 `CMFormatDescription` 扩展解析标准命名 `CGColorSpace`。
    public static func resolveFormatDescriptionColorSpace(_ formatDescription: CMFormatDescription) -> CGColorSpace? {
        let ext = CMFormatDescriptionGetExtensions(formatDescription) as? [String: Any] ?? [:]
        let prim = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let trc = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        return mapCVColorProperties(primaries: prim, transfer: trc)
    }

    private static func mapCVColorProperties(primaries: String?, transfer: String?) -> CGColorSpace? {
        if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
            return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        }
        if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
            return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        }
        if primaries == (kCVImageBufferColorPrimaries_P3_D65 as String) {
            return CGColorSpace(name: CGColorSpace.displayP3)
        }
        if primaries == (kCVImageBufferColorPrimaries_DCI_P3 as String) {
            return CGColorSpace(name: CGColorSpace.dcip3) ?? CGColorSpace(name: CGColorSpace.displayP3)
        }
        if primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) {
            return CGColorSpace(name: CGColorSpace.itur_2020)
        }
        if primaries == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
            || transfer == (kCVImageBufferTransferFunction_ITU_R_709_2 as String) {
            return CGColorSpace(name: CGColorSpace.itur_709)
        }
        if transfer == (kCVImageBufferTransferFunction_sRGB as String) {
            return CGColorSpace(name: CGColorSpace.sRGB)
        }
        return nil
    }

    /// 若图像为浮点分量（如 `AVAssetImageGenerator` 返回的 half-float）或缺失命名色彩空间，
    /// 则无色域重映射地转为标准 16-bit 整型 `RGBA16` 并补全有效命名 `CGColorSpace`，防止 PNG 编码丢弃色彩配置。
    public static func normalizeImageForLosslessOutput(
        _ image: CGImage,
        fallbackColorSpace: CGColorSpace? = nil
    ) -> CGImage {
        let isFloat = image.bitmapInfo.contains(.floatComponents)
        let hasNamedSpace = image.colorSpace?.name != nil
        if !isFloat && hasNamedSpace {
            return image
        }
        let targetSpace: CGColorSpace
        if let existing = image.colorSpace, existing.name != nil {
            targetSpace = existing
        } else if let fallbackColorSpace {
            targetSpace = fallbackColorSpace
        } else {
            targetSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        if !isFloat {
            return image.copy(colorSpace: targetSpace) ?? image
        }
        let ciImage = CIImage(cgImage: image)
        if let normalized = losslessNormalizationContext.createCGImage(
            ciImage,
            from: ciImage.extent,
            format: .RGBA16,
            colorSpace: targetSpace
        ) {
            return normalized
        }
        return image.copy(colorSpace: targetSpace) ?? image
    }

    public static func write(_ image: CGImage, to url: URL, format: ScreenshotFormat) throws {
        guard format.isEncodingSupported else {
            throw PlayerError.unsupportedFeature("Unsupported screenshot image format on this OS: \(format.displayName)")
        }
        let targetType = format.utTypeIdentifier
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, targetType, 1, nil) else {
            throw PlayerError.loadFailed("Unable to create screenshot image destination")
        }
        let preparedImage = format == .png ? normalizeImageForLosslessOutput(image) : image
        var props: [CFString: Any] = [:]
        if format == .jpg {
            props[kCGImageDestinationLossyCompressionQuality] = 0.95
        }
        CGImageDestinationAddImage(dest, preparedImage, props.isEmpty ? nil : props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw PlayerError.loadFailed("Failed to encode screenshot image")
        }
    }

    @MainActor
    @discardableResult
    public static func copyFileToClipboard(_ fileURL: URL) -> Bool {
        guard let rawData = try? Data(contentsOf: fileURL), !rawData.isEmpty else { return false }
        let ext = fileURL.pathExtension.lowercased()
        let utTypeIdentifier: String
        switch ext {
        case "png":
            utTypeIdentifier = UTType.png.identifier
        case "jpg", "jpeg":
            utTypeIdentifier = UTType.jpeg.identifier
        case "webp":
            utTypeIdentifier = UTType.webP.identifier
        default:
            utTypeIdentifier = UTType.png.identifier
        }
        #if os(macOS)
        // 直接写入原始无损文件字节（如 16-bit HDR PNG + cICP）与文件 URL，不经 NSImage/TIFF 有损重编码。
        let item = NSPasteboardItem()
        let pbType = ext == "png" ? NSPasteboard.PasteboardType.png : NSPasteboard.PasteboardType(utTypeIdentifier)
        item.setData(rawData, forType: pbType)
        item.setString(fileURL.absoluteString, forType: .fileURL)
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([item])
        #elseif os(iOS)
        // 直接写入原始无损文件字节，避免 UIImage 重编码丢失 16-bit 位深与 HDR 色彩配置。
        UIPasteboard.general.setData(rawData, forPasteboardType: utTypeIdentifier)
        return true
        #else
        return false
        #endif
    }
}
