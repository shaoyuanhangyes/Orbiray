import CorePlayer
import Foundation
import Combine

public enum PlaybackTimeFormatter {
    public static let standardRates: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0]

    public static var configuredSkipSeconds: Double {
        if UserDefaults.standard.data(forKey: SeekStepPreferences.persistenceKey) != nil {
            return SeekStepPreferences.load().shortSeconds
        }
        let saved = UserDefaults.standard.integer(forKey: "Orbiray.playback.skipSeconds")
        if [5, 10, 15, 30, 60].contains(saved) {
            return Double(saved)
        }
        return 10
    }

    public static var preferKeyframeSeek: Bool {
        SeekStepPreferences.load().preferKeyframeSeek
    }

    public static func skipSymbol(forward: Bool) -> String {
        let secs = Int(configuredSkipSeconds.rounded())
        switch secs {
        case 5: return forward ? "goforward.5" : "gobackward.5"
        case 10: return forward ? "goforward.10" : "gobackward.10"
        case 15: return forward ? "goforward.15" : "gobackward.15"
        case 30: return forward ? "goforward.30" : "gobackward.30"
        case 45: return forward ? "goforward.45" : "gobackward.45"
        case 60: return forward ? "goforward.60" : "gobackward.60"
        case 75: return forward ? "goforward.75" : "gobackward.75"
        case 90: return forward ? "goforward.90" : "gobackward.90"
        default: return forward ? "goforward" : "gobackward"
        }
    }

    public static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func formatDelta(_ deltaSeconds: Double) -> String {
        guard deltaSeconds.isFinite else { return "+0s" }
        let sign = deltaSeconds >= 0 ? "+" : "-"
        let absSecs = Int(abs(deltaSeconds).rounded())
        if absSecs >= 60 {
            return "\(sign)\(absSecs / 60):\(String(format: "%02d", absSecs % 60))"
        }
        return "\(sign)\(absSecs)s"
    }

    private static let endTimeFormatterLock = NSLock()
    private static let endTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    public static func estimatedEndTimeText(remainingSeconds: Double, rate: Float = 1.0) -> String? {
        guard remainingSeconds.isFinite, remainingSeconds > 10 else { return nil }
        let effectiveRate = Double(max(0.25, rate))
        let endDate = Date().addingTimeInterval(remainingSeconds / effectiveRate)
        endTimeFormatterLock.lock()
        let text = endTimeFormatter.string(from: endDate)
        endTimeFormatterLock.unlock()
        return text
    }

    public static func formatRate(_ rate: Float) -> String {
        if rate == floor(rate) {
            return String(format: "%.0fx", rate)
        }
        let formatted = String(format: "%.2f", rate)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        return "\(formatted)x"
    }
}

/// 统一播控 HUD 显隐控制器（支持鼠标移入唤醒、移出窗口隐藏、全屏/播放中定时自动隐藏与交互锁定）。
@MainActor
public final class HUDVisibilityController: ObservableObject {
    @Published public private(set) var isVisible: Bool = true
    /// 移动端点按锁屏后同步给外层播放器以隐藏跳过片头与连播浮层。
    @Published public var isLocked: Bool = false
    /// 拖拽进度条或展开音轨/字幕弹窗时置 true，防止操作中途误隐藏。
    private var interactionLockReasons: Set<String> = []
    public var isInteractionLocked: Bool {
        get { !interactionLockReasons.isEmpty }
        set { setInteractionLocked(newValue, reason: "default") }
    }

    public func setInteractionLocked(_ locked: Bool, reason: String) {
        if locked {
            interactionLockReasons.insert(reason)
        } else {
            interactionLockReasons.remove(reason)
        }
    }
    private let autoHideDelay: TimeInterval
    private let fullScreenAutoHideDelay: TimeInterval
    private var hideTask: Task<Void, Never>?

    public init(autoHideDelay: TimeInterval = 3.0, fullScreenAutoHideDelay: TimeInterval? = nil) {
        self.autoHideDelay = autoHideDelay
        self.fullScreenAutoHideDelay = fullScreenAutoHideDelay ?? min(2.0, max(0.5, autoHideDelay))
    }

    public func reveal(isPlaying: Bool, isFullScreen: Bool = false) {
        isVisible = true
        scheduleAutoHide(isPlaying: isPlaying, isFullScreen: isFullScreen)
    }

    public func toggle(isPlaying: Bool, isFullScreen: Bool = false) {
        if isVisible {
            hide()
        } else {
            reveal(isPlaying: isPlaying, isFullScreen: isFullScreen)
        }
    }

    public func hide() {
        hideTask?.cancel()
        hideTask = nil
        guard !isInteractionLocked else { return }
        isVisible = false
    }

    /// 鼠标移出播放窗口时无论播放还是暂停，短延迟后隐藏标题栏与播放控制栏。
    public func hideAfterMouseExit(delay: TimeInterval = 0.2) {
        hideTask?.cancel()
        guard !isInteractionLocked else { return }
        let delayNs = UInt64(max(0.05, delay) * 1_000_000_000)
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, !self.isInteractionLocked else { return }
            self.isVisible = false
        }
    }

    public func scheduleAutoHide(isPlaying: Bool, isFullScreen: Bool = false) {
        hideTask?.cancel()
        guard isPlaying else { return }
        let delay = isFullScreen ? max(0.4, fullScreenAutoHideDelay) : max(0.5, autoHideDelay)
        let delayNs = UInt64(delay * 1_000_000_000)
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, !self.isInteractionLocked else { return }
            self.isVisible = false
        }
    }
}
