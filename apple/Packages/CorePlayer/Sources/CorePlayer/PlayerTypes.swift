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
    public let channels: Int?
    public let channelLayout: String?
    public let isDefault: Bool
    public var isSelected: Bool
    public let isForced: Bool
    public let isHearingImpaired: Bool
    public let isExternal: Bool

    public init(
        id: Int,
        kind: MediaTrackKind,
        title: String,
        language: String? = nil,
        codec: String? = nil,
        channels: Int? = nil,
        channelLayout: String? = nil,
        isDefault: Bool = false,
        isSelected: Bool = false,
        isForced: Bool = false,
        isHearingImpaired: Bool = false,
        isExternal: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.language = language
        self.codec = codec
        self.channels = channels
        self.channelLayout = channelLayout
        self.isDefault = isDefault
        self.isSelected = isSelected
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isExternal = isExternal
    }
}

public struct MediaChapter: Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String
    public let startTime: Double
    public let endTime: Double?

    public init(id: Int, title: String, startTime: Double, endTime: Double? = nil) {
        self.id = id
        self.title = title
        self.startTime = startTime
        self.endTime = endTime
    }
}

public struct MediaSegment: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable, Equatable {
        case intro
        case outro
    }

    public let id: String
    public let kind: Kind
    public let startTime: Double
    public let endTime: Double

    public init(id: String? = nil, kind: Kind, startTime: Double, endTime: Double) {
        self.id = id ?? "\(kind.rawValue)-\(Int(startTime))-\(Int(endTime))"
        self.kind = kind
        self.startTime = startTime
        self.endTime = endTime
    }
}

public enum VideoAspectMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    case fit
    case fill
    case stretch
    case ratio16x9
    case ratio235
    case ratio4x3

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fit: return uiText("自动适应", "Normal")
        case .fill: return uiText("铺满裁剪", "Zoom to Fill")
        case .stretch: return uiText("拉伸填充", "Stretch")
        case .ratio16x9: return "16:9"
        case .ratio235: return "2.35:1"
        case .ratio4x3: return "4:3"
        }
    }

    public var forcedAspectRatio: Double? {
        switch self {
        case .ratio16x9: return 16.0 / 9.0
        case .ratio235: return 2.35
        case .ratio4x3: return 4.0 / 3.0
        default: return nil
        }
    }

    public var mpvAspectOverride: String {
        switch self {
        case .ratio16x9: return "16:9"
        case .ratio235: return "2.35:1"
        case .ratio4x3: return "4:3"
        default: return "-1"
        }
    }
}

public enum MediaTrackFormatter {
    public static func localizedLanguageName(for code: String?) -> String? {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower == "und" || lower == "unknown" { return nil }
        let locale = Locale(identifier: AppLanguage.english ? "en_US" : "zh_Hans_CN")
        if let localized = locale.localizedString(forIdentifier: raw), !localized.isEmpty {
            return localized
        }
        if let localized = locale.localizedString(forLanguageCode: raw), !localized.isEmpty {
            return localized
        }
        return raw.uppercased()
    }

    public static func channelLabel(channels: Int?, layout: String?) -> String? {
        if let layout = layout?.trimmingCharacters(in: .whitespacesAndNewlines), !layout.isEmpty {
            let lower = layout.lowercased()
            if lower.contains("7.1") { return "7.1" }
            if lower.contains("5.1") { return "5.1" }
            if lower.contains("stereo") || lower == "2.0" { return "2.0" }
            if lower.contains("mono") || lower == "1.0" { return "1.0" }
            return layout
        }
        guard let channels, channels > 0 else { return nil }
        switch channels {
        case 1: return "1.0"
        case 2: return "2.0"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channels)ch"
        }
    }

    public static func formattedCodec(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "truehd": return "TrueHD"
        case "eac3", "ec-3": return "DD+"
        case "ac3", "ac-3": return "DD"
        case "dts": return "DTS"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "subrip", "srt": return "SRT"
        case "ass", "ssa": return "ASS"
        case "hdmv_pgs_subtitle", "pgs": return "PGS"
        case "dvd_subtitle", "vobsub": return "VobSub"
        case "webvtt", "vtt": return "VTT"
        default: return raw.uppercased()
        }
    }

    public static func displayTitle(for track: MediaTrack) -> String {
        var parts: [String] = []
        let trimmedTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let langName = localizedLanguageName(for: track.language)
        if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
            if let langName, !trimmedTitle.localizedCaseInsensitiveContains(langName),
               !(track.language.map { trimmedTitle.caseInsensitiveCompare($0) == .orderedSame } ?? false) {
                parts.append(langName)
            }
        } else if let langName {
            parts.append(langName)
        } else {
            parts.append(uiText("轨道 \(track.id)", "Track \(track.id)"))
        }

        if track.kind == .audio {
            if let ch = channelLabel(channels: track.channels, layout: track.channelLayout) {
                parts.append(ch)
            }
        }
        if let codec = formattedCodec(track.codec),
           !parts.joined(separator: " ").localizedCaseInsensitiveContains(codec) {
            parts.append(codec)
        }
        if track.isForced { parts.append(uiText("强制", "Forced")) }
        if track.isHearingImpaired { parts.append("SDH") }
        return parts.joined(separator: " · ")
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
        preferNativeDolbyMode: Bool = true
    ) {
        self.containerExtension = containerExtension
        self.hdrType = hdrType
        self.audioCodec = audioCodec
        self.deviceSupportsNativeDolbyVision = deviceSupportsNativeDolbyVision
        self.outputSupportsAtmosPassthrough = outputSupportsAtmosPassthrough
        self.preferNativeDolbyMode = preferNativeDolbyMode
    }

    public static func inferred(from url: URL, preferNativeDolbyMode: Bool = true) -> MediaRoutingHints {
        let ext = url.pathExtension.lowercased()
        return MediaRoutingHints(
            containerExtension: ext.isEmpty ? nil : ext,
            preferNativeDolbyMode: preferNativeDolbyMode
        )
    }
}
