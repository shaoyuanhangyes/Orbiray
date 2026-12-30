import CorePlayer
import SwiftUI

/// macOS 播控栏（OSC）布局风格，对标 IINA。
public enum MacOSCStyle: String, CaseIterable, Identifiable, Sendable, Codable {
    case floating
    case bottomBar
    case topAndBottom
    case minimal

    public var id: String { rawValue }
    public static let storageKey = "Orbiray.mac.oscStyle"

    public var displayName: String {
        switch self {
        case .floating: return uiText("悬浮胶囊（默认）", "Floating Pill (Default)")
        case .bottomBar: return uiText("底部通栏", "Docked Bottom Bar")
        case .topAndBottom: return uiText("顶部标题 + 底部通栏", "Top Title + Bottom Bar")
        case .minimal: return uiText("极简进度条", "Minimal")
        }
    }
}

/// macOS 触控板双指滑动 / 滚轮动作映射。
public enum MacScrollAction: String, CaseIterable, Identifiable, Sendable, Codable {
    case seek
    case volume
    case none

    public var id: String { rawValue }
    public static let horizontalKey = "Orbiray.mac.horizontalScrollAction"
    public static let verticalKey = "Orbiray.mac.verticalScrollAction"

    public var displayName: String {
        switch self {
        case .seek: return uiText("快进 / 快退", "Seek")
        case .volume: return uiText("调节音量", "Volume")
        case .none: return uiText("无动作", "None")
        }
    }
}

#if os(macOS)
import AppKit

/// 捕获 macOS 触控板双指左右/上下滑动、鼠标滚轮与双指捏合缩放手势（不阻断 SwiftUI 单击/双击与右键菜单）。
public struct MacGestureCaptureView: NSViewRepresentable {
    public var isEnabled: Bool
    public var horizontalAction: MacScrollAction
    public var verticalAction: MacScrollAction
    public var onSeekDelta: (Double) -> Void
    public var onVolumeDelta: (Float) -> Void
    public var onZoomDelta: (Double) -> Void

    public init(
        isEnabled: Bool = true,
        horizontalAction: MacScrollAction = .seek,
        verticalAction: MacScrollAction = .volume,
        onSeekDelta: @escaping (Double) -> Void,
        onVolumeDelta: @escaping (Float) -> Void,
        onZoomDelta: @escaping (Double) -> Void
    ) {
        self.isEnabled = isEnabled
        self.horizontalAction = horizontalAction
        self.verticalAction = verticalAction
        self.onSeekDelta = onSeekDelta
        self.onVolumeDelta = onVolumeDelta
        self.onZoomDelta = onZoomDelta
    }

    public func makeNSView(context: Context) -> GestureCaptureNSView {
        let view = GestureCaptureNSView()
        updateNSView(view, context: context)
        return view
    }

    public func updateNSView(_ nsView: GestureCaptureNSView, context: Context) {
        nsView.isGestureEnabled = isEnabled
        nsView.horizontalAction = horizontalAction
        nsView.verticalAction = verticalAction
        nsView.onSeekDelta = onSeekDelta
        nsView.onVolumeDelta = onVolumeDelta
        nsView.onZoomDelta = onZoomDelta
    }

    public final class GestureCaptureNSView: NSView {
        var isGestureEnabled: Bool = true
        var horizontalAction: MacScrollAction = .seek
        var verticalAction: MacScrollAction = .volume
        var onSeekDelta: ((Double) -> Void)?
        var onVolumeDelta: ((Float) -> Void)?
        var onZoomDelta: ((Double) -> Void)?

        private var scrollMonitor: Any?
        private var magnifyMonitor: Any?
        private var accumulatedSeekX: CGFloat = 0
        private var accumulatedVolY: CGFloat = 0

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitors()
            guard window != nil else { return }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.shouldHandle(event) else { return event }
                self.handleScroll(event)
                return event
            }
            magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
                guard let self, self.shouldHandle(event) else { return event }
                if abs(event.magnification) > 0.001 {
                    self.onZoomDelta?(Double(event.magnification) * 0.85)
                }
                return nil
            }
        }

        private func removeMonitors() {
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            if let magnifyMonitor { NSEvent.removeMonitor(magnifyMonitor) }
            scrollMonitor = nil
            magnifyMonitor = nil
        }

        deinit {
            removeMonitors()
        }

        private func shouldHandle(_ event: NSEvent) -> Bool {
            guard isGestureEnabled,
                  let win = window,
                  event.window === win,
                  win.isKeyWindow,
                  win.attachedSheet == nil else {
                return false
            }
            // 仅在事件落在本视图区域内时处理（忽略弹窗与外部滚动列表）
            let loc = convert(event.locationInWindow, from: nil)
            return bounds.contains(loc)
        }

        private func handleScroll(_ event: NSEvent) {
            if event.phase == .began || event.phase == .ended || event.phase == .cancelled {
                accumulatedSeekX = 0
                accumulatedVolY = 0
            }
            // 忽略惯性尾滑，防止松手后进度条继续乱漂
            if event.momentumPhase != [] { return }
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }

            let isHorizontal = abs(dx) > abs(dy) * 1.2
            let action = isHorizontal ? horizontalAction : verticalAction
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            // 归一化自然滚动方向：物理双指上推恒增音量/快进，物理双指右滑恒快进
            let invert: CGFloat = event.isDirectionInvertedFromDevice ? -1.0 : 1.0
            let physicalRight = -dx * invert
            let physicalUp = dy * invert

            switch action {
            case .none:
                break
            case .seek:
                let delta = (isHorizontal ? physicalRight : physicalUp) * scale
                accumulatedSeekX += delta
                if abs(accumulatedSeekX) >= 18 {
                    let steps = Double(accumulatedSeekX / 18.0)
                    accumulatedSeekX = 0
                    onSeekDelta?(steps * 2.0)
                }
            case .volume:
                let delta = (isHorizontal ? physicalRight : physicalUp) * scale
                accumulatedVolY += delta
                if abs(accumulatedVolY) >= 12 {
                    let steps = Float(accumulatedVolY / 12.0)
                    accumulatedVolY = 0
                    onVolumeDelta?(steps * 0.025)
                }
            }
        }
    }
}
#endif
