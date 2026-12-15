import Foundation

public enum PlayerBackendType: String, Sendable, Equatable, CaseIterable {
    /// 默认：全格式、ASS 特效字幕、滤镜、HDR 映射（需通过 LGPL 动态库门禁后链接）
    case mpv
    /// 补充：Apple 原生播放引擎（支持本地直放、原生杜比视界与音频能力路由）
    case avPlayer
}

public enum PlayerState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case playing
    case paused
    case buffering
    case ended
    case failed(String)

    public var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }
}

public enum MediaTrackKind: String, Sendable, Equatable {
    case audio
    case subtitle
}

public struct MediaTrack: Identifiable, Equatable, Sendable {
    public let id: Int
    public let kind: MediaTrackKind
    public let title: String
    public let language: String?
    public let codec: String?
    public let isDefault: Bool
    public var isSelected: Bool

    public init(
        id: Int,
        kind: MediaTrackKind,
        title: String,
        language: String? = nil,
        codec: String? = nil,
        isDefault: Bool = false,
        isSelected: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.language = language
        self.codec = codec
        self.isDefault = isDefault
        self.isSelected = isSelected
    }
}

public enum PlayerError: Error, LocalizedError, Equatable {
    case invalidMediaURL(String)
    case dynamicBackendUnavailable(String)
    case loadFailed(String)
    case trackNotFound(Int)
    case unsupportedFeature(String)

    public var errorDescription: String? {
        switch self {
        case .invalidMediaURL(let url):
            return "Invalid media URL: \(url)"
        case .dynamicBackendUnavailable(let reason):
            return "Dynamic player backend unavailable: \(reason)"
        case .loadFailed(let reason):
            return "Failed to load media: \(reason)"
        case .trackNotFound(let id):
            return "Media track not found: \(id)"
        case .unsupportedFeature(let reason):
            return "Unsupported feature: \(reason)"
        }
    }
}

/// 播放引擎路由决策提示（M3 能力路由与 M1 可用性回退）
public struct MediaRoutingHints: Equatable, Sendable {
    public var containerExtension: String?
    public var hdrType: String?
    public var audioCodec: String?
    public var deviceSupportsNativeDolbyVision: Bool
    public var outputSupportsAtmosPassthrough: Bool
    public var preferNativeDolbyMode: Bool

    public init(
        containerExtension: String? = nil,
        hdrType: String? = nil,
        audioCodec: String? = nil,
        deviceSupportsNativeDolbyVision: Bool = false,
        outputSupportsAtmosPassthrough: Bool = false,
        preferNativeDolbyMode: Bool = false
    ) {
        self.containerExtension = containerExtension
        self.hdrType = hdrType
        self.audioCodec = audioCodec
        self.deviceSupportsNativeDolbyVision = deviceSupportsNativeDolbyVision
        self.outputSupportsAtmosPassthrough = outputSupportsAtmosPassthrough
        self.preferNativeDolbyMode = preferNativeDolbyMode
    }

    public static func inferred(from url: URL, preferNativeDolbyMode: Bool = false) -> MediaRoutingHints {
        let ext = url.pathExtension.lowercased()
        return MediaRoutingHints(
            containerExtension: ext.isEmpty ? nil : ext,
            preferNativeDolbyMode: preferNativeDolbyMode
        )
    }
}
