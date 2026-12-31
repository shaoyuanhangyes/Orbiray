import Foundation

// MARK: - 4 档自定义快进快退步长、关键帧策略与倍速步进偏好

public enum SeekTier: String, CaseIterable, Identifiable, Sendable {
    case short
    case medium
    case long
    case extraLong

    public var id: String { rawValue }
}

public struct SeekStepPreferences: Equatable, Sendable, Codable {
    public var shortSeconds: Double = 5
    public var mediumSeconds: Double = 15
    public var longSeconds: Double = 60
    public var extraLongSeconds: Double = 300
    public var preferKeyframeSeek: Bool = true
    public var longPressBoostRate: Float = 2.0
    public var speedStep: Float = 0.25

    public init() {}

    public static let persistenceKey = "Orbiray.seekStepPreferences.v1"
    public static let legacySkipSecondsKey = "Orbiray.playback.skipSeconds"

    public static func load(defaults: UserDefaults = .standard) -> SeekStepPreferences {
        if let data = defaults.data(forKey: persistenceKey),
           let decoded = try? JSONDecoder().decode(SeekStepPreferences.self, from: data) {
            return decoded.sanitized()
        }
        var fallback = SeekStepPreferences()
        if defaults.object(forKey: legacySkipSecondsKey) != nil {
            let legacy = defaults.integer(forKey: legacySkipSecondsKey)
            if (1...60).contains(legacy) {
                fallback.shortSeconds = Double(legacy)
            }
        }
        return fallback.sanitized()
    }

    public func save(defaults: UserDefaults = .standard) {
        let clean = sanitized()
        if let data = try? JSONEncoder().encode(clean) {
            defaults.set(data, forKey: Self.persistenceKey)
        }
        defaults.set(Int(clean.shortSeconds.rounded()), forKey: Self.legacySkipSecondsKey)
    }

    public func sanitized() -> SeekStepPreferences {
        var copy = self
        copy.shortSeconds = copy.shortSeconds.isFinite ? min(max(copy.shortSeconds, 1), 60) : 5
        copy.mediumSeconds = copy.mediumSeconds.isFinite ? min(max(copy.mediumSeconds, 2), 180) : 15
        copy.longSeconds = copy.longSeconds.isFinite ? min(max(copy.longSeconds, 10), 600) : 60
        copy.extraLongSeconds = copy.extraLongSeconds.isFinite ? min(max(copy.extraLongSeconds, 30), 1800) : 300
        copy.longPressBoostRate = copy.longPressBoostRate.isFinite ? min(max(copy.longPressBoostRate, 1.25), 4.0) : 2.0
        copy.speedStep = copy.speedStep.isFinite ? min(max(copy.speedStep, 0.05), 1.0) : 0.25
        return copy
    }

    public func seconds(for tier: SeekTier) -> Double {
        switch tier {
        case .short: return shortSeconds
        case .medium: return mediumSeconds
        case .long: return longSeconds
        case .extraLong: return extraLongSeconds
        }
    }
}

// MARK: - 桌面窗口控制（置顶三态 / 透明度 / 无边框 / 播完动作 / 鼠标按键自定义）

public enum AlwaysOnTopMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case off
    case always
    case whilePlaying

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return uiText("不置顶", "Off")
        case .always: return uiText("始终置顶", "Always on Top")
        case .whilePlaying: return uiText("仅播放时置顶", "On Top While Playing")
        }
    }

    public var next: AlwaysOnTopMode {
        switch self {
        case .off: return .always
        case .always: return .whilePlaying
        case .whilePlaying: return .off
        }
    }
}

public enum PostPlaybackAction: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case pauseAtEnd
    case closeWindow
    case quitApp
    case sleepDisplay

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return uiText("无操作", "Do Nothing")
        case .pauseAtEnd: return uiText("播完暂停", "Pause at End")
        case .closeWindow: return uiText("播完关闭播放窗口", "Close Player Window")
        case .quitApp: return uiText("播完退出应用", "Quit Orbiray")
        case .sleepDisplay: return uiText("播完熄屏休眠", "Sleep Display")
        }
    }
}

public enum MacMouseClickAction: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case togglePlayPause
    case toggleFullscreen
    case toggleMute
    case screenshot
    case toggleAlwaysOnTop

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return uiText("无操作", "None")
        case .togglePlayPause: return uiText("播放 / 暂停", "Play / Pause")
        case .toggleFullscreen: return uiText("全屏切换", "Toggle Fullscreen")
        case .toggleMute: return uiText("静音切换", "Toggle Mute")
        case .screenshot: return uiText("无损截屏", "Lossless Screenshot")
        case .toggleAlwaysOnTop: return uiText("切换窗口置顶", "Cycle Always on Top")
        }
    }
}

public struct DesktopWindowPreferences: Equatable, Sendable, Codable {
    public var alwaysOnTop: AlwaysOnTopMode = .off
    public var windowOpacity: Double = 1.0
    public var borderlessMode: Bool = false
    public var postPlaybackAction: PostPlaybackAction = .none
    public var singleClickAction: MacMouseClickAction = .togglePlayPause
    public var doubleClickAction: MacMouseClickAction = .toggleFullscreen
    public var middleClickAction: MacMouseClickAction = .toggleMute

    public init() {}

    public static let persistenceKey = "Orbiray.desktopWindowPrefs.v1"

    public static func load(defaults: UserDefaults = .standard) -> DesktopWindowPreferences {
        guard let data = defaults.data(forKey: persistenceKey),
              var decoded = try? JSONDecoder().decode(DesktopWindowPreferences.self, from: data) else {
            return DesktopWindowPreferences()
        }
        decoded.windowOpacity = decoded.windowOpacity.isFinite ? min(max(decoded.windowOpacity, 0.25), 1.0) : 1.0
        return decoded
    }

    public func save(defaults: UserDefaults = .standard) {
        var copy = self
        copy.windowOpacity = copy.windowOpacity.isFinite ? min(max(copy.windowOpacity, 0.25), 1.0) : 1.0
        if let data = try? JSONEncoder().encode(copy) {
            defaults.set(data, forKey: Self.persistenceKey)
        }
    }
}

// MARK: - 自定义常驻 OSD 状态浮层偏好（时钟 / 电量 / 剩余时间 / 实时规格）

public struct StatusOSDOverlayPreferences: Equatable, Sendable, Codable {
    public var enabled: Bool = false
    public var showSystemClock: Bool = true
    public var showRemainingAndEndTime: Bool = true
    public var showBatteryLevel: Bool = true
    public var showPlaybackSpecs: Bool = false

    public init() {}

    public static let persistenceKey = "Orbiray.statusOSDPrefs.v1"

    public static func load(defaults: UserDefaults = .standard) -> StatusOSDOverlayPreferences {
        guard let data = defaults.data(forKey: persistenceKey),
              let decoded = try? JSONDecoder().decode(StatusOSDOverlayPreferences.self, from: data) else {
            return StatusOSDOverlayPreferences()
        }
        return decoded
    }

    public func save(defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.persistenceKey)
        }
    }
}

// MARK: - 自定义按剧集 / 全局固定跳过片头与片尾秒数

public struct IntroOutroSkipRule: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    /// 匹配键：可为剧集目录名/标题关键字，`global` 表示全局默认规则。
    public var scopeKey: String
    public var displayName: String
    public var introSkipSeconds: Double
    public var outroSkipSeconds: Double
    public var autoSkipIntro: Bool

    public init(
        id: String = UUID().uuidString,
        scopeKey: String,
        displayName: String,
        introSkipSeconds: Double = 0,
        outroSkipSeconds: Double = 0,
        autoSkipIntro: Bool = false
    ) {
        self.id = id
        self.scopeKey = scopeKey
        self.displayName = displayName
        self.introSkipSeconds = introSkipSeconds.isFinite ? min(max(introSkipSeconds, 0), 600) : 0
        self.outroSkipSeconds = outroSkipSeconds.isFinite ? min(max(outroSkipSeconds, 0), 600) : 0
        self.autoSkipIntro = autoSkipIntro
    }
}

@MainActor
public final class IntroOutroSkipRuleStore: ObservableObject {
    public static let shared = IntroOutroSkipRuleStore()

    @Published public private(set) var rules: [IntroOutroSkipRule] {
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private static let storageKey = "Orbiray.introOutroSkipRules.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([IntroOutroSkipRule].self, from: data) {
            self.rules = decoded
        } else {
            self.rules = []
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    public func upsert(_ rule: IntroOutroSkipRule) {
        let key = rule.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        var normalized = rule
        normalized.scopeKey = key
        normalized.introSkipSeconds = rule.introSkipSeconds.isFinite ? min(max(rule.introSkipSeconds, 0), 600) : 0
        normalized.outroSkipSeconds = rule.outroSkipSeconds.isFinite ? min(max(rule.outroSkipSeconds, 0), 600) : 0
        let firstMatchIdx = rules.firstIndex(where: { $0.id == normalized.id || $0.scopeKey == key })
        // 先删除所有冲突的同 id 或同 scopeKey 条目，彻底杜绝重复 ID 破坏 SwiftUI ForEach。
        rules.removeAll { $0.id == normalized.id || $0.scopeKey == key }
        if let idx = firstMatchIdx {
            rules.insert(normalized, at: min(idx, rules.count))
        } else {
            rules.append(normalized)
        }
    }

    public func remove(id: String) {
        rules.removeAll { $0.id == id }
    }

    public func matchingRule(for scopeCandidates: [String]) -> IntroOutroSkipRule? {
        let cleaned = scopeCandidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for cand in cleaned {
            if let exact = rules.first(where: { $0.scopeKey == cand }) {
                return exact
            }
        }
        for cand in cleaned {
            if let partial = rules.first(where: { $0.scopeKey != "global" && cand.contains($0.scopeKey) }) {
                return partial
            }
        }
        return rules.first(where: { $0.scopeKey == "global" })
    }

    /// 结合自定义片头/片尾秒数合成 `MediaSegment`，弥补无章节标记片源无法跳过片头片尾的不足。
    public func synthesizedSegments(for scopeCandidates: [String], duration: Double) -> [MediaSegment] {
        guard duration.isFinite, duration > 60,
              let rule = matchingRule(for: scopeCandidates) else {
            return []
        }
        var out: [MediaSegment] = []
        if rule.introSkipSeconds >= 5 && rule.introSkipSeconds < duration * 0.45 {
            out.append(MediaSegment(kind: .intro, startTime: 0, endTime: rule.introSkipSeconds))
        }
        if rule.outroSkipSeconds >= 5 && rule.outroSkipSeconds < duration * 0.45 {
            out.append(MediaSegment(kind: .outro, startTime: max(0, duration - rule.outroSkipSeconds), endTime: duration))
        }
        return out
    }
}
