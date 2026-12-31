import AVFoundation
import CoreMedia
import Foundation
#if os(tvOS)
import AVKit
import UIKit
#endif

/// 显示动态范围分类（用于 tvOS `AVDisplayCriteria` 自动匹配动态范围与刷新率）。
public enum DisplayDynamicRangeKind: String, Equatable, Sendable, Codable {
    case sdr
    case hlg
    case hdr10
    case dolbyVision
}

/// 跨平台纯函数解析结果：描述视频源的理想刷新率、分辨率与动态范围。
public struct DisplayMatchTarget: Equatable, Sendable {
    public let refreshRate: Float
    public let dynamicRange: DisplayDynamicRangeKind
    public let width: Int32
    public let height: Int32

    public init(
        refreshRate: Float,
        dynamicRange: DisplayDynamicRangeKind,
        width: Int32 = 3840,
        height: Int32 = 2160
    ) {
        self.refreshRate = refreshRate
        self.dynamicRange = dynamicRange
        self.width = max(16, width)
        self.height = max(16, height)
    }

    /// 构造标准 `CMVideoFormatDescription`（携带精确色域、传输函数与杜比视界 FourCC），
    /// 供 tvOS 17+ `AVDisplayCriteria(refreshRate:formatDescription:)` 切换 HDMI 模式。
    public func makeVideoFormatDescription() -> CMVideoFormatDescription? {
        let codecType: CMVideoCodecType = (dynamicRange == .dolbyVision)
            ? kCMVideoCodecType_DolbyVisionHEVC
            : kCMVideoCodecType_HEVC

        var extensions: [CFString: Any] = [:]
        switch dynamicRange {
        case .sdr:
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case .hlg:
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        case .hdr10, .dolbyVision:
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        }

        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr else { return nil }
        return desc
    }
}

/// tvOS 自动匹配帧率与动态范围设置。
public enum TVDisplayMatchSettings {
    public static let enabledKey = "Orbiray.tv.matchDisplayCriteria"

    public static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
        }
    }
}

/// 帧率归一化与动态范围映射纯策略（可在 macOS 单元测试直接校验）。
public enum TVDisplayCriteriaPolicy {
    /// 将探测到的视频帧率吸附到标准电影/电视帧率（23.976 / 24 / 25 / 29.97 / 30 / 50 / 59.94 / 60 Hz）。
    public static func normalizedRefreshRate(from rawFPS: Double) -> Float? {
        guard rawFPS.isFinite, rawFPS >= 15, rawFPS <= 125 else { return nil }
        let standards: [Double] = [
            24000.0 / 1001.0, // 23.976
            24.0,
            25.0,
            30000.0 / 1001.0, // 29.97
            30.0,
            50.0,
            60000.0 / 1001.0, // 59.94
            60.0
        ]
        for std in standards {
            if abs(rawFPS - std) / std < 0.004 {
                return Float(std)
            }
        }
        return Float(rawFPS)
    }

    public static func resolve(
        fps: Double,
        primaries: String?,
        gamma: String?,
        dolbyVisionProfile: Int?,
        width: Int32 = 3840,
        height: Int32 = 2160
    ) -> DisplayMatchTarget? {
        guard let rate = normalizedRefreshRate(from: fps) else { return nil }
        let p = (primaries ?? "").lowercased()
        let g = (gamma ?? "").lowercased()
        let dynamicRange: DisplayDynamicRangeKind
        if let profile = dolbyVisionProfile, profile > 0 {
            dynamicRange = .dolbyVision
        } else if g == "pq" || g == "st2084" || g == "smpte-st-2084" {
            dynamicRange = .hdr10
        } else if g == "hlg" || g == "arib-std-b67" {
            dynamicRange = .hlg
        } else if p.contains("2020") && (g.contains("pq") || g.contains("2084")) {
            dynamicRange = .hdr10
        } else {
            dynamicRange = .sdr
        }
        return DisplayMatchTarget(refreshRate: rate, dynamicRange: dynamicRange, width: width, height: height)
    }
}

/// tvOS `AVDisplayManager.preferredDisplayCriteria` 协调器：
/// - 播放开始或视频流重配置时自动匹配 HDMI 帧率（23.976/24/25/50/59.94/60Hz）与动态范围（SDR/HLG/HDR10/Dolby Vision）；
/// - 停止播放或退出播放器时立即重置为 `nil`，让系统 UI 恢复默认显示模式。
@MainActor
public final class TVDisplayCriteriaManager {
    public static let shared = TVDisplayCriteriaManager()

    public private(set) var lastAppliedTarget: DisplayMatchTarget?

    private init() {}

    #if os(tvOS)
    private var applyTask: Task<Void, Never>?
    private var applyRevision: UInt64 = 0

    private var activeDisplayManager: AVDisplayManager? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        return keyWindow?.avDisplayManager
    }

    public func apply(target: DisplayMatchTarget) {
        applyTask?.cancel()
        applyTask = nil
        applyRevision &+= 1
        guard TVDisplayMatchSettings.isEnabled else {
            reset()
            return
        }
        guard let manager = activeDisplayManager else { return }
        guard let desc = target.makeVideoFormatDescription() else { return }
        let criteria = AVDisplayCriteria(refreshRate: target.refreshRate, formatDescription: desc)
        manager.preferredDisplayCriteria = criteria
        lastAppliedTarget = target
    }

    public func applyFromAVPlayerItem(_ item: AVPlayerItem?) {
        applyTask?.cancel()
        applyTask = nil
        applyRevision &+= 1
        guard TVDisplayMatchSettings.isEnabled, let item else { return }
        let capturedRev = applyRevision
        applyTask = Task { @MainActor [weak self, weak item] in
            guard let self, let item else { return }
            guard let videoTrack = try? await item.asset.loadTracks(withMediaType: .video).first else { return }
            let fps = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
            let formats = (try? await videoTrack.load(.formatDescriptions)) ?? []
            guard !Task.isCancelled,
                  self.applyRevision == capturedRev,
                  TVDisplayMatchSettings.isEnabled,
                  let rate = TVDisplayCriteriaPolicy.normalizedRefreshRate(from: Double(fps)),
                  let format = formats.first,
                  let manager = self.activeDisplayManager else { return }
            let criteria = AVDisplayCriteria(refreshRate: rate, formatDescription: format)
            manager.preferredDisplayCriteria = criteria
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            let subType = CMFormatDescriptionGetMediaSubType(format)
            let transfer = CMFormatDescriptionGetExtension(
                format,
                extensionKey: kCMFormatDescriptionExtension_TransferFunction
            ) as? String
            let range: DisplayDynamicRangeKind
            if subType == kCMVideoCodecType_DolbyVisionHEVC {
                range = .dolbyVision
            } else if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                range = .hdr10
            } else if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                range = .hlg
            } else {
                range = .sdr
            }
            self.lastAppliedTarget = DisplayMatchTarget(
                refreshRate: rate,
                dynamicRange: range,
                width: dims.width,
                height: dims.height
            )
        }
    }

    public func reset() {
        applyTask?.cancel()
        applyTask = nil
        applyRevision &+= 1
        activeDisplayManager?.preferredDisplayCriteria = nil
        lastAppliedTarget = nil
    }
    #else
    public func apply(target: DisplayMatchTarget) {
        lastAppliedTarget = TVDisplayMatchSettings.isEnabled ? target : nil
    }

    public func applyFromAVPlayerItem(_ item: AVPlayerItem?) {
        _ = item
    }

    public func reset() {
        lastAppliedTarget = nil
    }
    #endif
}
