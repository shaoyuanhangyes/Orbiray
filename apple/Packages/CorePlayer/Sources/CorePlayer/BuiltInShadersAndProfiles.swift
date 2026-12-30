import Foundation

// MARK: - 内置开箱即用 GPU 画质增强预设（零外部依赖、纯 libmpv GLSL Hook）

public enum BuiltInEnhancementPreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case casSharpen
    case animeLineEnhance
    case claritySuperRes
    case filmDeband

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return uiText("原画直出（关闭）", "Original (Off)")
        case .casSharpen: return uiText("自适应对比度锐化 (CAS)", "Adaptive Contrast Sharpen (CAS)")
        case .animeLineEnhance: return uiText("动漫线条清晰增强", "Anime Line Clarity")
        case .claritySuperRes: return uiText("高清细节超分增强", "High-Detail Clarity Upscale")
        case .filmDeband: return uiText("电影抗色带柔和优化", "Film Anti-Banding Smooth")
        }
    }

    public var shaderSource: String? {
        switch self {
        case .none, .filmDeband:
            return nil
        case .casSharpen:
            return """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray Built-In CAS Adaptive Sharpen

            vec4 hook() {
                vec2 pt = HOOKED_pt;
                vec3 c = HOOKED_tex(HOOKED_pos).rgb;
                vec3 n = HOOKED_tex(HOOKED_pos + vec2(0.0, -pt.y)).rgb;
                vec3 s = HOOKED_tex(HOOKED_pos + vec2(0.0,  pt.y)).rgb;
                vec3 w = HOOKED_tex(HOOKED_pos + vec2(-pt.x, 0.0)).rgb;
                vec3 e = HOOKED_tex(HOOKED_pos + vec2( pt.x, 0.0)).rgb;
                vec3 mn = min(c, min(min(n, s), min(w, e)));
                vec3 mx = max(c, max(max(n, s), max(w, e)));
                vec3 amp = clamp(min(mn, 1.0 - mx) / max(mx, vec3(0.0001)), 0.0, 1.0);
                vec3 weight = sqrt(amp) * 0.45;
                vec3 avg = (n + s + w + e) * 0.25;
                vec3 res = clamp(c + (c - avg) * weight, mn, mx);
                return vec4(res, 1.0);
            }
            """
        case .animeLineEnhance:
            return """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray Built-In Anime Line Clarity

            float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

            vec4 hook() {
                vec2 pt = HOOKED_pt;
                vec3 c = HOOKED_tex(HOOKED_pos).rgb;
                vec3 n = HOOKED_tex(HOOKED_pos + vec2(0.0, -pt.y)).rgb;
                vec3 s = HOOKED_tex(HOOKED_pos + vec2(0.0,  pt.y)).rgb;
                vec3 w = HOOKED_tex(HOOKED_pos + vec2(-pt.x, 0.0)).rgb;
                vec3 e = HOOKED_tex(HOOKED_pos + vec2( pt.x, 0.0)).rgb;
                float lc = luma(c);
                float minL = min(lc, min(min(luma(n), luma(s)), min(luma(w), luma(e))));
                float maxL = max(lc, max(max(luma(n), luma(s)), max(luma(w), luma(e))));
                float edge = clamp((maxL - minL) * 2.4, 0.0, 1.0);
                vec3 avg = (n + s + w + e) * 0.25;
                vec3 darkLineBoost = c - (avg - c) * (0.42 * edge);
                vec3 mn = min(c, min(min(n, s), min(w, e)));
                vec3 mx = max(c, max(max(n, s), max(w, e)));
                return vec4(clamp(darkLineBoost, mn * 0.92, mx), 1.0);
            }
            """
        case .claritySuperRes:
            return """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray Built-In Clarity Detail Enhance

            vec4 hook() {
                vec2 pt = HOOKED_pt;
                vec3 c = HOOKED_tex(HOOKED_pos).rgb;
                vec3 n = HOOKED_tex(HOOKED_pos + vec2(0.0, -pt.y)).rgb;
                vec3 s = HOOKED_tex(HOOKED_pos + vec2(0.0,  pt.y)).rgb;
                vec3 w = HOOKED_tex(HOOKED_pos + vec2(-pt.x, 0.0)).rgb;
                vec3 e = HOOKED_tex(HOOKED_pos + vec2( pt.x, 0.0)).rgb;
                vec3 nw = HOOKED_tex(HOOKED_pos + vec2(-pt.x, -pt.y)).rgb;
                vec3 ne = HOOKED_tex(HOOKED_pos + vec2( pt.x, -pt.y)).rgb;
                vec3 sw = HOOKED_tex(HOOKED_pos + vec2(-pt.x,  pt.y)).rgb;
                vec3 se = HOOKED_tex(HOOKED_pos + vec2( pt.x,  pt.y)).rgb;
                vec3 blur = (n + s + w + e) * 0.16 + (nw + ne + sw + se) * 0.09;
                vec3 detail = c - blur;
                vec3 mn = min(c, min(min(n, s), min(w, e)));
                vec3 mx = max(c, max(max(n, s), max(w, e)));
                return vec4(clamp(c + detail * 0.65, mn, mx), 1.0);
            }
            """
        }
    }
}

// MARK: - 3D 立体与 360°/180° 全景 VR 投影模式（基于 libmpv GPU GLSL 着色器）

public enum VideoProjectionMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case flat2D
    case stereo3DSBSLeft
    case stereo3DOUTop
    case stereo3DAnaglyph
    case vr360Equirectangular
    case vr180Equirectangular

    public var id: String { rawValue }

    public var isVRInteractive: Bool {
        self == .vr360Equirectangular || self == .vr180Equirectangular
    }

    public var displayName: String {
        switch self {
        case .flat2D: return uiText("标准 2D 平面", "Standard 2D")
        case .stereo3DSBSLeft: return uiText("3D 左右 (SBS) → 2D 单眼", "3D Side-by-Side → 2D")
        case .stereo3DOUTop: return uiText("3D 上下 (OU) → 2D 单眼", "3D Over-Under → 2D")
        case .stereo3DAnaglyph: return uiText("3D 左右 → 红蓝立体", "3D SBS → Red-Cyan Anaglyph")
        case .vr360Equirectangular: return uiText("360° 全景 VR（支持拖拽环视）", "360° VR Equirectangular")
        case .vr180Equirectangular: return uiText("180° 半球 VR（支持拖拽环视）", "180° VR Equirectangular")
        }
    }

    public func shaderSource(yawDegrees: Double, pitchDegrees: Double, fovDegrees: Double) -> String? {
        switch self {
        case .flat2D:
            return nil
        case .stereo3DSBSLeft:
            return """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray 3D SBS Left Eye to 2D

            vec4 hook() {
                vec2 pos = HOOKED_pos;
                pos.x = pos.x * 0.5;
                return HOOKED_tex(pos);
            }
            """
        case .stereo3DOUTop:
            return """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray 3D Over-Under Top Eye to 2D

            vec4 hook() {
                vec2 pos = HOOKED_pos;
                pos.y = pos.y * 0.5;
                return HOOKED_tex(pos);
            }
            """
        case .stereo3DAnaglyph:
            return """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray 3D SBS to Red-Cyan Anaglyph

            vec4 hook() {
                vec2 leftPos = vec2(HOOKED_pos.x * 0.5, HOOKED_pos.y);
                vec2 rightPos = vec2(HOOKED_pos.x * 0.5 + 0.5, HOOKED_pos.y);
                vec3 L = HOOKED_tex(leftPos).rgb;
                vec3 R = HOOKED_tex(rightPos).rgb;
                return vec4(L.r, R.g, R.b, 1.0);
            }
            """
        case .vr360Equirectangular, .vr180Equirectangular:
            let safeYaw = yawDegrees.isFinite ? yawDegrees : 0.0
            let safePitch = pitchDegrees.isFinite ? min(max(pitchDegrees, -85.0), 85.0) : 0.0
            let safeFov = fovDegrees.isFinite ? min(max(fovDegrees, 45.0), 120.0) : 90.0
            let yawRad = safeYaw * .pi / 180.0
            let pitchRad = safePitch * .pi / 180.0
            let fovRad = safeFov * .pi / 180.0
            let is180 = (self == .vr180Equirectangular)
            return String(format: """
            //!HOOK MAIN
            //!BIND HOOKED
            //!DESC Orbiray VR Equirectangular Projection

            vec4 hook() {
                float yaw = %.6f;
                float pitch = %.6f;
                float fov = %.6f;
                vec2 ndc = HOOKED_pos * 2.0 - 1.0;
                float aspect = target_size.x / max(target_size.y, 1.0);
                float tanHalf = tan(fov * 0.5);
                vec3 dir = normalize(vec3(ndc.x * aspect * tanHalf, -ndc.y * tanHalf, 1.0));
                float cp = cos(pitch), sp = sin(pitch);
                vec3 d1 = vec3(dir.x, dir.y * cp - dir.z * sp, dir.y * sp + dir.z * cp);
                float cy = cos(yaw), sy = sin(yaw);
                vec3 d2 = vec3(d1.x * cy + d1.z * sy, d1.y, -d1.x * sy + d1.z * cy);
                float lon = atan(d2.x, d2.z);
                float lat = asin(clamp(d2.y, -1.0, 1.0));
                float u = %@;
                float v = clamp(0.5 - lat / 3.14159265, 0.0, 1.0);
                if (u < 0.0 || u > 1.0) return vec4(0.0, 0.0, 0.0, 1.0);
                return HOOKED_tex(vec2(u, v));
            }
            """,
                yawRad, pitchRad, fovRad,
                is180 ? "lon / 3.14159265 + 0.5" : "fract(lon / 6.2831853 + 0.5)"
            )
        }
    }
}

/// 管理内置画质增强与 3D/VR 投影着色器落盘路径。
public enum BuiltInShaderMaterializer {
    private static let revisionLock = NSLock()
    private nonisolated(unsafe) static var vrShaderRevision: UInt64 = 0

    private static func nextVRRevision() -> UInt64 {
        revisionLock.withLock {
            vrShaderRevision &+= 1
            return vrShaderRevision
        }
    }

    private static func cacheDirectory() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = root.appendingPathComponent("Orbiray/builtin-shaders", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func shaderPath(for preset: BuiltInEnhancementPreset) -> String? {
        guard let source = preset.shaderSource else { return nil }
        let fileURL = cacheDirectory().appendingPathComponent("enhance_\(preset.rawValue).glsl")
        if let existing = try? String(contentsOf: fileURL, encoding: .utf8), existing == source {
            return fileURL.path
        }
        try? source.write(to: fileURL, atomically: true, encoding: .utf8)
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL.path : nil
    }

    public static func shaderPath(
        for projection: VideoProjectionMode,
        yaw: Double,
        pitch: Double,
        fov: Double
    ) -> String? {
        let safeYaw = yaw.isFinite ? yaw : 0.0
        let safePitch = pitch.isFinite ? min(max(pitch, -85.0), 85.0) : 0.0
        let safeFov = fov.isFinite ? min(max(fov, 45.0), 120.0) : 90.0
        guard let source = projection.shaderSource(yawDegrees: safeYaw, pitchDegrees: safePitch, fovDegrees: safeFov) else {
            return nil
        }
        let dir = cacheDirectory()
        // VR 拖拽时使用单调递增版本文件名，保证 libmpv 始终立即重载新视角且不误删多窗口正在使用的着色器。
        let fileURL: URL
        if projection.isVRInteractive {
            let rev = nextVRRevision()
            fileURL = dir.appendingPathComponent("proj_\(projection.rawValue)_r\(rev).glsl")
        } else {
            fileURL = dir.appendingPathComponent("proj_\(projection.rawValue).glsl")
        }
        if !projection.isVRInteractive,
           let existing = try? String(contentsOf: fileURL, encoding: .utf8),
           existing == source {
            return fileURL.path
        }
        try? source.write(to: fileURL, atomically: true, encoding: .utf8)
        if projection.isVRInteractive {
            // 仅清理超过 60 秒且超出最近 16 个的旧临时文件，避免多窗口 VR 互删对方活动着色器。
            if let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) {
                let cutoff = Date().addingTimeInterval(-60)
                let matching = files
                    .filter { $0.lastPathComponent.hasPrefix("proj_\(projection.rawValue)_") && $0 != fileURL }
                    .sorted {
                        let d1 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        let d2 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        return d1 > d2
                    }
                if matching.count > 16 {
                    for f in matching.dropFirst(16) {
                        let mdate = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        if mdate < cutoff {
                            try? FileManager.default.removeItem(at: f)
                        }
                    }
                }
            }
        }
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL.path : nil
    }
}

// MARK: - 音频声道模式（含卡拉 OK 人声消除）与扩展直通格式

public enum AudioChannelMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case normal
    case leftOnly
    case rightOnly
    case swapLR
    case monoMix
    case vocalRemoval

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .normal: return uiText("正常立体声", "Normal Stereo")
        case .leftOnly: return uiText("仅左声道（粤/国双语老片）", "Left Channel Only")
        case .rightOnly: return uiText("仅右声道（粤/国双语老片）", "Right Channel Only")
        case .swapLR: return uiText("左右声道互换", "Swap Left / Right")
        case .monoMix: return uiText("合并为单声道", "Mono Mix")
        case .vocalRemoval: return uiText("人声消除（卡拉 OK）", "Vocal Removal (Karaoke)")
        }
    }

    /// 对应 `LibmpvDynamic` 已验证内置的 `pan` 滤镜表达式。
    public var lavfiExpression: String? {
        switch self {
        case .normal: return nil
        case .leftOnly: return "pan=stereo|c0=c0|c1=c0"
        case .rightOnly: return "pan=stereo|c0=c1|c1=c1"
        case .swapLR: return "pan=stereo|c0=c1|c1=c0"
        case .monoMix: return "pan=stereo|c0=0.5*c0+0.5*c1|c1=0.5*c0+0.5*c1"
        case .vocalRemoval: return "pan=stereo|c0=c0-c1|c1=c1-c0"
        }
    }
}

public enum AudioPassthroughCodec: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case ac3
    case eac3
    case dts
    case trueHD
    case dtsHD
    case allSupported
    case allHD

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return uiText("关闭（PCM 解码输出）", "Off (PCM Output)")
        case .ac3: return "AC-3 (Dolby Digital)"
        case .eac3: return "E-AC-3 (Dolby Digital Plus)"
        case .dts: return "DTS"
        case .trueHD: return "Dolby TrueHD"
        case .dtsHD: return "DTS-HD MA / HRA"
        case .allSupported: return uiText("自动直通 (AC-3 / E-AC-3 / DTS)", "Auto Passthrough (AC-3/E-AC-3/DTS)")
        case .allHD: return uiText("全高清直通 (含 TrueHD / DTS-HD)", "Full HD Passthrough (incl. TrueHD/DTS-HD)")
        }
    }

    public var mpvSpdifValue: String {
        switch self {
        case .none: return ""
        case .ac3: return "ac3"
        case .eac3: return "eac3"
        case .dts: return "dts"
        case .trueHD: return "truehd"
        case .dtsHD: return "dts-hd"
        case .allSupported: return "ac3,eac3,dts"
        case .allHD: return "ac3,eac3,dts,truehd,dts-hd"
        }
    }
}

// MARK: - 条件自动配置方案（Auto-Profile）

public struct PlaybackMediaContext: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let fps: Double
    public let isHDR: Bool
    public let fileExtension: String
    public let filename: String

    public init(width: Int, height: Int, fps: Double, isHDR: Bool, fileExtension: String, filename: String) {
        self.width = width
        self.height = height
        self.fps = fps
        self.isHDR = isHDR
        self.fileExtension = fileExtension.lowercased()
        self.filename = filename
    }
}

public struct PlaybackAutoProfileRule: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var name: String
    public var enabled: Bool
    // 条件（nil 表示不限制）
    public var maxHeight: Int?
    public var minHeight: Int?
    public var requireHDR: Bool?
    public var maxFPS: Double?
    public var filenameContains: String?
    public var fileExtensionEquals: String?
    // 命中的动作
    public var enhancementPreset: BuiltInEnhancementPreset?
    public var enableMotionInterpolation: Bool?
    public var enableDeband: Bool?
    public var audioEQPreset: AudioEQPreset?

    public init(
        id: String = UUID().uuidString,
        name: String,
        enabled: Bool = false,
        maxHeight: Int? = nil,
        minHeight: Int? = nil,
        requireHDR: Bool? = nil,
        maxFPS: Double? = nil,
        filenameContains: String? = nil,
        fileExtensionEquals: String? = nil,
        enhancementPreset: BuiltInEnhancementPreset? = nil,
        enableMotionInterpolation: Bool? = nil,
        enableDeband: Bool? = nil,
        audioEQPreset: AudioEQPreset? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.maxHeight = maxHeight
        self.minHeight = minHeight
        self.requireHDR = requireHDR
        self.maxFPS = maxFPS
        self.filenameContains = filenameContains
        self.fileExtensionEquals = fileExtensionEquals
        self.enhancementPreset = enhancementPreset
        self.enableMotionInterpolation = enableMotionInterpolation
        self.enableDeband = enableDeband
        self.audioEQPreset = audioEQPreset
    }

    public func matches(_ ctx: PlaybackMediaContext) -> Bool {
        guard enabled else { return false }
        if let maxHeight {
            guard ctx.height > 0, ctx.height <= maxHeight else { return false }
        }
        if let minHeight {
            guard ctx.height > 0, ctx.height >= minHeight else { return false }
        }
        if let requireHDR, ctx.isHDR != requireHDR { return false }
        if let maxFPS {
            guard ctx.fps.isFinite, ctx.fps > 0, ctx.fps <= maxFPS + 0.5 else { return false }
        }
        if let ext = fileExtensionEquals?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !ext.isEmpty, ctx.fileExtension != ext {
            return false
        }
        if let keyword = filenameContains?.trimmingCharacters(in: .whitespacesAndNewlines),
           !keyword.isEmpty,
           !ctx.filename.localizedCaseInsensitiveContains(keyword) {
            return false
        }
        return true
    }

    public static var starterTemplates: [PlaybackAutoProfileRule] {
        [
            PlaybackAutoProfileRule(
                id: "builtin-anime-1080p",
                name: uiText("1080p 及以下动漫 → 自动开启线条清晰增强 + 去色带", "≤1080p Anime → Line Clarity + Deband"),
                enabled: false,
                maxHeight: 1080,
                requireHDR: false,
                filenameContains: "1080",
                enhancementPreset: .animeLineEnhance,
                enableDeband: true
            ),
            PlaybackAutoProfileRule(
                id: "builtin-hdr-clean",
                name: uiText("4K HDR 电影 → 原画直出（关闭额外锐化）", "4K HDR → Original (No Sharpen)"),
                enabled: false,
                minHeight: 1440,
                requireHDR: true,
                enhancementPreset: BuiltInEnhancementPreset.none
            ),
            PlaybackAutoProfileRule(
                id: "builtin-24fps-smooth",
                name: uiText("24fps 电影 → 开启丝滑帧率同步补帧", "24fps Movies → Smooth Motion Interpolation"),
                enabled: false,
                maxFPS: 25.0,
                enableMotionInterpolation: true
            )
        ]
    }
}

@MainActor
public final class PlaybackAutoProfileStore: ObservableObject {
    public static let shared = PlaybackAutoProfileStore()

    @Published public var rules: [PlaybackAutoProfileRule] {
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private static let storageKey = "Orbiray.autoProfiles.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([PlaybackAutoProfileRule].self, from: data) {
            self.rules = decoded
        } else {
            self.rules = PlaybackAutoProfileRule.starterTemplates
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    /// 按顺序将所有匹配规则叠加应用到目标 `PlaybackTuning`，返回命中的规则名列表。
    public func applyMatchingRules(for context: PlaybackMediaContext, onto tuning: inout PlaybackTuning) -> [String] {
        var matchedNames: [String] = []
        for rule in rules where rule.matches(context) {
            matchedNames.append(rule.name)
            if let preset = rule.enhancementPreset {
                tuning.enhancementPreset = preset
            }
            if let interp = rule.enableMotionInterpolation {
                tuning.motionInterpolation = interp
            }
            if let deband = rule.enableDeband {
                tuning.deband = deband
            }
            if let eq = rule.audioEQPreset {
                tuning.applyEQPreset(eq)
            }
        }
        return matchedNames
    }
}
