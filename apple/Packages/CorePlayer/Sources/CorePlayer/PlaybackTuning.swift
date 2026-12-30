import Foundation

/// 画面裁剪预设（映射至 libmpv `video-crop`）。
public enum VideoCropPreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case ratio16x9
    case ratio16x10
    case ratio235
    case ratio239
    case ratio185
    case ratio4x3
    case ratio1x1
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return uiText("无裁剪", "None")
        case .ratio16x9: return "16:9"
        case .ratio16x10: return "16:10"
        case .ratio235: return "2.35:1"
        case .ratio239: return "2.39:1"
        case .ratio185: return "1.85:1"
        case .ratio4x3: return "4:3"
        case .ratio1x1: return "1:1"
        case .custom: return uiText("自定义", "Custom")
        }
    }

    /// 预设对应的目标宽高比（仅比例预设返回非空）。
    public var aspectRatio: Double? {
        switch self {
        case .ratio16x9: return 16.0 / 9.0
        case .ratio16x10: return 16.0 / 10.0
        case .ratio235: return 2.35
        case .ratio239: return 2.39
        case .ratio185: return 1.85
        case .ratio4x3: return 4.0 / 3.0
        case .ratio1x1: return 1.0
        case .none, .custom: return nil
        }
    }

    /// 根据当前视频像素分辨率计算 libmpv `video-crop` 接受的精确像素矩形 `WxH+X+Y`（libmpv 的 `A:B` 会被误解析为边缘留白像素）。
    public func resolvedMPVCropRect(videoWidth: Int, videoHeight: Int, customSpec: String = "") -> String {
        switch self {
        case .none:
            return ""
        case .custom:
            let cleaned = customSpec.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidCustomCrop(cleaned) else { return "" }
            if let ratio = Self.parseAspectRatio(cleaned) {
                return Self.centeredCropRect(videoWidth: videoWidth, videoHeight: videoHeight, targetAspect: ratio)
            }
            return cleaned
        default:
            guard let ratio = aspectRatio else { return "" }
            return Self.centeredCropRect(videoWidth: videoWidth, videoHeight: videoHeight, targetAspect: ratio)
        }
    }

    /// 兼容旧签名：若无分辨率上下文则仅透传显式像素矩形 `WxH[+X+Y]`。
    public func mpvCropValue(customSpec: String = "") -> String {
        switch self {
        case .none: return ""
        case .custom:
            let cleaned = customSpec.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidCustomCrop(cleaned), Self.parseAspectRatio(cleaned) == nil else { return "" }
            return cleaned
        default:
            return ""
        }
    }

    public static func centeredCropRect(videoWidth: Int, videoHeight: Int, targetAspect: Double) -> String {
        guard videoWidth >= 16, videoHeight >= 16, targetAspect.isFinite, targetAspect > 0.1, targetAspect < 10.0 else {
            return ""
        }
        let srcAspect = Double(videoWidth) / Double(videoHeight)
        if abs(srcAspect - targetAspect) < 0.005 {
            return ""
        }
        let cropW: Int
        let cropH: Int
        if targetAspect > srcAspect {
            cropW = videoWidth
            let rawH = Int((Double(videoWidth) / targetAspect).rounded())
            cropH = max(16, min(videoHeight, rawH & ~1))
        } else {
            cropH = videoHeight
            let rawW = Int((Double(videoHeight) * targetAspect).rounded())
            cropW = max(16, min(videoWidth, rawW & ~1))
        }
        let x = max(0, (videoWidth - cropW) / 2)
        let y = max(0, (videoHeight - cropH) / 2)
        return "\(cropW)x\(cropH)+\(x)+\(y)"
    }

    public static func parseAspectRatio(_ spec: String) -> Double? {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let w = Double(parts[0]), let h = Double(parts[1]),
              w.isFinite, h.isFinite, w > 0, h > 0 else {
            return nil
        }
        let ratio = w / h
        return (ratio > 0.1 && ratio < 10.0) ? ratio : nil
    }

    public static func isValidCustomCrop(_ spec: String) -> Bool {
        let cleaned = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 40 else { return false }
        if parseAspectRatio(cleaned) != nil {
            return true
        }
        // 严格匹配 WxH 或 WxH+X+Y（整数像素，宽高 >= 16）
        let pattern = #"^(\d{2,5})[xX](\d{2,5})(?:([+-]\d{1,5})([+-]\d{1,5}))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
              let wRange = Range(match.range(at: 1), in: cleaned),
              let hRange = Range(match.range(at: 2), in: cleaned),
              let w = Int(cleaned[wRange]), let h = Int(cleaned[hRange]) else {
            return false
        }
        return w >= 16 && h >= 16
    }
}

/// 字幕强制字符编码选项（支持自动探测与遇到乱码时一键强制覆盖）。
public enum SubtitleEncodingOption: String, CaseIterable, Identifiable, Sendable, Codable {
    case auto
    case utf8 = "UTF-8"
    case gb18030 = "GB18030"
    case big5 = "Big5"
    case shiftJIS = "Shift_JIS"
    case eucKR = "EUC-KR"
    case windows1252 = "Windows-1252"
    case iso88591 = "ISO-8859-1"
    case utf16 = "UTF-16"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return uiText("自动检测", "Auto Detect")
        case .utf8: return "UTF-8"
        case .gb18030: return uiText("简体中文 (GB18030/GBK)", "Simplified Chinese (GB18030)")
        case .big5: return uiText("繁体中文 (Big5)", "Traditional Chinese (Big5)")
        case .shiftJIS: return uiText("日文 (Shift_JIS)", "Japanese (Shift_JIS)")
        case .eucKR: return uiText("韩文 (EUC-KR)", "Korean (EUC-KR)")
        case .windows1252: return "Windows-1252"
        case .iso88591: return "ISO-8859-1"
        case .utf16: return "UTF-16"
        }
    }

    public var mpvCodepage: String {
        switch self {
        case .auto: return "auto"
        case .utf8: return "utf-8"
        case .gb18030: return "gb18030"
        case .big5: return "big5"
        case .shiftJIS: return "cp932"
        case .eucKR: return "cp949"
        case .windows1252: return "cp1252"
        case .iso88591: return "iso-8859-1"
        case .utf16: return "utf-16"
        }
    }

    public var swiftStringEncoding: String.Encoding? {
        switch self {
        case .auto: return nil
        case .utf8: return .utf8
        case .gb18030:
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            ))
        case .big5:
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            ))
        case .shiftJIS: return .shiftJIS
        case .eucKR:
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
            ))
        case .windows1252: return .windowsCP1252
        case .iso88591: return .isoLatin1
        case .utf16: return .utf16
        }
    }
}

/// 自定义 FFmpeg / libmpv 音视频滤镜条目（支持启用/停用与持久化）。
public struct CustomFilterRule: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var name: String
    public var expression: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, name: String, expression: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.expression = expression
        self.enabled = enabled
    }

    /// 校验表达式不含换行、分号或反引号等危险控制字符，防止破坏 lavfi 链。
    public var sanitizedExpression: String? {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains(";"),
              !trimmed.contains("`") else {
            return nil
        }
        return trimmed
    }

    public static var builtInVideoPresets: [CustomFilterRule] {
        [
            CustomFilterRule(id: "preset-vf-bwdif", name: uiText("高质量反交错 (BWDIF)", "Deinterlace (BWDIF)"), expression: "lavfi=[bwdif=mode=0]", enabled: true),
            CustomFilterRule(id: "preset-vf-denoise", name: uiText("时域降噪 (ATADenoise)", "Temporal Denoise"), expression: "lavfi=[atadenoise=s=5]", enabled: true),
            CustomFilterRule(id: "preset-vf-grayscale", name: uiText("黑白电影模式", "Monochrome"), expression: "lavfi=[lutyuv=u=128:v=128]", enabled: true),
            CustomFilterRule(id: "preset-vf-negate", name: uiText("胶片反色", "Invert Colors"), expression: "lavfi=[negate]", enabled: true)
        ]
    }

    public static var builtInAudioPresets: [CustomFilterRule] {
        [
            CustomFilterRule(id: "preset-af-voice", name: uiText("人声对白增强", "Dialogue Clarity"), expression: "lavfi=[highpass=f=120,equalizer=f=2800:width_type=o:width=1.2:g=4]", enabled: true),
            CustomFilterRule(id: "preset-af-bass", name: uiText("影院低频延伸", "Sub-Bass Punch"), expression: "lavfi=[equalizer=f=80:width_type=o:width=1.0:g=5]", enabled: true),
            CustomFilterRule(id: "preset-af-stereo", name: uiText("多声道缩混立体声", "Downmix to Stereo"), expression: "lavfi=[pan=stereo|FL<1.0*FL+0.707*FC+0.707*BL|FR<1.0*FR+0.707*FC+0.707*BR]", enabled: true),
            CustomFilterRule(id: "preset-af-night", name: uiText("深夜动态平衡", "Night Dynamic Leveler"), expression: "lavfi=[dynaudnorm=f=150:g=5,acompressor=threshold=0.125:ratio=3:attack=15:release=200:makeup=1.5]", enabled: true)
        ]
    }
}

/// 10 段图形均衡器内置预设（31 / 62 / 125 / 250 / 500 / 1k / 2k / 4k / 8k / 16k Hz）。
public enum AudioEQPreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case flat
    case vocal
    case cinema
    case bassBoost
    case pop
    case rock
    case classical
    case jazz
    case nightVoice

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .flat: return uiText("平坦（默认）", "Flat")
        case .vocal: return uiText("人声增强", "Vocal")
        case .cinema: return uiText("影院环绕", "Cinema")
        case .bassBoost: return uiText("低音增强", "Bass Boost")
        case .pop: return uiText("流行", "Pop")
        case .rock: return uiText("摇滚", "Rock")
        case .classical: return uiText("古典", "Classical")
        case .jazz: return uiText("爵士", "Jazz")
        case .nightVoice: return uiText("深夜对白", "Late Night Voice")
        }
    }

    public var bands: [Int] {
        switch self {
        case .flat:       return [ 0,  0,  0,  0,  0,  0,  0,  0,  0,  0]
        case .vocal:      return [-2, -2, -1,  1,  3,  4,  4,  2,  0, -1]
        case .cinema:     return [ 4,  3,  2,  0, -1,  1,  2,  3,  3,  2]
        case .bassBoost:  return [ 6,  5,  4,  2,  0,  0,  0,  0,  1,  1]
        case .pop:        return [-1,  1,  3,  4,  2,  0, -1,  1,  2,  3]
        case .rock:       return [ 4,  3,  1, -1, -2,  0,  2,  4,  4,  3]
        case .classical:  return [ 0,  0,  0,  0,  0,  0, -2, -2, -2, -3]
        case .jazz:       return [ 3,  2,  1,  2, -1, -1,  0,  1,  2,  3]
        case .nightVoice: return [-5, -4, -2,  0,  3,  5,  4,  1, -2, -3]
        }
    }
}

/// 用户自定义保存的 10 段均衡器预设。
public struct CustomAudioEQPreset: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var name: String
    public var bands: [Int]

    public init(id: String = UUID().uuidString, name: String, bands: [Int]) {
        self.id = id
        self.name = name
        self.bands = PlaybackTuning.normalizedEQBands(bands)
    }

    private static let storageKey = "Orbiray.audioEQ.customPresets.v1"

    public static func loadAll(defaults: UserDefaults = .standard) -> [CustomAudioEQPreset] {
        guard let data = defaults.data(forKey: storageKey),
              let list = try? JSONDecoder().decode([CustomAudioEQPreset].self, from: data) else {
            return []
        }
        return list
    }

    public static func saveAll(_ presets: [CustomAudioEQPreset], defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(presets) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

public struct PlaybackTuning: Equatable, Sendable, Codable {
    public static let eqFrequencies: [Int] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public static let eqFrequencyLabels: [String] = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    // 画面渲染、HDR、补帧与内置画质/投影预设
    public var mapping = "auto"
    public var peak = 0
    public var scaler = "lanczos"
    public var sharpen = 0.0
    public var denoise = false
    public var deband = false
    public var deinterlace = "auto"
    public var motionInterpolation = false
    public var tscale = "oversample"
    public var enhancementPreset: BuiltInEnhancementPreset = .none
    public var projectionMode: VideoProjectionMode = .flat2D
    public var vrYaw: Double = 0.0
    public var vrPitch: Double = 0.0
    public var vrFOV: Double = 90.0

    // 画面几何（旋转、镜像翻转、裁剪、缩放平移）
    public var videoRotation = 0          // 0, 90, 180, 270
    public var flipHorizontal = false
    public var flipVertical = false
    public var videoCrop: VideoCropPreset = .none
    public var customCrop = ""
    public var videoZoom = 0.0            // -1.0 ... 2.0 (log2)
    public var videoPanX = 0.0            // -0.5 ... 0.5
    public var videoPanY = 0.0            // -0.5 ... 0.5

    // 5 项画面色彩均衡器 (-100 ... 100)
    public var brightness = 0
    public var contrast = 0
    public var saturation = 0
    public var gamma = 0
    public var hue = 0

    // 音频处理、对白增强、声道模式、变调移调、直通、独占输出与 10 段均衡器 (-12 ... 12 dB)
    public var normalize = false
    public var compression = false
    public var dialogueEnhancement = false
    public var audioBoostPercent = 100
    public var audioPitchCorrection = true
    public var audioPitchSemitones: Double = 0.0
    public var audioChannelMode: AudioChannelMode = .normal
    public var passthroughCodec: AudioPassthroughCodec = .none
    public var exclusiveAudioOutput = false
    public var eqBands: [Int] = Array(repeating: 0, count: 10)

    // 向后兼容旧 3 段 EQ 访问器（映射至 125Hz / 1kHz / 8kHz）
    public var bass: Int {
        get { eqBands.count > 2 ? eqBands[2] : 0 }
        set { ensureEQBandCount(); eqBands[2] = Self.clampedEQ(newValue) }
    }
    public var mid: Int {
        get { eqBands.count > 5 ? eqBands[5] : 0 }
        set { ensureEQBandCount(); eqBands[5] = Self.clampedEQ(newValue) }
    }
    public var treble: Int {
        get { eqBands.count > 8 ? eqBands[8] : 0 }
        set { ensureEQBandCount(); eqBands[8] = Self.clampedEQ(newValue) }
    }

    // 自定义音视频滤镜链
    public var customVideoFilters: [CustomFilterRule] = []
    public var customAudioFilters: [CustomFilterRule] = []

    // 字幕样式、HDR 字幕压暗、位图字幕（PGS/VobSub/DVB）排版、字体、强制编码与第二字幕独立参数
    public var subtitleSize = 100
    public var subtitleColor = "#FFFFFF"
    public var border = 3
    public var subtitlePos = 100
    public var subtitleMarginY = 22
    public var subtitleBackOpacity = 0
    public var subtitleShadow = 0
    public var subtitleBold = false
    public var overrideASS = false
    public var subtitleHDRPeak = 0        // 0 = 自动/不压暗；80...400 nit 抑制 HDR 刺眼纯白字幕
    public var subtitleUseMargins = false // 将字幕下移至黑边区域（sub-use-margins + sub-ass-force-margins）
    public var subtitleGrayscale = false  // 位图字幕转灰度（sub-gray）
    public var subtitleGauss = 0.0        // 位图字幕边缘高斯柔化 0.0...3.0（sub-gauss）
    public var subtitleScaleByWindow = true
    public var subtitleFontFamily = ""
    public var subtitleEncoding: SubtitleEncodingOption = .auto
    public var secondary = -1
    public var secondarySubtitleDelay = 0.0
    public var secondarySubtitlePos = 0
    public var subtitleSpeed = 1.0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case mapping, peak, scaler, sharpen, denoise, deband, deinterlace
        case motionInterpolation, tscale, enhancementPreset, projectionMode, vrYaw, vrPitch, vrFOV
        case videoRotation, flipHorizontal, flipVertical, videoCrop, customCrop, videoZoom, videoPanX, videoPanY
        case brightness, contrast, saturation, gamma, hue
        case normalize, compression, dialogueEnhancement, audioBoostPercent, audioPitchCorrection, audioPitchSemitones, audioChannelMode, passthroughCodec, exclusiveAudioOutput, eqBands, bass, mid, treble
        case customVideoFilters, customAudioFilters
        case subtitleSize, subtitleColor, border, subtitlePos, subtitleMarginY, subtitleBackOpacity
        case subtitleShadow, subtitleBold, overrideASS, subtitleHDRPeak, subtitleUseMargins, subtitleGrayscale, subtitleGauss, subtitleScaleByWindow, subtitleFontFamily, subtitleEncoding
        case secondary, secondarySubtitleDelay, secondarySubtitlePos, subtitleSpeed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mapping = try c.decodeIfPresent(String.self, forKey: .mapping) ?? "auto"
        peak = try c.decodeIfPresent(Int.self, forKey: .peak) ?? 0
        scaler = try c.decodeIfPresent(String.self, forKey: .scaler) ?? "lanczos"
        sharpen = try c.decodeIfPresent(Double.self, forKey: .sharpen) ?? 0.0
        denoise = try c.decodeIfPresent(Bool.self, forKey: .denoise) ?? false
        deband = try c.decodeIfPresent(Bool.self, forKey: .deband) ?? false
        deinterlace = try c.decodeIfPresent(String.self, forKey: .deinterlace) ?? "auto"
        motionInterpolation = try c.decodeIfPresent(Bool.self, forKey: .motionInterpolation) ?? false
        tscale = try c.decodeIfPresent(String.self, forKey: .tscale) ?? "oversample"
        enhancementPreset = try c.decodeIfPresent(BuiltInEnhancementPreset.self, forKey: .enhancementPreset) ?? .none
        projectionMode = try c.decodeIfPresent(VideoProjectionMode.self, forKey: .projectionMode) ?? .flat2D
        vrYaw = Self.clampedVRYaw(try c.decodeIfPresent(Double.self, forKey: .vrYaw) ?? 0.0)
        vrPitch = Self.clampedVRPitch(try c.decodeIfPresent(Double.self, forKey: .vrPitch) ?? 0.0)
        vrFOV = Self.clampedVRFOV(try c.decodeIfPresent(Double.self, forKey: .vrFOV) ?? 90.0)

        videoRotation = Self.normalizedRotation(try c.decodeIfPresent(Int.self, forKey: .videoRotation) ?? 0)
        flipHorizontal = try c.decodeIfPresent(Bool.self, forKey: .flipHorizontal) ?? false
        flipVertical = try c.decodeIfPresent(Bool.self, forKey: .flipVertical) ?? false
        videoCrop = try c.decodeIfPresent(VideoCropPreset.self, forKey: .videoCrop) ?? .none
        customCrop = try c.decodeIfPresent(String.self, forKey: .customCrop) ?? ""
        videoZoom = Self.clampedZoom(try c.decodeIfPresent(Double.self, forKey: .videoZoom) ?? 0.0)
        videoPanX = Self.clampedPan(try c.decodeIfPresent(Double.self, forKey: .videoPanX) ?? 0.0)
        videoPanY = Self.clampedPan(try c.decodeIfPresent(Double.self, forKey: .videoPanY) ?? 0.0)

        brightness = Self.clampedColor(try c.decodeIfPresent(Int.self, forKey: .brightness) ?? 0)
        contrast = Self.clampedColor(try c.decodeIfPresent(Int.self, forKey: .contrast) ?? 0)
        saturation = Self.clampedColor(try c.decodeIfPresent(Int.self, forKey: .saturation) ?? 0)
        gamma = Self.clampedColor(try c.decodeIfPresent(Int.self, forKey: .gamma) ?? 0)
        hue = Self.clampedColor(try c.decodeIfPresent(Int.self, forKey: .hue) ?? 0)

        normalize = try c.decodeIfPresent(Bool.self, forKey: .normalize) ?? false
        compression = try c.decodeIfPresent(Bool.self, forKey: .compression) ?? false
        dialogueEnhancement = try c.decodeIfPresent(Bool.self, forKey: .dialogueEnhancement) ?? false
        audioBoostPercent = min(max(try c.decodeIfPresent(Int.self, forKey: .audioBoostPercent) ?? 100, 100), 300)
        audioPitchCorrection = try c.decodeIfPresent(Bool.self, forKey: .audioPitchCorrection) ?? true
        audioPitchSemitones = Self.clampedPitchSemitones(try c.decodeIfPresent(Double.self, forKey: .audioPitchSemitones) ?? 0.0)
        audioChannelMode = try c.decodeIfPresent(AudioChannelMode.self, forKey: .audioChannelMode) ?? .normal
        passthroughCodec = try c.decodeIfPresent(AudioPassthroughCodec.self, forKey: .passthroughCodec) ?? .none
        exclusiveAudioOutput = try c.decodeIfPresent(Bool.self, forKey: .exclusiveAudioOutput) ?? false
        if let decodedBands = try c.decodeIfPresent([Int].self, forKey: .eqBands), !decodedBands.isEmpty {
            eqBands = Self.normalizedEQBands(decodedBands)
        } else {
            var legacy = Array(repeating: 0, count: 10)
            legacy[2] = Self.clampedEQ(try c.decodeIfPresent(Int.self, forKey: .bass) ?? 0)
            legacy[5] = Self.clampedEQ(try c.decodeIfPresent(Int.self, forKey: .mid) ?? 0)
            legacy[8] = Self.clampedEQ(try c.decodeIfPresent(Int.self, forKey: .treble) ?? 0)
            eqBands = legacy
        }

        customVideoFilters = try c.decodeIfPresent([CustomFilterRule].self, forKey: .customVideoFilters) ?? []
        customAudioFilters = try c.decodeIfPresent([CustomFilterRule].self, forKey: .customAudioFilters) ?? []

        subtitleSize = min(max(try c.decodeIfPresent(Int.self, forKey: .subtitleSize) ?? 100, 50), 200)
        subtitleColor = try c.decodeIfPresent(String.self, forKey: .subtitleColor) ?? "#FFFFFF"
        border = min(max(try c.decodeIfPresent(Int.self, forKey: .border) ?? 3, 0), 8)
        subtitlePos = min(max(try c.decodeIfPresent(Int.self, forKey: .subtitlePos) ?? 100, 50), 100)
        subtitleMarginY = min(max(try c.decodeIfPresent(Int.self, forKey: .subtitleMarginY) ?? 22, 0), 120)
        subtitleBackOpacity = min(max(try c.decodeIfPresent(Int.self, forKey: .subtitleBackOpacity) ?? 0, 0), 100)
        subtitleShadow = min(max(try c.decodeIfPresent(Int.self, forKey: .subtitleShadow) ?? 0, 0), 4)
        subtitleBold = try c.decodeIfPresent(Bool.self, forKey: .subtitleBold) ?? false
        overrideASS = try c.decodeIfPresent(Bool.self, forKey: .overrideASS) ?? false
        subtitleHDRPeak = Self.clampedSubtitleHDRPeak(try c.decodeIfPresent(Int.self, forKey: .subtitleHDRPeak) ?? 0)
        subtitleUseMargins = try c.decodeIfPresent(Bool.self, forKey: .subtitleUseMargins) ?? false
        subtitleGrayscale = try c.decodeIfPresent(Bool.self, forKey: .subtitleGrayscale) ?? false
        subtitleGauss = Self.clampedSubtitleGauss(try c.decodeIfPresent(Double.self, forKey: .subtitleGauss) ?? 0.0)
        subtitleScaleByWindow = try c.decodeIfPresent(Bool.self, forKey: .subtitleScaleByWindow) ?? true
        subtitleFontFamily = try c.decodeIfPresent(String.self, forKey: .subtitleFontFamily) ?? ""
        subtitleEncoding = try c.decodeIfPresent(SubtitleEncodingOption.self, forKey: .subtitleEncoding) ?? .auto
        secondary = try c.decodeIfPresent(Int.self, forKey: .secondary) ?? -1
        secondarySubtitleDelay = min(max(try c.decodeIfPresent(Double.self, forKey: .secondarySubtitleDelay) ?? 0, -60), 60)
        secondarySubtitlePos = min(max(try c.decodeIfPresent(Int.self, forKey: .secondarySubtitlePos) ?? 0, 0), 100)
        subtitleSpeed = Self.clampedSubtitleSpeed(try c.decodeIfPresent(Double.self, forKey: .subtitleSpeed) ?? 1.0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mapping, forKey: .mapping)
        try c.encode(peak, forKey: .peak)
        try c.encode(scaler, forKey: .scaler)
        try c.encode(sharpen, forKey: .sharpen)
        try c.encode(denoise, forKey: .denoise)
        try c.encode(deband, forKey: .deband)
        try c.encode(deinterlace, forKey: .deinterlace)
        try c.encode(motionInterpolation, forKey: .motionInterpolation)
        try c.encode(tscale, forKey: .tscale)
        try c.encode(enhancementPreset, forKey: .enhancementPreset)
        try c.encode(projectionMode, forKey: .projectionMode)
        try c.encode(vrYaw, forKey: .vrYaw)
        try c.encode(vrPitch, forKey: .vrPitch)
        try c.encode(vrFOV, forKey: .vrFOV)

        try c.encode(videoRotation, forKey: .videoRotation)
        try c.encode(flipHorizontal, forKey: .flipHorizontal)
        try c.encode(flipVertical, forKey: .flipVertical)
        try c.encode(videoCrop, forKey: .videoCrop)
        try c.encode(customCrop, forKey: .customCrop)
        try c.encode(videoZoom, forKey: .videoZoom)
        try c.encode(videoPanX, forKey: .videoPanX)
        try c.encode(videoPanY, forKey: .videoPanY)

        try c.encode(brightness, forKey: .brightness)
        try c.encode(contrast, forKey: .contrast)
        try c.encode(saturation, forKey: .saturation)
        try c.encode(gamma, forKey: .gamma)
        try c.encode(hue, forKey: .hue)

        try c.encode(normalize, forKey: .normalize)
        try c.encode(compression, forKey: .compression)
        try c.encode(dialogueEnhancement, forKey: .dialogueEnhancement)
        try c.encode(audioBoostPercent, forKey: .audioBoostPercent)
        try c.encode(audioPitchCorrection, forKey: .audioPitchCorrection)
        try c.encode(audioPitchSemitones, forKey: .audioPitchSemitones)
        try c.encode(audioChannelMode, forKey: .audioChannelMode)
        try c.encode(passthroughCodec, forKey: .passthroughCodec)
        try c.encode(exclusiveAudioOutput, forKey: .exclusiveAudioOutput)
        try c.encode(Self.normalizedEQBands(eqBands), forKey: .eqBands)
        try c.encode(bass, forKey: .bass)
        try c.encode(mid, forKey: .mid)
        try c.encode(treble, forKey: .treble)

        try c.encode(customVideoFilters, forKey: .customVideoFilters)
        try c.encode(customAudioFilters, forKey: .customAudioFilters)

        try c.encode(subtitleSize, forKey: .subtitleSize)
        try c.encode(subtitleColor, forKey: .subtitleColor)
        try c.encode(border, forKey: .border)
        try c.encode(subtitlePos, forKey: .subtitlePos)
        try c.encode(subtitleMarginY, forKey: .subtitleMarginY)
        try c.encode(subtitleBackOpacity, forKey: .subtitleBackOpacity)
        try c.encode(subtitleShadow, forKey: .subtitleShadow)
        try c.encode(subtitleBold, forKey: .subtitleBold)
        try c.encode(overrideASS, forKey: .overrideASS)
        try c.encode(subtitleHDRPeak, forKey: .subtitleHDRPeak)
        try c.encode(subtitleUseMargins, forKey: .subtitleUseMargins)
        try c.encode(subtitleGrayscale, forKey: .subtitleGrayscale)
        try c.encode(subtitleGauss, forKey: .subtitleGauss)
        try c.encode(subtitleScaleByWindow, forKey: .subtitleScaleByWindow)
        try c.encode(subtitleFontFamily, forKey: .subtitleFontFamily)
        try c.encode(subtitleEncoding, forKey: .subtitleEncoding)
        try c.encode(secondary, forKey: .secondary)
        try c.encode(secondarySubtitleDelay, forKey: .secondarySubtitleDelay)
        try c.encode(secondarySubtitlePos, forKey: .secondarySubtitlePos)
        try c.encode(subtitleSpeed, forKey: .subtitleSpeed)
    }

    public static let persistenceKey = "Orbiray.playbackTuning.v1"

    public static func normalizedRotation(_ deg: Int) -> Int {
        let mod = ((deg % 360) + 360) % 360
        switch mod {
        case 45..<135: return 90
        case 135..<225: return 180
        case 225..<315: return 270
        default: return 0
        }
    }

    public static func clampedColor(_ val: Int) -> Int { min(max(val, -100), 100) }
    public static func clampedEQ(_ val: Int) -> Int { min(max(val, -12), 12) }
    public static func clampedZoom(_ val: Double) -> Double { val.isFinite ? min(max(val, -1.0), 2.0) : 0.0 }
    public static func clampedPan(_ val: Double) -> Double { val.isFinite ? min(max(val, -0.5), 0.5) : 0.0 }
    public static func clampedPitchSemitones(_ val: Double) -> Double { val.isFinite ? min(max(val, -12.0), 12.0) : 0.0 }
    public static func clampedSubtitleSpeed(_ val: Double) -> Double { val.isFinite ? min(max(val, 0.5), 2.0) : 1.0 }
    public static func clampedSubtitleHDRPeak(_ val: Int) -> Int {
        guard val > 0 else { return 0 }
        return min(max(val, 80), 400)
    }
    public static func clampedSubtitleGauss(_ val: Double) -> Double {
        val.isFinite ? min(max(val, 0.0), 3.0) : 0.0
    }
    public static func clampedVRYaw(_ val: Double) -> Double {
        guard val.isFinite else { return 0.0 }
        var yaw = val.truncatingRemainder(dividingBy: 360.0)
        if yaw > 180.0 { yaw -= 360.0 }
        if yaw < -180.0 { yaw += 360.0 }
        return yaw
    }
    public static func clampedVRPitch(_ val: Double) -> Double { val.isFinite ? min(max(val, -85.0), 85.0) : 0.0 }
    public static func clampedVRFOV(_ val: Double) -> Double { val.isFinite ? min(max(val, 45.0), 120.0) : 90.0 }

    public static func normalizedEQBands(_ bands: [Int]) -> [Int] {
        var result = Array(repeating: 0, count: 10)
        for i in 0..<min(10, bands.count) {
            result[i] = clampedEQ(bands[i])
        }
        return result
    }

    private mutating func ensureEQBandCount() {
        if eqBands.count != 10 {
            eqBands = Self.normalizedEQBands(eqBands)
        }
    }

    public mutating func applyEQPreset(_ preset: AudioEQPreset) {
        eqBands = preset.bands
    }

    public mutating func resetVideoColorEQ() {
        brightness = 0
        contrast = 0
        saturation = 0
        gamma = 0
        hue = 0
    }

    public mutating func resetVideoGeometry() {
        videoRotation = 0
        flipHorizontal = false
        flipVertical = false
        videoCrop = .none
        customCrop = ""
        videoZoom = 0.0
        videoPanX = 0.0
        videoPanY = 0.0
    }

    public static func loadPersisted(defaults: UserDefaults = .standard) -> PlaybackTuning {
        guard let data = defaults.data(forKey: persistenceKey),
              var decoded = try? JSONDecoder().decode(PlaybackTuning.self, from: data) else {
            return PlaybackTuning()
        }
        // 单片轨道 ID 与单片临时几何（旋转/裁剪/缩放平移）不应污染下一部影片，色彩与全局音效/字幕偏好保留。
        decoded.secondary = -1
        decoded.secondarySubtitleDelay = 0
        decoded.subtitleSpeed = 1.0
        decoded.projectionMode = .flat2D
        decoded.vrYaw = 0
        decoded.vrPitch = 0
        decoded.vrFOV = 90
        decoded.audioPitchSemitones = 0
        decoded.videoRotation = 0
        decoded.flipHorizontal = false
        decoded.flipVertical = false
        decoded.videoCrop = .none
        decoded.customCrop = ""
        decoded.videoZoom = 0.0
        decoded.videoPanX = 0.0
        decoded.videoPanY = 0.0
        decoded.eqBands = normalizedEQBands(decoded.eqBands)
        decoded.subtitleSize = min(max(decoded.subtitleSize, 50), 200)
        decoded.border = min(max(decoded.border, 0), 8)
        decoded.subtitlePos = min(max(decoded.subtitlePos, 50), 100)
        decoded.subtitleMarginY = min(max(decoded.subtitleMarginY, 0), 120)
        decoded.subtitleBackOpacity = min(max(decoded.subtitleBackOpacity, 0), 100)
        decoded.subtitleShadow = min(max(decoded.subtitleShadow, 0), 4)
        decoded.audioBoostPercent = min(max(decoded.audioBoostPercent, 100), 300)
        return decoded
    }

    public func savePersisted(defaults: UserDefaults = .standard) {
        var sanitized = self
        sanitized.secondary = -1
        sanitized.secondarySubtitleDelay = 0
        sanitized.subtitleSpeed = 1.0
        sanitized.projectionMode = .flat2D
        sanitized.vrYaw = 0
        sanitized.vrPitch = 0
        sanitized.vrFOV = 90
        sanitized.audioPitchSemitones = 0
        sanitized.videoRotation = 0
        sanitized.flipHorizontal = false
        sanitized.flipVertical = false
        sanitized.videoCrop = .none
        sanitized.customCrop = ""
        sanitized.videoZoom = 0.0
        sanitized.videoPanX = 0.0
        sanitized.videoPanY = 0.0
        if let data = try? JSONEncoder().encode(sanitized) {
            defaults.set(data, forKey: Self.persistenceKey)
        }
    }

    /// 构造 libmpv `vf` 滤镜链：翻转 + 时域降噪 + 用户启用的自定义视频滤镜。
    public var videoFilterGraph: String {
        var parts: [String] = []
        if flipHorizontal { parts.append("hflip") }
        if flipVertical { parts.append("vflip") }
        if denoise { parts.append("lavfi=[atadenoise=s=5]") }
        for rule in customVideoFilters where rule.enabled {
            if let expr = rule.sanitizedExpression {
                parts.append(expr)
            }
        }
        return parts.joined(separator: ",")
    }

    /// 构造 libmpv `af` 滤镜链：声道模式/人声消除 + 手动移调 + 音量增强 + 标准化 + 夜间压缩 + 10 段均衡器 + 防削波限幅器 + 自定义音频滤镜。
    public var audioGraph: String {
        var lavfiParts = [String]()
        if let channelExpr = audioChannelMode.lavfiExpression {
            lavfiParts.append(channelExpr)
        }
        let pitchSemi = Self.clampedPitchSemitones(audioPitchSemitones)
        if abs(pitchSemi) >= 0.1 {
            // 通过 aresample -> asetrate -> aresample -> atempo(链式) 在内置 FFmpeg 滤镜上实现零依赖升降调。
            let pitchFactor = pow(2.0, pitchSemi / 12.0)
            let shiftedRate = Int((48000.0 * pitchFactor).rounded())
            lavfiParts.append("aresample=48000")
            lavfiParts.append("asetrate=\(max(8000, min(shiftedRate, 192000)))")
            lavfiParts.append("aresample=48000")
            var remainingTempo = 1.0 / pitchFactor
            while remainingTempo > 2.0 {
                lavfiParts.append("atempo=2.0")
                remainingTempo /= 2.0
            }
            while remainingTempo < 0.5 {
                lavfiParts.append("atempo=0.5")
                remainingTempo /= 0.5
            }
            lavfiParts.append(String(format: "atempo=%.4f", remainingTempo))
        }
        if audioBoostPercent > 100 {
            let linear = Double(min(max(audioBoostPercent, 100), 300)) / 100.0
            lavfiParts.append(String(format: "volume=%.2f", linear))
        }
        if normalize { lavfiParts.append("dynaudnorm=f=150:g=5") }
        if compression { lavfiParts.append("acompressor=threshold=0.125:ratio=3:attack=15:release=200:makeup=1.5") }
        if dialogueEnhancement {
            // 人声对白增强：提亮 2.2kHz / 3.6kHz 对白清晰频段并轻度压缩动态，抑制爆炸低频掩蔽。
            lavfiParts.append("equalizer=f=2200:width_type=q:width=1.2:g=4.5")
            lavfiParts.append("equalizer=f=3600:width_type=q:width=1.4:g=3.5")
            lavfiParts.append("equalizer=f=120:width_type=q:width=1.0:g=-2.5")
            if !compression {
                lavfiParts.append("acompressor=threshold=0.18:ratio=2.4:attack=15:release=180:makeup=1.25")
            }
        }
        let normalized = Self.normalizedEQBands(eqBands)
        for (idx, gain) in normalized.enumerated() where gain != 0 {
            let frequency = Self.eqFrequencies[idx]
            lavfiParts.append("equalizer=f=\(frequency):width_type=o:width=1:g=\(gain)")
        }
        var topLevelParts: [String] = []
        if !lavfiParts.isEmpty {
            lavfiParts.append("alimiter=limit=0.96:level=false:latency=true")
            topLevelParts.append("lavfi=[" + lavfiParts.joined(separator: ",") + "]")
        }
        for rule in customAudioFilters where rule.enabled {
            if let expr = rule.sanitizedExpression {
                topLevelParts.append(expr)
            }
        }
        return topLevelParts.joined(separator: ",")
    }

    /// 汇总内置画质增强与 3D/VR 投影所需加载的 GLSL 着色器路径。
    public var builtInShaderPaths: [String] {
        var paths: [String] = []
        if let enh = BuiltInShaderMaterializer.shaderPath(for: enhancementPreset) {
            paths.append(enh)
        }
        if let proj = BuiltInShaderMaterializer.shaderPath(for: projectionMode, yaw: vrYaw, pitch: vrPitch, fov: vrFOV) {
            paths.append(proj)
        }
        return paths
    }

    var subtitleBackColorHex: String {
        let clamped = min(max(subtitleBackOpacity, 0), 100)
        let alpha = Int((Double(clamped) / 100.0 * 255.0).rounded())
        return String(format: "#%02X000000", alpha)
    }

    public var resolvedSubtitleFontProperty: String {
        let trimmed = subtitleFontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return DynamicLibMPVDriver.prepareSubtitleFontConfiguration().familyName
    }

    /// 判断本次修改是否包含仅 MPV 内核支持的参数（几何、调色、HDR/滤镜、音频增强/EQ、高级字幕等）。
    public func hasMPVOnlyDifference(from other: PlaybackTuning) -> Bool {
        mapping != other.mapping
            || peak != other.peak
            || scaler != other.scaler
            || sharpen != other.sharpen
            || denoise != other.denoise
            || deband != other.deband
            || deinterlace != other.deinterlace
            || motionInterpolation != other.motionInterpolation
            || tscale != other.tscale
            || enhancementPreset != other.enhancementPreset
            || projectionMode != other.projectionMode
            || vrYaw != other.vrYaw
            || vrPitch != other.vrPitch
            || vrFOV != other.vrFOV
            || videoRotation != other.videoRotation
            || flipHorizontal != other.flipHorizontal
            || flipVertical != other.flipVertical
            || videoCrop != other.videoCrop
            || customCrop != other.customCrop
            || videoZoom != other.videoZoom
            || videoPanX != other.videoPanX
            || videoPanY != other.videoPanY
            || brightness != other.brightness
            || contrast != other.contrast
            || saturation != other.saturation
            || gamma != other.gamma
            || hue != other.hue
            || normalize != other.normalize
            || compression != other.compression
            || dialogueEnhancement != other.dialogueEnhancement
            || audioBoostPercent != other.audioBoostPercent
            || audioPitchSemitones != other.audioPitchSemitones
            || audioChannelMode != other.audioChannelMode
            || passthroughCodec != other.passthroughCodec
            || exclusiveAudioOutput != other.exclusiveAudioOutput
            || eqBands != other.eqBands
            || customVideoFilters != other.customVideoFilters
            || customAudioFilters != other.customAudioFilters
            || overrideASS != other.overrideASS
            || subtitleHDRPeak != other.subtitleHDRPeak
            || subtitleUseMargins != other.subtitleUseMargins
            || subtitleGrayscale != other.subtitleGrayscale
            || abs(subtitleGauss - other.subtitleGauss) > 0.001
            || subtitleScaleByWindow != other.subtitleScaleByWindow
            || subtitlePos != other.subtitlePos
            || subtitleMarginY != other.subtitleMarginY
            || subtitleFontFamily != other.subtitleFontFamily
            || subtitleEncoding != other.subtitleEncoding
            || secondary != other.secondary
            || secondarySubtitleDelay != other.secondarySubtitleDelay
            || secondarySubtitlePos != other.secondarySubtitlePos
            || subtitleSpeed != other.subtitleSpeed
    }

    public var properties: [(String, String)] {
        resolvedProperties(videoWidth: 0, videoHeight: 0)
    }

    public func resolvedProperties(videoWidth: Int, videoHeight: Int) -> [(String, String)] {
        [
            ("tone-mapping", mapping),
            ("target-peak", peak == 0 ? "auto" : String(peak)),
            ("scale", scaler),
            ("sharpen", String(sharpen)),
            ("deband", (deband || enhancementPreset == .filmDeband) ? "yes" : "no"),
            ("deinterlace", deinterlace),
            ("video-sync", motionInterpolation ? "display-resample" : "audio"),
            ("interpolation", motionInterpolation ? "yes" : "no"),
            ("tscale", tscale),
            ("video-rotate", String(Self.normalizedRotation(videoRotation))),
            ("video-crop", videoCrop.resolvedMPVCropRect(videoWidth: videoWidth, videoHeight: videoHeight, customSpec: customCrop)),
            ("video-zoom", String(format: "%.3f", Self.clampedZoom(videoZoom))),
            ("video-pan-x", String(format: "%.3f", Self.clampedPan(videoPanX))),
            ("video-pan-y", String(format: "%.3f", Self.clampedPan(videoPanY))),
            ("brightness", String(Self.clampedColor(brightness))),
            ("contrast", String(Self.clampedColor(contrast))),
            ("saturation", String(Self.clampedColor(saturation))),
            ("gamma", String(Self.clampedColor(gamma))),
            ("hue", String(Self.clampedColor(hue))),
            ("audio-pitch-correction", audioPitchCorrection ? "yes" : "no"),
            ("vf", videoFilterGraph),
            ("af", audioGraph),
            ("sub-ass-override", overrideASS ? "force" : "no"),
            ("sub-hdr-peak", subtitleHDRPeak == 0 ? "auto" : String(Self.clampedSubtitleHDRPeak(subtitleHDRPeak))),
            ("sub-use-margins", subtitleUseMargins ? "yes" : "no"),
            ("sub-ass-force-margins", subtitleUseMargins ? "yes" : "no"),
            ("sub-gray", subtitleGrayscale ? "yes" : "no"),
            ("sub-gauss", String(format: "%.2f", Self.clampedSubtitleGauss(subtitleGauss))),
            ("sub-scale-by-window", subtitleScaleByWindow ? "yes" : "no"),
            ("sub-scale", String(Double(subtitleSize) / 100.0)),
            ("sub-color", subtitleColor),
            ("sub-font", resolvedSubtitleFontProperty),
            ("sub-codepage", subtitleEncoding.mpvCodepage),
            ("sub-speed", String(format: "%.5f", Self.clampedSubtitleSpeed(subtitleSpeed))),
            ("sub-border-style", subtitleBackOpacity > 0 ? "background-box" : "outline-and-shadow"),
            ("sub-border-size", String(border)),
            ("sub-pos", String(min(max(subtitlePos, 50), 100))),
            ("sub-margin-y", String(min(max(subtitleMarginY, 0), 120))),
            ("sub-back-color", subtitleBackColorHex),
            ("sub-shadow-offset", String(min(max(subtitleShadow, 0), 4))),
            ("sub-bold", subtitleBold ? "yes" : "no"),
            ("secondary-sid", secondary < 0 ? "no" : String(secondary)),
            ("secondary-sub-delay", String(format: "%.3f", min(max(secondarySubtitleDelay, -60), 60))),
            ("secondary-sub-pos", String(min(max(secondarySubtitlePos, 0), 100)))
        ]
    }
}

enum RefreshPolicy {
    static func best(fps: Double, current: Double, choices: [Double]) -> Double? {
        guard fps.isFinite, (20...240).contains(fps), current > 0 else { return nil }
        func error(_ hz: Double) -> Double {
            let multiple = max(1, (hz / fps).rounded())
            return abs(hz / multiple - fps) / fps
        }
        let valid = choices.filter { $0 >= 48 && error($0) < 0.0015 }
        guard let best = valid.min(by: {
            abs(error($0) - error($1)) < 0.000001 ? $0 > $1 : error($0) < error($1)
        }), error(best) + 0.0001 < error(current) else { return nil }
        return best
    }
}

#if os(macOS)
import AppKit

final class PlaybackDisplay {
    private var saved: (id: CGDirectDisplayID, mode: CGDisplayMode, applied: Int32)?
    deinit { restore() }

    func restore() {
        guard let saved else { return }
        self.saved = nil
        if CGDisplayCopyDisplayMode(saved.id)?.ioDisplayModeID == saved.applied {
            CGDisplaySetDisplayMode(saved.id, saved.mode, nil)
        }
    }

    @MainActor func match(_ screen: NSScreen?, fps: Double) -> String {
        guard let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              let mode = CGDisplayCopyDisplayMode(id),
              let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode],
              mode.refreshRate > 0, fps > 0 else { return "未找到可切换的固定刷新率" }
        let options = modes.filter {
            $0.width == mode.width && $0.height == mode.height &&
            $0.pixelWidth == mode.pixelWidth && $0.pixelHeight == mode.pixelHeight &&
            $0.isUsableForDesktopGUI()
        }
        guard let hz = RefreshPolicy.best(fps: fps, current: mode.refreshRate, choices: options.map(\.refreshRate)),
              let next = options.first(where: { $0.refreshRate == hz }) else {
            return String(format: "保持 %.2f Hz", mode.refreshRate)
        }
        guard CGDisplaySetDisplayMode(id, next, nil) == .success else { return "系统拒绝切换，保持原模式" }
        saved = (id, mode, next.ioDisplayModeID)
        return String(format: "已匹配 %.2f Hz", hz)
    }
}
#endif

#if os(macOS)
import CoreAudio

/// Read advertised physical stream formats without opening a device or changing its mode.
public enum DigitalOutput {
    private static func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ initial: T, output: Bool = false) -> [T] {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &bytes) == noErr, bytes > 0,
              Int(bytes) % MemoryLayout<T>.stride == 0 else { return [] }
        var values = Array(repeating: initial, count: Int(bytes) / MemoryLayout<T>.stride)
        let status = values.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, $0.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(bytes) / MemoryLayout<T>.stride)) : []
    }

    public static func assessment(device: String) -> String { capabilities(device: device).text }
    public static func capabilities(device: String) -> (text: String, ac3: Bool) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let id: AudioObjectID?
        if device == "auto" {
            id = read(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)).first
        } else {
            let uid = String(device.dropFirst("coreaudio/".count))
            id = read(system, kAudioHardwarePropertyDevices, AudioObjectID(0)).first { candidate in
                var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                var ref: Unmanaged<CFString>?
                var size = UInt32(MemoryLayout.size(ofValue: ref))
                guard AudioObjectGetPropertyData(candidate, &address, 0, nil, &size, &ref) == noErr,
                      let ref else { return false }
                return ref.takeRetainedValue() as String == uid
            }
        }
        guard let id else { return ("无法确定设备的直通能力", false) }
        let formats = read(id, kAudioDevicePropertyStreams, AudioStreamID(0), output: true).flatMap {
            read($0, kAudioStreamPropertyAvailablePhysicalFormats, AudioStreamRangedDescription())
        }.map { $0.mFormat }
        guard !formats.isEmpty else { return ("设备未提供物理格式信息", false) }
        let channels = formats.filter { $0.mFormatID == kAudioFormatLinearPCM }.map(\.mChannelsPerFrame).max() ?? 0
        let ac3 = formats.contains { [kAudioFormatAC3, kAudioFormat60958AC3].contains($0.mFormatID) }
        let pcm = channels > 0 ? "单流 PCM 最多 \(channels) 声道" : "PCM 未知"
        let transport = read(id, kAudioDevicePropertyTransportType, UInt32(0)).first
        let name = transport == kAudioDeviceTransportTypeHDMI ? "HDMI · " : ""
        return (name + pcm + (ac3 ? " · 支持 AC-3" : " · 未声明 AC-3 直通"), ac3)
    }
}
#endif

#if os(macOS)
import IOKit

enum GPUActivity {
    static func read() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, nil, 0)?
            .takeRetainedValue() as? [String: Any],
              let percent = stats["Device Utilization %"] as? Int, (0...100).contains(percent) else { return nil }
        return percent
    }
}
#endif

struct FilterPressure {
    private var busy = 0
    mutating func reduce(_ current: PlaybackTuning, utilization: Int?, drops: Int) -> PlaybackTuning? {
        busy = (utilization ?? 0) >= 92 || drops >= 5 ? busy + 1 : 0
        guard busy >= 3 else { return nil }
        busy = 0
        var next = current
        if next.denoise { next.denoise = false }
        else if next.enhancementPreset != .none { next.enhancementPreset = .none }
        else if next.scaler != "bilinear" { next.scaler = "bilinear" }
        else if next.deband || next.sharpen != 0 { next.deband = false; next.sharpen = 0 }
        else { return nil }
        return next
    }
}
