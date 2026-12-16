import Foundation
import Combine

public enum PlaybackTimeFormatter {
    public static let standardRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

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
    /// 拖拽进度条或展开音轨/字幕弹窗时置 true，防止操作中途误隐藏。
    public var isInteractionLocked: Bool = false
    private let autoHideDelay: TimeInterval
    private var hideTask: Task<Void, Never>?

    public init(autoHideDelay: TimeInterval = 3.0) {
        self.autoHideDelay = autoHideDelay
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
        guard isPlaying || isFullScreen else { return }
        let delayNs = UInt64((isFullScreen ? 0.5 : max(0.5, autoHideDelay)) * 1_000_000_000)
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, !self.isInteractionLocked else { return }
            self.isVisible = false
        }
    }
}
