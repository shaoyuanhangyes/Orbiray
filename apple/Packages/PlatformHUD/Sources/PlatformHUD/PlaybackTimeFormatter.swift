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

/// 统一播控 HUD 显隐控制器（支持播放中定时自动隐藏与交互唤醒）。
@MainActor
public final class HUDVisibilityController: ObservableObject {
    @Published public private(set) var isVisible: Bool = true
    private let autoHideDelay: TimeInterval
    private var hideTask: Task<Void, Never>?

    public init(autoHideDelay: TimeInterval = 3.0) {
        self.autoHideDelay = autoHideDelay
    }

    public func reveal(isPlaying: Bool) {
        isVisible = true
        scheduleAutoHide(isPlaying: isPlaying)
    }

    public func toggle(isPlaying: Bool) {
        if isVisible {
            hide()
        } else {
            reveal(isPlaying: isPlaying)
        }
    }

    public func hide() {
        hideTask?.cancel()
        hideTask = nil
        isVisible = false
    }

    public func scheduleAutoHide(isPlaying: Bool) {
        hideTask?.cancel()
        guard isPlaying else { return }
        let delayNs = UInt64(max(0.5, autoHideDelay) * 1_000_000_000)
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            self?.isVisible = false
        }
    }
}
