import CorePlayer
import SwiftUI

/// iOS / iPadOS 触摸手势状态与播控 HUD：
/// 支持轴锁定左滑亮度（带浮层指示）、右滑音量（带浮层指示）、横向滑动 Seek（带增量与章节名）、
/// 真长按（≥0.35s）2x 倍速、左右双击快退/快进连击波纹、双指捏合切换铺满与屏幕防误触锁定。
public struct IOSHUDGestureState: Equatable, Sendable {
    public var brightness: Double
    public var volume: Double
    public var isBoost2xActive: Bool
    public var seekPreviewSeconds: Double?

    public init(
        brightness: Double = 0.7,
        volume: Double = 0.7,
        isBoost2xActive: Bool = false,
        seekPreviewSeconds: Double? = nil
    ) {
        self.brightness = brightness
        self.volume = volume
        self.isBoost2xActive = isBoost2xActive
        self.seekPreviewSeconds = seekPreviewSeconds
    }

    public mutating func applyVerticalDrag(deltaY: Double, isLeftHalf: Bool) {
        let delta = -deltaY / 250.0
        if isLeftHalf {
            brightness = max(0.0, min(1.0, brightness + delta))
        } else {
            volume = max(0.0, min(1.0, volume + delta))
        }
    }

    public mutating func applyHorizontalSeek(deltaX: Double, baseTime: Double, duration: Double) {
        let offset = deltaX * 0.4
        let upper = max(duration, 0)
        seekPreviewSeconds = max(0, upper > 0 ? min(baseTime + offset, upper) : baseTime + offset)
    }
}

public struct PlayerQueue {
    public let title: String
    public let labels: [String]
    public let selected: Int
    public let autoPlayNext: Bool
    public let select: (Int) -> Void
    public init(title: String, labels: [String], selected: Int, autoPlayNext: Bool = false, select: @escaping (Int) -> Void) {
        self.title = title
        self.labels = labels
        self.selected = selected
        self.autoPlayNext = autoPlayNext
        self.select = select
    }
}
private struct QueueKey: EnvironmentKey {
    static let defaultValue = PlayerQueue(title: "", labels: [], selected: 0) { _ in }
}
private struct PlayerSessionIDKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}
private struct PlayerMinimizedToPiPKey: EnvironmentKey {
    static let defaultValue: Bool = false
}
public extension EnvironmentValues {
    var playerQueue: PlayerQueue {
        get { self[QueueKey.self] }
        set { self[QueueKey.self] = newValue }
    }
    var playerSessionID: UUID? {
        get { self[PlayerSessionIDKey.self] }
        set { self[PlayerSessionIDKey.self] = newValue }
    }
    var isPlayerMinimizedToPiP: Bool {
        get { self[PlayerMinimizedToPiPKey.self] }
        set { self[PlayerMinimizedToPiPKey.self] = newValue }
    }
}

#if os(iOS)
import AVKit
import MediaPlayer

/// 轻量系统音量桥接：通过隐藏的 `MPVolumeView` 滑块调节真实系统音量，避免 App 内音量滑到 0 后无法被物理音量键恢复。
@MainActor
private final class IOSSystemVolumeBridge {
    private lazy var volumeView: MPVolumeView = {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.alpha = 0.001
        return view
    }()

    var currentOutputVolume: Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    @discardableResult
    func setSystemVolume(_ value: Float) -> Bool {
        let clamped = max(0, min(1, value))
        if volumeView.superview == nil,
           let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: \.isKeyWindow) {
            window.addSubview(volumeView)
        }
        guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else {
            return false
        }
        slider.setValue(clamped, animated: false)
        slider.sendActions(for: .valueChanged)
        return true
    }

    func detach() {
        volumeView.removeFromSuperview()
    }
}

public struct IOSHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var onDismiss: (() -> Void)?
    public var onSearchOnlineSubtitle: (() -> Void)?
    public var onScreenshot: (() -> Void)?
    public var onToggleMusicMode: (() -> Void)?
    public var onOpenSubtitleBrowser: (() -> Void)?
    public var onOpenCaptureTools: (() -> Void)?
    public var onOpenSceneBrowser: (() -> Void)?
    public var onOpenCast: (() -> Void)?
    public var onSharePlay: (() -> Void)?
    public var mediaKey: String

    @Environment(\.playerQueue) private var queue
    @Environment(\.playerSessionID) private var playerSessionID
    @Environment(\.isPlayerMinimizedToPiP) private var isPlayerMinimizedToPiP
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var bookmarkStore = PlaybackBookmarkStore.shared
    @ObservedObject private var audioRoute = AudioRouteLatencyManager.shared
    @ObservedObject private var externalDisplay = ExternalDisplayCoordinator.shared
    @State private var panel: Panel?
    @State private var scrubbing: Double?
    @State private var scrubStartTime: Double = 0
    @State private var scrubLastDragX: CGFloat?
    @State private var scrubSpeedFactor: Double = 1.0
    @State private var lastScrubChapterID: Int?
    @State private var pipCoordinator: ApplePictureInPictureCoordinator?
    @AppStorage(MPVPiPPreferences.autoBackgroundPiPKey) private var autoBackgroundPiPEnabled = true
    @State private var lastVRDragTranslation: CGSize = .zero
    @State private var lastVRApplyUptime: TimeInterval = 0
    @State private var didDragVR = false
    @State private var scrubThumbnail: CGImage?
    @State private var scrubThumbnailTask: Task<Void, Never>?
    @State private var lastThumbnailRequestKey: String?
    @State private var notice: String?
    @State private var importing = false
    @State private var isLocked = false
    @State private var showUnlockPill = false
    @State private var unlockHideTask: Task<Void, Never>?
    @State private var showRemainingTime = true
    @State private var signalSnapshot = PlaybackSignal()
    private enum Panel { case settings, episodes, rate, audio, subtitles, aspect, chapters, advanced, info }
    private enum ActiveDragAxis { case seek, brightness, volume }
    @State private var activeDragAxis: ActiveDragAxis?
    @State private var dragStartBrightness: Double = 0.7
    @State private var dragStartVolume: Double = 0.7
    @State private var activeGauge: (icon: String, value: Double, isLeft: Bool)?
    @State private var gestureState = IOSHUDGestureState()
    @State private var normalRateBeforeBoost: Float = 1.0
    @State private var singleTapTask: Task<Void, Never>?
    @State private var lastGestureEndUptime: TimeInterval = 0
    @State private var systemVolumeBridge = IOSSystemVolumeBridge()
    @State private var dragStartTime: Double = 0
    @State private var doubleTapAccumulated: Int = 0
    @State private var doubleTapIsForward: Bool = true
    @State private var doubleTapHideTask: Task<Void, Never>?
    @State private var pinchAppliedForGesture = false
    @GestureState private var isLongPressing = false
    @GestureState private var isDraggingBackdrop = false
    @GestureState private var isPinching = false
    @GestureState private var isScrubbingTimeline = false

    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController,
        title: String = "",
        mediaKey: String = "",
        onDismiss: (() -> Void)? = nil,
        onSearchOnlineSubtitle: (() -> Void)? = nil,
        onScreenshot: (() -> Void)? = nil,
        onToggleMusicMode: (() -> Void)? = nil,
        onOpenSubtitleBrowser: (() -> Void)? = nil,
        onOpenCaptureTools: (() -> Void)? = nil,
        onOpenSceneBrowser: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil,
        onSharePlay: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.visibility = visibility
        self.title = title
        self.mediaKey = mediaKey
        self.onDismiss = onDismiss
        self.onSearchOnlineSubtitle = onSearchOnlineSubtitle
        self.onScreenshot = onScreenshot
        self.onToggleMusicMode = onToggleMusicMode
        self.onOpenSubtitleBrowser = onOpenSubtitleBrowser
        self.onOpenCaptureTools = onOpenCaptureTools
        self.onOpenSceneBrowser = onOpenSceneBrowser
        self.onOpenCast = onOpenCast
        self.onSharePlay = onSharePlay
    }

    private var activeWindowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
    }

    private var skipSeconds: Double {
        PlaybackTimeFormatter.configuredSkipSeconds
    }

    public var body: some View {
        GeometryReader { proxy in
            let safe = currentWindowSafeArea
            ZStack {
                if isLocked {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            showUnlockPill.toggle()
                            unlockHideTask?.cancel()
                            if showUnlockPill {
                                unlockHideTask = Task {
                                    try? await Task.sleep(for: .seconds(3))
                                    if !Task.isCancelled { showUnlockPill = false }
                                }
                            }
                        }
                    if showUnlockPill {
                        VStack {
                            HStack {
                                Spacer()
                                Button {
                                    isLocked = false
                                    visibility.isLocked = false
                                    showUnlockPill = false
                                    reveal()
                                } label: {
                                    Label(uiText("点击解锁", "Unlock"), systemImage: "lock.open.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 10)
                                }
                                .glassCapsule()
                                Spacer()
                            }
                            .padding(.top, max(safe.top + 14, 24))
                            Spacer()
                        }
                        .transition(.opacity)
                    }
                } else {
                    gestureBackdrop(proxy: proxy)
                }

                // 真长按加速胶囊（严格避开灵动岛 / 刘海，遵循 SeekStepPreferences 配置倍率）
                if gestureState.isBoost2xActive {
                    let boostLabel = PlaybackTimeFormatter.formatRate(SeekStepPreferences.load().longPressBoostRate)
                    Label(uiText("\(boostLabel) 倍速播放", "\(boostLabel) Speed"), systemImage: "forward.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, max(safe.top + 10, 24))
                }

                // 亮度 / 音量 垂直滑条视觉浮层
                if let gauge = activeGauge {
                    VStack(spacing: 10) {
                        Image(systemName: gauge.icon)
                            .font(.system(size: 18, weight: .semibold))
                        ZStack(alignment: .bottom) {
                            Capsule().fill(.white.opacity(0.24)).frame(width: 6, height: 112)
                            Capsule().fill(.white).frame(width: 6, height: max(4, 112 * gauge.value))
                        }
                        Text("\(Int((gauge.value * 100).rounded()))%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(.white.opacity(0.18), lineWidth: 0.7)
                    )
                    .frame(maxWidth: .infinity, alignment: gauge.isLeft ? .leading : .trailing)
                    .padding(.horizontal, max(max(safe.left, safe.right) + 28, 36))
                    .allowsHitTesting(false)
                }

                // 双击快进/快退波纹提示
                if doubleTapAccumulated > 0 {
                    HStack {
                        if doubleTapIsForward { Spacer() }
                        VStack(spacing: 6) {
                            Image(systemName: doubleTapIsForward ? "goforward" : "gobackward")
                                .font(.system(size: 24, weight: .semibold))
                            Text("\(doubleTapIsForward ? "+" : "-")\(doubleTapAccumulated)s")
                                .font(.subheadline.bold().monospacedDigit())
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.horizontal, max(max(safe.left, safe.right) + 40, 48))
                        if !doubleTapIsForward { Spacer() }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // 横向滑动 Seek 预览（含时间增量 + 当前章节名）
                if let preview = gestureState.seekPreviewSeconds {
                    VStack(spacing: 6) {
                        if let chap = controller.currentChapter(at: preview)?.title {
                            Text(chap)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(1)
                        }
                        HStack(spacing: 8) {
                            Text(PlaybackTimeFormatter.format(preview))
                                .font(.title3.monospacedDigit().weight(.bold))
                            let delta = preview - dragStartTime
                            if abs(delta) >= 1 {
                                Text("(\(PlaybackTimeFormatter.formatDelta(delta)))")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(.ultraThinMaterial, in: Capsule())
                    .allowsHitTesting(false)
                }

                if !isLocked && !controller.isPictureInPictureActive && panel == nil && (visibility.isVisible || scrubbing != nil) {
                    controls(proxy.size)
                }
                if let panel, !isLocked && !controller.isPictureInPictureActive {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { self.panel = nil }
                    popup(panel, size: proxy.size)
                }
                if let notice {
                    Text(notice)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassCapsule()
                        .task(id: notice) {
                            try? await Task.sleep(for: .seconds(2))
                            if !Task.isCancelled { self.notice = nil }
                        }
                }
            }
            .foregroundStyle(.white)
            .tint(.white)
            .buttonStyle(.plain)
            .environment(\.colorScheme, .dark)
            .animation(.easeOut(duration: 0.16), value: visibility.isVisible)
            .animation(.easeOut(duration: 0.16), value: panel)
            .animation(.easeOut(duration: 0.14), value: doubleTapAccumulated)
            .background {
                IPadKeyboardAndTrackpadBridge(
                    isEnabled: !isLocked && !isPlayerMinimizedToPiP && panel == nil,
                    onTogglePlayPause: {
                        IOSHaptics.impact(.light)
                        controller.togglePlayPause()
                        reveal()
                    },
                    onSeekDelta: { delta in
                        IOSHaptics.selection()
                        controller.seekBy(delta: delta, exact: false)
                        reveal()
                    },
                    onVolumeDelta: { delta in
                        let next = max(0, min(1, Double(systemVolumeBridge.currentOutputVolume) + delta))
                        if !systemVolumeBridge.setSystemVolume(Float(next)) {
                            controller.setVolume(Float(next))
                        }
                        reveal()
                    },
                    onToggleMute: {
                        controller.toggleMute()
                        notice = controller.isMuted ? uiText("已静音", "Muted") : uiText("已取消静音", "Unmuted")
                    },
                    onCycleAspect: {
                        controller.cycleVideoAspectMode()
                        notice = controller.videoAspectMode.displayName
                    },
                    onStepRate: { delta in
                        let rates = PlaybackTimeFormatter.standardRates
                        let curIdx = rates.firstIndex(where: { abs($0 - controller.playbackRate) < 0.05 }) ?? 2
                        let nextIdx = max(0, min(rates.count - 1, curIdx + delta))
                        controller.setRate(rates[nextIdx])
                        notice = PlaybackTimeFormatter.formatRate(rates[nextIdx])
                    },
                    onCycleSubtitle: {
                        let tracks = controller.subtitleTracks
                        guard !tracks.isEmpty else {
                            controller.selectSubtitleTrack(id: -1)
                            notice = uiText("关闭字幕", "Subtitles Off")
                            return
                        }
                        if let cur = tracks.firstIndex(where: \.isSelected) {
                            if cur + 1 < tracks.count {
                                let next = tracks[cur + 1]
                                controller.selectSubtitleTrack(id: next.id)
                                notice = MediaTrackFormatter.displayTitle(for: next)
                            } else {
                                controller.selectSubtitleTrack(id: -1)
                                notice = uiText("关闭字幕", "Subtitles Off")
                            }
                        } else {
                            let first = tracks[0]
                            controller.selectSubtitleTrack(id: first.id)
                            notice = MediaTrackFormatter.displayTitle(for: first)
                        }
                    },
                    onCycleAudio: {
                        guard controller.audioTracks.count > 1,
                              let cur = controller.audioTracks.firstIndex(where: \.isSelected) else { return }
                        let next = controller.audioTracks[(cur + 1) % controller.audioTracks.count]
                        controller.selectAudioTrack(id: next.id)
                        notice = MediaTrackFormatter.displayTitle(for: next)
                    },
                    onDismiss: { onDismiss?() }
                )
                .frame(width: 0, height: 0)
            }
        }
        .ignoresSafeArea()
        .onAppear {
            gestureState.volume = Double(systemVolumeBridge.currentOutputVolume)
            gestureState.brightness = Double(activeWindowScene?.screen.brightness ?? 0.7)
            if controller.activeBackendType == .mpv && !controller.isPictureInPictureActive {
                controller.mpvBackend.setBackgroundVideoSuspended(false)
            }
            ensurePiPCoordinator().sync(autoStartEnabled: autoBackgroundPiPEnabled)
        }
        .onChange(of: controller.state.isPlaying) { _, playing in
            if playing {
                if visibility.isVisible && panel == nil && scrubbing == nil {
                    visibility.scheduleAutoHide(isPlaying: true)
                }
            } else {
                visibility.reveal(isPlaying: false)
            }
        }
        .onChange(of: controller.currentMediaURL) { _, _ in
            scrubThumbnailTask?.cancel()
            scrubThumbnailTask = nil
            scrubThumbnail = nil
            lastThumbnailRequestKey = nil
        }
        .modifier(iosPiPObserverModifier)
        .onChange(of: isLocked) { _, locked in
            visibility.isLocked = locked
            if locked {
                cancelLongPressBoost()
                clearBackdropDragState()
                singleTapTask?.cancel()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                cancelLongPressBoost()
                clearBackdropDragState()
            } else {
                // 回前台兜底：若用户在后台关闭了 MPV 小窗，确保主屏恢复 gpu-next 渲染并重新预热自动 PiP。
                if controller.activeBackendType == .mpv && !controller.isPictureInPictureActive {
                    controller.mpvBackend.setBackgroundVideoSuspended(false)
                }
                ensurePiPCoordinator().sync(autoStartEnabled: autoBackgroundPiPEnabled)
            }
        }
        .onChange(of: isLongPressing) { _, active in
            if !active {
                cancelLongPressBoost()
            }
        }
        .onChange(of: isDraggingBackdrop) { _, active in
            if !active {
                clearBackdropDragState()
            }
        }
        .onChange(of: isPinching) { _, active in
            if active {
                cancelLongPressBoost()
                clearBackdropDragState()
            } else {
                pinchAppliedForGesture = false
                lastGestureEndUptime = ProcessInfo.processInfo.systemUptime
            }
        }
        .onChange(of: isScrubbingTimeline) { _, active in
            if !active && scrubbing != nil {
                scrubThumbnailTask?.cancel()
                scrubThumbnailTask = nil
                scrubThumbnail = nil
                lastThumbnailRequestKey = nil
                scrubLastDragX = nil
                scrubSpeedFactor = 1.0
                lastScrubChapterID = nil
                scrubbing = nil
                updateIOSInteractionLock()
                reveal()
            }
        }
        .onDisappear {
            visibility.isLocked = false
            visibility.setInteractionLocked(false, reason: "iosHUD")
            cancelLongPressBoost()
            clearBackdropDragState()
            singleTapTask?.cancel()
            unlockHideTask?.cancel()
            doubleTapHideTask?.cancel()
            scrubThumbnailTask?.cancel()
            systemVolumeBridge.detach()
            cleanupPiP()
        }
        .onChange(of: panel) { _, value in
            singleTapTask?.cancel()
            updateIOSInteractionLock()
            if value == nil { reveal() }
        }
        .onChange(of: scrubbing) { _, _ in
            singleTapTask?.cancel()
            updateIOSInteractionLock()
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                guard ["ass","ssa","srt","vtt","smi","sami","sub","sup","idx"].contains(url.pathExtension.lowercased()) else {
                    notice = uiText("请选择字幕文件", "Select a subtitle file")
                    return
                }
                try controller.importSubtitle(url)
                panel = nil
            } catch { notice = uiText("无法读取所选字幕", "Failed to load subtitle") }
        }
    }

    private func updateIOSInteractionLock() {
        visibility.setInteractionLocked(panel != nil || scrubbing != nil, reason: "iosHUD")
    }

    private func scheduleSingleTapToggleHUD() {
        singleTapTask?.cancel()
        guard panel == nil, scrubbing == nil, !isLocked, !gestureState.isBoost2xActive, activeDragAxis == nil else { return }
        if ProcessInfo.processInfo.systemUptime - lastGestureEndUptime < 0.20 {
            return
        }
        singleTapTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled,
                  !isLocked,
                  panel == nil,
                  scrubbing == nil,
                  !gestureState.isBoost2xActive,
                  !isLongPressing,
                  activeDragAxis == nil,
                  ProcessInfo.processInfo.systemUptime - lastGestureEndUptime >= 0.20 else { return }
            visibility.toggle(isPlaying: controller.state.isPlaying)
        }
    }

    private func clearBackdropDragState() {
        if activeDragAxis != nil || didDragVR {
            lastGestureEndUptime = ProcessInfo.processInfo.systemUptime
        }
        gestureState.seekPreviewSeconds = nil
        activeDragAxis = nil
        activeGauge = nil
        lastVRDragTranslation = .zero
        didDragVR = false
    }

    private func gestureBackdrop(proxy: GeometryProxy) -> some View {
        let width = max(1, proxy.size.width)
        return HStack(spacing: 0) {
            // 左区：单击显隐（去抖）、双击快退
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    singleTapTask?.cancel()
                    triggerDoubleTapSkip(forward: false)
                }
                .onTapGesture(count: 1) {
                    scheduleSingleTapToggleHUD()
                }
                .frame(width: width * 0.34)
            // 中区：单击显隐（去抖）、双击播放/暂停
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    singleTapTask?.cancel()
                    controller.togglePlayPause()
                    reveal()
                }
                .onTapGesture(count: 1) {
                    scheduleSingleTapToggleHUD()
                }
                .frame(width: width * 0.32)
            // 右区：单击显隐（去抖）、双击快进
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    singleTapTask?.cancel()
                    triggerDoubleTapSkip(forward: true)
                }
                .onTapGesture(count: 1) {
                    scheduleSingleTapToggleHUD()
                }
                .frame(width: width * 0.34)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 14)
                .updating($isDraggingBackdrop) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    guard !isPinching, !gestureState.isBoost2xActive, !isLongPressing else { return }
                    singleTapTask?.cancel()
                    // 360°/180° VR 模式下拖拽采用增量位移 + 节流，防止视角二次方狂转与高频重载着色器
                    if controller.tuning.projectionMode.isVRInteractive {
                        let dx = value.translation.width - lastVRDragTranslation.width
                        let dy = value.translation.height - lastVRDragTranslation.height
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - lastVRApplyUptime >= 0.05 || abs(dx) >= 12 || abs(dy) >= 12 {
                            lastVRDragTranslation = value.translation
                            lastVRApplyUptime = now
                            didDragVR = true
                            controller.adjustVRViewport(
                                deltaYaw: -Double(dx) * 0.25,
                                deltaPitch: Double(dy) * 0.20
                            )
                        }
                        return
                    }
                    if activeDragAxis == nil {
                        if abs(value.translation.width) > abs(value.translation.height) * 1.15 {
                            activeDragAxis = .seek
                            dragStartTime = controller.currentTime
                        } else {
                            let isLeft = value.startLocation.x < width * 0.5
                            activeDragAxis = isLeft ? .brightness : .volume
                            dragStartBrightness = Double(activeWindowScene?.screen.brightness ?? CGFloat(gestureState.brightness))
                            dragStartVolume = Double(systemVolumeBridge.currentOutputVolume)
                        }
                    }
                    switch activeDragAxis {
                    case .seek:
                        let sensitivity = controller.duration > 3600 ? 0.55 : 0.38
                        let offset = Double(value.translation.width) * sensitivity
                        let upper = max(controller.duration, 0)
                        gestureState.seekPreviewSeconds = max(0, upper > 0 ? min(dragStartTime + offset, upper) : dragStartTime + offset)
                    case .brightness:
                        let next = max(0.0, min(1.0, dragStartBrightness - Double(value.translation.height) / 260.0))
                        gestureState.brightness = next
                        activeWindowScene?.screen.brightness = CGFloat(next)
                        activeGauge = (next < 0.35 ? "sun.min.fill" : "sun.max.fill", next, true)
                    case .volume:
                        let next = max(0.0, min(1.0, dragStartVolume - Double(value.translation.height) / 260.0))
                        gestureState.volume = next
                        if !systemVolumeBridge.setSystemVolume(Float(next)) {
                            // 模拟器等无系统音量滑块环境回退 App 音量，并保持 >0 或允许随时恢复。
                            controller.setVolume(Float(next))
                        } else if controller.volume < 0.99 || controller.isMuted {
                            controller.setMuted(false)
                            controller.setVolume(1.0)
                        }
                        let volIcon = next <= 0.01 ? "speaker.slash.fill" : (next < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill")
                        activeGauge = (volIcon, next, false)
                    case nil:
                        break
                    }
                }
                .onEnded { _ in
                    if didDragVR {
                        lastVRDragTranslation = .zero
                        didDragVR = false
                        lastGestureEndUptime = ProcessInfo.processInfo.systemUptime
                    }
                    if !isPinching, activeDragAxis == .seek, let target = gestureState.seekPreviewSeconds {
                        controller.seek(to: target, exact: true)
                    }
                    clearBackdropDragState()
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .updating($isPinching) { _, state, _ in
                    state = true
                }
                .onChanged { scale in
                    singleTapTask?.cancel()
                    cancelLongPressBoost()
                    clearBackdropDragState()
                    guard !pinchAppliedForGesture else { return }
                    if scale > 1.18 && controller.videoAspectMode != .fill {
                        pinchAppliedForGesture = true
                        IOSHaptics.impact(.medium)
                        controller.setVideoAspectMode(.fill)
                        notice = VideoAspectMode.fill.displayName
                    } else if scale < 0.85 && controller.videoAspectMode != .fit {
                        pinchAppliedForGesture = true
                        IOSHaptics.impact(.medium)
                        controller.setVideoAspectMode(.fit)
                        notice = VideoAspectMode.fit.displayName
                    }
                }
                .onEnded { _ in
                    pinchAppliedForGesture = false
                    lastGestureEndUptime = ProcessInfo.processInfo.systemUptime
                }
        )
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.35, maximumDistance: 12)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .updating($isLongPressing) { value, state, _ in
                    if case .second(true, _) = value {
                        state = true
                    }
                }
                .onChanged { value in
                    guard case .second(true, _) = value else { return }
                    guard !gestureState.isBoost2xActive, activeDragAxis == nil, !isPinching, !isLocked else { return }
                    singleTapTask?.cancel()
                    IOSHaptics.impact(.light)
                    normalRateBeforeBoost = controller.playbackRate
                    gestureState.isBoost2xActive = true
                    controller.setRate(SeekStepPreferences.load().longPressBoostRate, persist: false)
                }
                .onEnded { _ in
                    cancelLongPressBoost()
                }
        )
    }

    private func cancelLongPressBoost() {
        if gestureState.isBoost2xActive {
            lastGestureEndUptime = ProcessInfo.processInfo.systemUptime
            gestureState.isBoost2xActive = false
            controller.setRate(normalRateBeforeBoost, persist: false)
        }
    }

    private func triggerDoubleTapSkip(forward: Bool) {
        IOSHaptics.impact(.light)
        let step = Int(skipSeconds)
        if doubleTapIsForward == forward && doubleTapAccumulated > 0 {
            doubleTapAccumulated += step
        } else {
            doubleTapIsForward = forward
            doubleTapAccumulated = step
        }
        controller.seekBy(delta: forward ? skipSeconds : -skipSeconds, exact: !PlaybackTimeFormatter.preferKeyframeSeek)
        doubleTapHideTask?.cancel()
        doubleTapHideTask = Task {
            try? await Task.sleep(for: .milliseconds(750))
            if !Task.isCancelled {
                doubleTapAccumulated = 0
            }
        }
    }

    private var iosPiPObserverModifier: IOSPipSyncModifier {
        IOSPipSyncModifier(
            controller: controller,
            autoBackgroundPiPEnabled: autoBackgroundPiPEnabled,
            isMinimizedToPiP: isPlayerMinimizedToPiP,
            onSync: { ensurePiPCoordinator().sync(autoStartEnabled: $0) },
            onSyncTimeIfDrifted: { pipCoordinator?.syncTimeIfDrifted() },
            onPiPVisibilityChanged: { hidden in
                if hidden {
                    panel = nil
                    importing = false
                    cancelLongPressBoost()
                    clearBackdropDragState()
                    systemVolumeBridge.detach()
                }
            }
        )
    }

    private func ensurePiPCoordinator() -> ApplePictureInPictureCoordinator {
        if let existing = pipCoordinator {
            return existing
        }
        let created = ApplePictureInPictureCoordinator(controller: controller, sessionID: playerSessionID)
        pipCoordinator = created
        return created
    }

    private func cleanupPiP() {
        pipCoordinator?.invalidate()
        pipCoordinator = nil
    }

    private func reveal() {
        singleTapTask?.cancel()
        visibility.reveal(isPlaying: controller.state.isPlaying)
    }

    private func icon(_ symbol: String, _ label: String, size: CGFloat = 19, action: @escaping () -> Void) -> some View {
        Button { reveal(); action() } label: {
            Image(systemName: symbol).font(.system(size: size, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(label)
    }

    private var currentWindowSafeArea: UIEdgeInsets {
        activeWindowScene?.windows.first(where: \.isKeyWindow)?.safeAreaInsets ?? .zero
    }

    private func controls(_ size: CGSize) -> some View {
        let safe = currentWindowSafeArea
        let isExpanded = min(size.width, size.height) >= 560
        let isLandscape = size.width > size.height
        let horizontalSafe = max(safe.left, safe.right)
        let margin: CGFloat = isExpanded
            ? max(horizontalSafe + 16, 28)
            : (isLandscape ? max(horizontalSafe + 12, max(44, size.width * 0.068)) : max(horizontalSafe + 12, 16))
        let topPad: CGFloat = isExpanded
            ? max(safe.top + 10, 18)
            : (isLandscape ? max(safe.top + 8, max(12, size.height * 0.055)) : max(safe.top + 8, 54))
        let bottomPad: CGFloat = isExpanded
            ? max(safe.bottom + 12, 22)
            : max(safe.bottom + 8, max(14, size.height * 0.065))
        let current = scrubbing ?? controller.currentTime
        let selected = queue.labels.indices.contains(queue.selected) ? queue.labels[queue.selected] : title
        return ZStack {
            LinearGradient(colors: [.black.opacity(0.38), .clear, .black.opacity(0.48)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                // 极简 Infuse 风格顶栏（去掉冗长音量条）
                HStack(spacing: 10) {
                    icon("xmark", uiText("关闭", "Close")) { onDismiss?() }.glassCapsule()
                    HStack(spacing: 0) {
                        icon(
                            controller.videoAspectMode == .fit ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                            uiText("画面比例", "Aspect Ratio"),
                            size: 17
                        ) {
                            let next: VideoAspectMode = controller.videoAspectMode == .fit ? .fill : .fit
                            controller.setVideoAspectMode(next)
                            notice = next.displayName
                        }
                        icon(
                            controller.isPictureInPictureActive ? "pip.exit" : "pip.enter",
                            uiText("画中画", "PiP"),
                            size: 18
                        ) {
                            toggleIOSPiP()
                        }
                    }.glassCapsule()

                    Spacer(minLength: 8)

                    HStack(spacing: 0) {
                        icon("lock", uiText("锁定屏幕", "Lock Controls"), size: 17) {
                            IOSHaptics.impact(.medium)
                            cancelLongPressBoost()
                            clearBackdropDragState()
                            panel = nil
                            isLocked = true
                            visibility.isLocked = true
                            showUnlockPill = false
                            visibility.hide()
                        }
                        if let onSharePlay {
                            icon("shareplay", uiText("同播共享", "SharePlay"), size: 17) {
                                onSharePlay()
                            }
                        }
                        if let onOpenCast {
                            icon("tv.and.hifispeaker.fill", uiText("投屏与外接显示", "Cast & Display"), size: 17) {
                                onOpenCast()
                            }
                        }
                        AirRoute().frame(width: 44, height: 44)
                    }.glassCapsule()
                }
                Spacer()
                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        if !queue.title.isEmpty && selected != queue.title && queue.labels.count > 1 {
                            Text(selected).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                        }
                        let titles = (queue.title.isEmpty ? selected : queue.title).components(separatedBy: "\n")
                        Text(titles.first ?? selected)
                            .font(.system(size: 19, weight: .bold)).lineLimit(1).truncationMode(.middle)
                        if let chap = controller.currentChapter(at: current) {
                            Text(chap.title)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        } else if titles.count > 1 {
                            Text(titles[1]).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 0) {
                        icon("captions.bubble", uiText("字幕", "Subtitles"), size: 18) { panel = .subtitles }
                        icon("gearshape", uiText("播放设置", "Settings"), size: 18) { panel = .settings }
                        if queue.labels.count > 1 {
                            icon("list.and.film", uiText("选集", "Episodes"), size: 18) { panel = .episodes }
                        }
                    }.glassCapsule()
                }
                timeline(current)
                HStack {
                    Text(time(current))
                    Spacer()
                    Button {
                        showRemainingTime.toggle()
                        reveal()
                    } label: {
                        if showRemainingTime && controller.duration > 0 {
                            Text("-" + time(max(0, controller.duration - current)))
                        } else {
                            Text(time(controller.duration))
                        }
                    }
                }.font(.system(size: 12).monospacedDigit()).foregroundStyle(.white.opacity(0.72))
            }
            .padding(.horizontal, margin)
            .padding(.top, topPad)
            .padding(.bottom, bottomPad)

            if scrubbing == nil {
                HStack(spacing: max(26, min(48, size.width * 0.05))) {
                    icon(PlaybackTimeFormatter.skipSymbol(forward: false), uiText("快退", "Skip Backward"), size: 28) {
                        controller.seekBy(delta: -skipSeconds, exact: false)
                    }
                    icon(controller.state.isPlaying ? "pause.fill" : "play.fill", controller.state.isPlaying ? uiText("暂停", "Pause") : uiText("播放", "Play"), size: 36) {
                        IOSHaptics.impact(.light)
                        controller.togglePlayPause()
                        reveal()
                    }
                    icon(PlaybackTimeFormatter.skipSymbol(forward: true), uiText("快进", "Skip Forward"), size: 28) {
                        controller.seekBy(delta: skipSeconds, exact: false)
                    }
                }.shadow(radius: 4)
            }
        }
    }

    private func toggleIOSPiP() {
        if let errorMessage = ensurePiPCoordinator().togglePiP(autoStartEnabled: autoBackgroundPiPEnabled) {
            notice = errorMessage
        }
    }

    private func time(_ seconds: Double) -> String {
        let value = PlaybackTimeFormatter.format(seconds)
        return value.count == 5 && value.first == "0" ? String(value.dropFirst()) : value
    }

    private func timeline(_ current: Double) -> some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = max(0, min(1, current / max(1, controller.duration)))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.24))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.white).frame(width: width * fraction)
                    }
                    .frame(height: scrubbing == nil ? 6 : 10)
                if controller.duration > 0 && !controller.chapters.isEmpty {
                    ForEach(controller.chapters.dropFirst()) { chapter in
                        let cFrac = max(0, min(1, chapter.startTime / controller.duration))
                        Capsule()
                            .fill(.black.opacity(0.55))
                            .frame(width: 2, height: scrubbing == nil ? 6 : 10)
                            .offset(x: cFrac * width - 1)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isScrubbingTimeline) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        let vDist = abs(value.translation.height)
                        let nextGear: Double
                        if vDist >= 155 { nextGear = 0.125 }
                        else if vDist >= 95 { nextGear = 0.25 }
                        else if vDist >= 40 { nextGear = 0.5 }
                        else { nextGear = 1.0 }
                        if abs(nextGear - scrubSpeedFactor) > 0.001 {
                            scrubSpeedFactor = nextGear
                            IOSHaptics.selection()
                        }
                        let target: Double
                        if scrubbing == nil {
                            scrubStartTime = controller.currentTime
                            scrubLastDragX = value.location.x
                            lastScrubChapterID = controller.currentChapter(at: controller.currentTime)?.id
                            target = max(0, min(1, value.location.x / width)) * controller.duration
                        } else if nextGear >= 0.99 {
                            scrubLastDragX = value.location.x
                            target = max(0, min(1, value.location.x / width)) * controller.duration
                        } else {
                            let prevX = scrubLastDragX ?? value.location.x
                            let dx = value.location.x - prevX
                            scrubLastDragX = value.location.x
                            let deltaSeconds = (Double(dx) / Double(width)) * controller.duration * nextGear
                            let base = scrubbing ?? controller.currentTime
                            target = max(0, min(controller.duration, base + deltaSeconds))
                        }
                        scrubbing = target
                        let chapID = controller.currentChapter(at: target)?.id
                        if chapID != lastScrubChapterID {
                            lastScrubChapterID = chapID
                            if chapID != nil { IOSHaptics.selection() }
                        }
                        if let url = controller.currentMediaURL {
                            let bucket = Int((max(0, target) / 5.0).rounded())
                            let reqKey = "\(url.absoluteString)#\(bucket)"
                            if lastThumbnailRequestKey != reqKey {
                                lastThumbnailRequestKey = reqKey
                                scrubThumbnailTask?.cancel()
                                scrubThumbnailTask = Task {
                                    let img = await controller.thumbnailGenerator.thumbnail(for: url, at: target)
                                    guard !Task.isCancelled, controller.currentMediaURL == url else { return }
                                    scrubThumbnail = img
                                }
                            }
                        }
                    }
                    .onEnded { _ in
                        scrubThumbnailTask?.cancel()
                        scrubThumbnailTask = nil
                        scrubThumbnail = nil
                        lastThumbnailRequestKey = nil
                        scrubLastDragX = nil
                        scrubSpeedFactor = 1.0
                        lastScrubChapterID = nil
                        if let scrubbing {
                            IOSHaptics.impact(.light)
                            controller.seek(to: scrubbing, exact: true)
                        }
                        scrubbing = nil
                        reveal()
                    }
            )
            .overlay(alignment: .topLeading) {
                if let scrubbing {
                    let sFrac = max(0, min(1, scrubbing / max(1, controller.duration)))
                    let clampedX = min(max(sFrac * width, 80), max(80, width - 80))
                    VStack(spacing: 4) {
                        ScrubThumbnailOverlay(
                            image: scrubThumbnail,
                            seconds: scrubbing,
                            chapterTitle: controller.currentChapter(at: scrubbing)?.title,
                            deltaSeconds: scrubbing - scrubStartTime
                        )
                        if scrubSpeedFactor < 0.99 {
                            let gearLabel: String = {
                                if scrubSpeedFactor <= 0.13 { return uiText("超精细微调 1/8×", "Ultra-Fine 1/8×") }
                                if scrubSpeedFactor <= 0.26 { return uiText("精细拖动 1/4×", "Fine Scrub 1/4×") }
                                return uiText("半速拖动 1/2×", "Half-Speed 1/2×")
                            }()
                            Text(gearLabel)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.72), in: Capsule())
                        }
                    }
                    .position(x: clampedX, y: scrubThumbnail != nil ? -74 : -38)
                }
            }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { fraction }, set: {
                    controller.seek(to: $0 * controller.duration, exact: true)
                }), in: 0...1) { Text(uiText("播放进度", "Progress")) }
            }
        }.frame(height: 34)
    }

    private func row(_ image: String, _ text: String, detail: String? = nil, _ destination: Panel) -> some View {
        Button { panel = destination } label: {
            HStack(spacing: 12) {
                Image(systemName: image).foregroundStyle(.white.opacity(0.7)).frame(width: 22)
                Text(text).lineLimit(1)
                Spacer(minLength: 4)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.white.opacity(0.5))
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
    }

    private func choice(_ text: String, selected: Bool, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            action()
            panel = nil
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.subheadline.bold()).frame(width: 16).opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 3) {
                    Text(text).lineLimit(2).truncationMode(.middle)
                    if let detail, !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
            }.multilineTextAlignment(.leading).frame(minHeight: detail == nil ? 44 : 58).contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func content(_ page: Panel) -> some View {
        switch page {
        case .settings:
            row("speedometer", uiText("播放速度", "Speed"), detail: PlaybackTimeFormatter.formatRate(controller.playbackRate), .rate)
            row("aspectratio", uiText("画面比例与几何", "Aspect & Geometry"), detail: controller.videoAspectMode.displayName, .aspect)
            if !controller.chapters.isEmpty {
                row("bookmark", uiText("章节", "Chapters"), detail: "\(controller.chapters.count)", .chapters)
            }
            row("music.note", uiText("音轨与 10 段均衡器", "Audio & 10-Band EQ"), detail: controller.audioTracks.first(where: \.isSelected).map(MediaTrackFormatter.displayTitle), .audio)
            row("captions.bubble", uiText("字幕与编码样式", "Subtitles"), detail: controller.subtitleTracks.first(where: \.isSelected).map(MediaTrackFormatter.displayTitle) ?? uiText("关闭", "Off"), .subtitles)
            row("slider.horizontal.3", uiText("循环 / A-B / 书签 / 色彩", "Loop, A-B, Bookmarks & Tuning"), .advanced)
            row("info.circle", uiText("播放信息", "Playback Info"), .info)
            if let onScreenshot {
                Button {
                    panel = nil
                    onScreenshot()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "camera").foregroundStyle(.white.opacity(0.7)).frame(width: 22)
                        Text(uiText("截取当前画面", "Capture Screenshot"))
                        Spacer()
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
            }
            if let onToggleMusicMode {
                Button {
                    panel = nil
                    onToggleMusicMode()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "music.note.list").foregroundStyle(.white.opacity(0.7)).frame(width: 22)
                        Text(uiText("切换音乐模式", "Music Mode"))
                        Spacer()
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
            }
        case .episodes:
            if queue.labels.isEmpty { choice(title, selected: true) {} }
            ForEach(queue.labels.indices, id: \.self) { i in
                choice(queue.labels[i], selected: i == queue.selected, detail: queue.title) { queue.select(i) }
                    .id(i)
            }
        case .aspect:
            ForEach(VideoAspectMode.allCases) { mode in
                choice(mode.displayName, selected: controller.videoAspectMode == mode) {
                    controller.setVideoAspectMode(mode)
                    notice = mode.displayName
                }
            }
            if controller.supportsMPVTuning {
                Divider().padding(.vertical, 6)
                HStack(spacing: 10) {
                    Button {
                        let deg = controller.rotateVideoClockwise()
                        notice = uiText("旋转 \(deg)°", "Rotated \(deg)°")
                    } label: {
                        Label("\(controller.tuning.videoRotation)°", systemImage: "rotate.right").font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        _ = controller.toggleFlipHorizontal()
                    } label: {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .buttonStyle(.bordered)
                    .tint(controller.tuning.flipHorizontal ? Color.accentColor : Color.white.opacity(0.35))
                    Button {
                        _ = controller.toggleFlipVertical()
                    } label: {
                        Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                    }
                    .buttonStyle(.bordered)
                    .tint(controller.tuning.flipVertical ? Color.accentColor : Color.white.opacity(0.35))
                    Spacer()
                    Button(uiText("重置", "Reset")) { controller.resetVideoGeometry() }
                        .font(.caption)
                }
                .padding(.vertical, 4)

                Divider().padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 10) {
                    Text(uiText("画质增强预设", "Enhancement Preset")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(BuiltInEnhancementPreset.allCases) { preset in
                                Button(preset.displayName) {
                                    _ = controller.setEnhancementPreset(preset)
                                    notice = preset.displayName
                                }
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.tuning.enhancementPreset == preset ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Toggle(uiText("帧率平滑补帧 (Interpolation)", "Motion Interpolation"), isOn: Binding(
                        get: { controller.tuning.motionInterpolation },
                        set: { _ = controller.setMotionInterpolation($0) }
                    ))
                    .font(.subheadline)

                    Text(uiText("3D / VR 投影模式", "3D / VR Projection")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(VideoProjectionMode.allCases) { mode in
                                Button(mode.displayName) {
                                    _ = controller.setProjectionMode(mode)
                                    notice = mode.displayName
                                }
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.tuning.projectionMode == mode ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    if controller.tuning.projectionMode.isVRInteractive {
                        Button(uiText("重置 VR 视角", "Reset VR View")) { controller.resetVRViewport() }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    }
                }
            }
        case .chapters:
            let activeChap = controller.currentChapter()
            ForEach(controller.chapters) { chap in
                choice(chap.title, selected: activeChap?.id == chap.id, detail: PlaybackTimeFormatter.format(chap.startTime)) {
                    controller.seek(to: chap.startTime, exact: true)
                }
            }
        case .audio:
            if controller.audioTracks.isEmpty {
                Text(uiText("暂无可用音轨", "No audio tracks")).foregroundStyle(.secondary).padding(.vertical, 8)
            }
            ForEach(controller.audioTracks) { track in
                choice(MediaTrackFormatter.displayTitle(for: track), selected: track.isSelected) {
                    controller.selectAudioTrack(id: track.id)
                }
            }
            if controller.supportsMPVTuning {
                Divider().padding(.vertical, 6)
                VStack(alignment: .leading, spacing: 10) {
                    Text(uiText("音量增强", "Volume Boost")).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        ForEach([100, 150, 200, 300], id: \.self) { pct in
                            Button("\(pct)%") { controller.setAudioBoostPercent(pct) }
                                .font(.subheadline.monospacedDigit().weight(controller.audioBoostPercent == pct ? .bold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.audioBoostPercent == pct ? Color.white.opacity(0.24) : Color.white.opacity(0.08), in: Capsule())
                        }
                    }
                    Toggle(uiText("人声对白增强", "Dialogue Enhancement"), isOn: Binding(
                        get: { controller.tuning.dialogueEnhancement },
                        set: { _ = controller.setDialogueEnhancement($0) }
                    ))
                    .font(.subheadline)
                    Toggle(uiText("夜间模式（DRC）", "Night Mode (DRC)"), isOn: Binding(
                        get: { controller.tuning.compression },
                        set: { val in var t = controller.tuning; t.compression = val; controller.applyTuning(t) }
                    ))
                    .font(.subheadline)
                    Toggle(uiText("音量标准化", "Volume Normalization"), isOn: Binding(
                        get: { controller.tuning.normalize },
                        set: { val in var t = controller.tuning; t.normalize = val; controller.applyTuning(t) }
                    ))
                    .font(.subheadline)
                    Toggle(uiText("变速不变调", "Keep Audio Pitch"), isOn: Binding(
                        get: { controller.tuning.audioPitchCorrection },
                        set: { _ = controller.setAudioPitch(correction: $0) }
                    ))
                    .font(.subheadline)
                    HStack(spacing: 10) {
                        Text(uiText("移调（半音）", "Pitch Shift")).font(.subheadline)
                        Spacer()
                        Button("-") { _ = controller.setAudioPitch(semitones: controller.tuning.audioPitchSemitones - 1) }
                            .buttonStyle(.bordered)
                        Text(String(format: "%+.0f", controller.tuning.audioPitchSemitones))
                            .font(.subheadline.monospacedDigit())
                            .frame(minWidth: 32)
                        Button("+") { _ = controller.setAudioPitch(semitones: controller.tuning.audioPitchSemitones + 1) }
                            .buttonStyle(.bordered)
                    }
                    Text(uiText("声道模式 / 人声消除", "Channel Mode")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AudioChannelMode.allCases) { mode in
                                Button(mode.displayName) {
                                    _ = controller.setAudioChannelMode(mode)
                                    notice = mode.displayName
                                }
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.tuning.audioChannelMode == mode ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Divider()
                    Text(uiText("10 段均衡器预设", "10-Band EQ Presets")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AudioEQPreset.allCases) { preset in
                                Button(preset.displayName) {
                                    _ = controller.applyAudioEQPreset(preset)
                                    notice = preset.displayName
                                }
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.tuning.eqBands == preset.bands ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Divider()
                    Text(uiText("多声道 LPCM 输出", "Multichannel LPCM Output")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AudioOutputChannelLayout.allCases) { layout in
                                Button(layout.displayName) {
                                    controller.setAudioOutputChannelLayout(layout)
                                    notice = layout.displayName
                                }
                                .font(.caption)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(controller.audioOutputChannelLayout == layout ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(uiText("蓝牙延迟补偿", "Bluetooth Sync")).font(.subheadline)
                            if audioRoute.isBluetoothOutputActive {
                                Text(audioRoute.currentOutputName).font(.caption2).foregroundStyle(.green)
                            }
                        }
                        Spacer()
                        Button("-") { controller.setBluetoothAudioDelayOffset(audioRoute.bluetoothDelayOffset - 0.05) }
                            .buttonStyle(.bordered)
                        Text(String(format: "%+.2fs", audioRoute.bluetoothDelayOffset))
                            .font(.caption.monospacedDigit())
                            .frame(minWidth: 46)
                        Button("+") { controller.setBluetoothAudioDelayOffset(audioRoute.bluetoothDelayOffset + 0.05) }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 4)
            } else if controller.mpvBackend.isAvailable {
                Divider().padding(.vertical, 6)
                Button(uiText("切换 MPV 启用音量增强 / 夜间模式", "Switch to MPV for Boost & Night Mode")) {
                    controller.enableAdvancedPlayback()
                    panel = nil
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
            }
        case .rate:
            ForEach(PlaybackTimeFormatter.standardRates, id: \.self) { rate in
                choice(PlaybackTimeFormatter.formatRate(rate), selected: abs(controller.playbackRate - rate) < 0.01) {
                    controller.setRate(rate)
                }
            }
        case .subtitles:
            SubtitleControls(
                controller: controller,
                onLoadExternalSubtitle: { importing = true },
                onSearchOnlineSubtitle: onSearchOnlineSubtitle.map { action in
                    {
                        panel = nil
                        action()
                    }
                },
                onOpenSubtitleBrowser: onOpenSubtitleBrowser.map { action in
                    {
                        panel = nil
                        action()
                    }
                }
            )
            .padding(.vertical, 4)
        case .advanced:
            let effectiveKey = mediaKey.isEmpty ? (controller.currentMediaURL?.absoluteString ?? "") : mediaKey
            let savedBookmarks = effectiveKey.isEmpty ? [] : bookmarkStore.bookmarks(for: effectiveKey)
            VStack(alignment: .leading, spacing: 12) {
                if onOpenSceneBrowser != nil || onOpenCaptureTools != nil || onOpenSubtitleBrowser != nil {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            if let onOpenSubtitleBrowser {
                                Button {
                                    panel = nil
                                    onOpenSubtitleBrowser()
                                } label: {
                                    Label(uiText("字幕浏览器", "Subtitles"), systemImage: "text.alignleft").font(.caption)
                                }
                                .buttonStyle(.bordered)
                            }
                            if let onOpenSceneBrowser {
                                Button {
                                    panel = nil
                                    onOpenSceneBrowser()
                                } label: {
                                    Label(uiText("场景浏览", "Scenes"), systemImage: "square.grid.3x3").font(.caption)
                                }
                                .buttonStyle(.bordered)
                            }
                            if let onOpenCaptureTools {
                                Button {
                                    panel = nil
                                    onOpenCaptureTools()
                                } label: {
                                    Label(uiText("拼图 / 裁剪 / GIF", "Export"), systemImage: "scissors").font(.caption)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
                if !controller.discTitles.isEmpty {
                    Text(uiText("原盘标题", "Disc Titles")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(controller.discTitles) { title in
                                Button(title.label) { _ = controller.selectDiscTitle(index: title.id) }
                                    .font(.caption)
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                }
                HStack {
                    Text(uiText("循环模式", "Loop")).font(.subheadline)
                    Spacer()
                    Button(controller.loopMode.displayName) {
                        let next = controller.cycleLoopMode()
                        notice = next.displayName
                    }
                    .buttonStyle(.bordered)
                }
                HStack {
                    Button(controller.abLoopA == nil
                           ? uiText("设 A-B 起点", "Set A-B Start")
                           : (controller.abLoopB == nil ? uiText("设 A-B 终点", "Set A-B End") : uiText("清除 A-B 循环", "Clear A-B Loop"))) {
                        notice = controller.cycleABLoop()
                    }
                    .buttonStyle(.bordered)
                    if let a = controller.abLoopA {
                        Text(controller.abLoopB.map { "\(PlaybackTimeFormatter.format(a)) – \(PlaybackTimeFormatter.format($0))" }
                             ?? "\(PlaybackTimeFormatter.format(a)) – …")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if !effectiveKey.isEmpty {
                    Divider()
                    HStack {
                        Text(uiText("时间书签（\(savedBookmarks.count)）", "Bookmarks (\(savedBookmarks.count))"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(uiText("添加当前时刻", "Add Now")) {
                            bookmarkStore.add(mediaKey: effectiveKey, timestamp: controller.currentTime)
                            notice = uiText("已添加书签", "Bookmark Added")
                        }
                        .font(.caption)
                    }
                    ForEach(savedBookmarks) { bm in
                        HStack {
                            Button {
                                controller.seek(to: bm.timestamp, exact: true)
                                panel = nil
                            } label: {
                                Text("\(PlaybackTimeFormatter.format(bm.timestamp))  \(bm.label)")
                                    .font(.caption.monospacedDigit())
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                bookmarkStore.remove(id: bm.id)
                            } label: {
                                Image(systemName: "trash").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Divider()
                delayControl(uiText("字幕延迟", "Subtitle Delay"), controller.subtitleDelay, controller.setSubtitleDelay)
                delayControl(uiText("音频延迟", "Audio Delay"), controller.audioDelay, controller.setAudioDelay)
                if abs(controller.subtitleDelay) > 0.01 || abs(controller.audioDelay) > 0.01 {
                    Button(uiText("恢复同步", "Reset Sync")) {
                        controller.setSubtitleDelay(0)
                        controller.setAudioDelay(0)
                    }
                    .frame(minHeight: 40)
                }
                if !controller.supportsDelayAdjustment {
                    Text(uiText("当前 AV 内核不支持延迟调整", "Delay unavailable on AVPlayer"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if controller.mpvBackend.isAvailable {
                        Button(uiText("切换到 MPV 播放内核", "Switch to MPV")) {
                            controller.enableAdvancedPlayback()
                            panel = nil
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 40)
                    }
                }
                if controller.supportsMPVTuning {
                    Divider()
                    Text(uiText("画面色彩均衡器", "Video Color EQ")).font(.caption).foregroundStyle(.secondary)
                    iosColorSlider(uiText("亮度", "Brightness"), \.brightness)
                    iosColorSlider(uiText("对比度", "Contrast"), \.contrast)
                    iosColorSlider(uiText("饱和度", "Saturation"), \.saturation)
                    iosColorSlider(uiText("伽马", "Gamma"), \.gamma)
                    iosColorSlider(uiText("色调", "Hue"), \.hue)
                    Toggle(uiText("消除色带", "Deband"), isOn: Binding(
                        get: { controller.tuning.deband },
                        set: { val in var t = controller.tuning; t.deband = val; controller.applyTuning(t) }
                    ))
                    .font(.subheadline)
                    HStack {
                        Spacer()
                        Button(uiText("重置色彩", "Reset Color")) { controller.resetVideoColorEQ() }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    Divider()
                    Text(uiText("HDR 色调映射曲线", "HDR Tone Mapping")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(["auto", "bt.2390", "bt.2446a", "reinhard", "mobius", "hable", "clip"], id: \.self) { curve in
                                Button(curve == "auto" ? uiText("自动", "Auto") : curve) {
                                    var t = controller.tuning; t.mapping = curve; _ = controller.applyTuning(t)
                                }
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.tuning.mapping == curve ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Text(uiText("HDR 目标峰值亮度", "HDR Target Peak")).font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach([0, 203, 400, 800, 1000, 2000], id: \.self) { nit in
                                Button(nit == 0 ? uiText("自动", "Auto") : "\(nit) nit") {
                                    var t = controller.tuning; t.peak = nit; _ = controller.applyTuning(t)
                                }
                                .font(.caption.monospacedDigit())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(controller.tuning.peak == nit ? Color.white.opacity(0.28) : Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(.vertical, 4)
        case .info:
            VStack(alignment: .leading, spacing: 8) {
                infoLine(uiText("引擎", "Engine"), signalSnapshot.engine)
                if !signalSnapshot.resolution.isEmpty {
                    infoLine(uiText("分辨率", "Resolution"), signalSnapshot.resolution)
                }
                if !signalSnapshot.videoCodec.isEmpty {
                    infoLine(uiText("视频编码", "Video"), [signalSnapshot.videoCodec, signalSnapshot.fps].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                infoLine(uiText("色彩/HDR", "Color"), signalSnapshot.source)
                infoLine(uiText("解码", "Decoder"), signalSnapshot.decoding)
                infoLine(uiText("音频", "Audio"), signalSnapshot.audio)
                infoLine(uiText("字幕", "Subtitles"), signalSnapshot.subtitle)
                if let cache = signalSnapshot.cacheSeconds {
                    infoLine(uiText("缓冲", "Buffer"), String(format: "%.1fs", cache))
                }
                if signalSnapshot.droppedFrames > 0 {
                    infoLine(uiText("丢帧", "Dropped"), "\(signalSnapshot.droppedFrames)")
                }
            }
            .font(.footnote)
            .padding(.vertical, 4)
            .task {
                signalSnapshot = await PlaybackSignal.read(controller)
            }
        }
    }

    private func infoLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.white.opacity(0.62))
            Spacer(minLength: 10)
            Text(value).multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func iosColorSlider(_ label: String, _ keyPath: WritableKeyPath<PlaybackTuning, Int>) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 48, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(controller.tuning[keyPath: keyPath]) },
                    set: { v in var t = controller.tuning; t[keyPath: keyPath] = Int(v.rounded()); controller.applyTuning(t) }
                ),
                in: -100...100,
                step: 1
            )
            Text("\(controller.tuning[keyPath: keyPath])").font(.caption2.monospacedDigit()).frame(width: 30, alignment: .trailing)
        }
    }

    private func delayControl(_ label: String, _ seconds: Double, _ set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%+.1f s", seconds)).font(.subheadline.monospacedDigit().weight(.semibold))
            }
            HStack(spacing: 8) {
                ForEach([-0.5, -0.1, 0.1, 0.5], id: \.self) { delta in
                    Button(String(format: "%+.1f", delta)) { set(seconds + delta) }
                        .font(.caption.monospacedDigit().weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .disabled(!controller.supportsDelayAdjustment)
                }
            }
        }
    }

    private func popup(_ page: Panel, size: CGSize) -> some View {
        let safe = currentWindowSafeArea
        let isExpanded = min(size.width, size.height) >= 560
        let width = isExpanded ? min(372, max(296, size.width * 0.41)) : min(338, size.width - max(safe.left, safe.right) * 2 - 20)
        let right: CGFloat = isExpanded
            ? max(safe.right + 20, 28)
            : max(safe.right + 14, 18)
        let topPad: CGFloat = max(safe.top + 14, 16)
        let bottomPad: CGFloat = max(safe.bottom + 14, 18)
        let maxPanelHeight = max(200, size.height - topPad - bottomPad)
        let header: String
        switch page {
        case .audio: header = uiText("音轨与音效", "Audio")
        case .rate: header = uiText("播放速度", "Speed")
        case .subtitles: header = uiText("字幕与样式", "Subtitles")
        case .aspect: header = uiText("画面比例", "Aspect Ratio")
        case .chapters: header = uiText("章节", "Chapters")
        case .info: header = uiText("播放信息", "Playback Info")
        default: header = uiText("延迟与高级", "Timing & Tuning")
        }
        return VStack(spacing: 0) {
            if page != .settings && page != .episodes {
                Button { panel = .settings } label: {
                    HStack {
                        Image(systemName: "chevron.left")
                        Text(header).fontWeight(.semibold)
                        Spacer()
                    }.frame(height: 44).contentShape(Rectangle())
                }
                .padding(.horizontal, 18)
                Divider()
                    .padding(.horizontal, 14)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) { content(page) }
                        .padding(.leading, 16)
                        .padding(.trailing, 22)
                        .padding(.vertical, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .contentMargins(.trailing, 2, for: .scrollIndicators)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 4)
                .onAppear { if page == .episodes { scroll.scrollTo(queue.selected, anchor: .center) } }
            }
        }
        .font(.system(size: 16))
        .tint(Color(uiColor: .systemBlue))
        .toggleStyle(SwitchToggleStyle(tint: Color(uiColor: .systemGreen)))
        .padding(.vertical, 12)
        .frame(width: width)
        .frame(maxHeight: min(maxPanelHeight, 460))
        .glassPanel()
        .id(page)
        .padding(.trailing, right)
        .padding(.top, topPad)
        .padding(.bottom, bottomPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}

private struct IOSPipSyncModifier: ViewModifier {
    @ObservedObject var controller: PlayerSessionController
    let autoBackgroundPiPEnabled: Bool
    let isMinimizedToPiP: Bool
    let onSync: (Bool) -> Void
    let onSyncTimeIfDrifted: () -> Void
    let onPiPVisibilityChanged: (Bool) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: controller.activeBackendType) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.avDisplayLayerVersion) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.mpvPiPLayerVersion) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.videoAspectVersion) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.state) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.duration) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.playbackRate) { _, _ in onSync(autoBackgroundPiPEnabled) }
            .onChange(of: controller.currentTime) { _, _ in onSyncTimeIfDrifted() }
            .onChange(of: autoBackgroundPiPEnabled) { _, enabled in onSync(enabled) }
            .onChange(of: isMinimizedToPiP) { _, minimized in onPiPVisibilityChanged(minimized || controller.isPictureInPictureActive) }
            .onChange(of: controller.isPictureInPictureActive) { _, active in onPiPVisibilityChanged(active || isMinimizedToPiP) }
    }
}

private enum IOSHaptics {
    @MainActor static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let gen = UIImpactFeedbackGenerator(style: style)
        gen.impactOccurred()
    }
    @MainActor static func selection() {
        let gen = UISelectionFeedbackGenerator()
        gen.selectionChanged()
    }
}

/// iPadOS 外接硬件键盘快捷键与触控板双指滚动手势桥接。
private struct IPadKeyboardAndTrackpadBridge: UIViewControllerRepresentable {
    let isEnabled: Bool
    let onTogglePlayPause: () -> Void
    let onSeekDelta: (Double) -> Void
    let onVolumeDelta: (Double) -> Void
    let onToggleMute: () -> Void
    let onCycleAspect: () -> Void
    let onStepRate: (Int) -> Void
    let onCycleSubtitle: () -> Void
    let onCycleAudio: () -> Void
    let onDismiss: () -> Void

    final class KeyHostController: UIViewController {
        var isEnabled = true
        var lastAppliedEnabled = false
        var onTogglePlayPause: (() -> Void)?
        var onSeekDelta: ((Double) -> Void)?
        var onVolumeDelta: ((Double) -> Void)?
        var onToggleMute: (() -> Void)?
        var onCycleAspect: (() -> Void)?
        var onStepRate: ((Int) -> Void)?
        var onCycleSubtitle: (() -> Void)?
        var onCycleAudio: (() -> Void)?
        var onDismiss: (() -> Void)?

        override var canBecomeFirstResponder: Bool { isEnabled }

        override var keyCommands: [UIKeyCommand]? {
            guard isEnabled else { return [] }
            let cmds: [UIKeyCommand] = [
                UIKeyCommand(input: " ", modifierFlags: [], action: #selector(cmdPlayPause)),
                UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(cmdSeekBack)),
                UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(cmdSeekForward)),
                UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(cmdVolUp)),
                UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(cmdVolDown)),
                UIKeyCommand(input: "m", modifierFlags: [], action: #selector(cmdMute)),
                UIKeyCommand(input: "f", modifierFlags: [], action: #selector(cmdAspect)),
                UIKeyCommand(input: "[", modifierFlags: [], action: #selector(cmdSlower)),
                UIKeyCommand(input: "]", modifierFlags: [], action: #selector(cmdFaster)),
                UIKeyCommand(input: "s", modifierFlags: [], action: #selector(cmdSub)),
                UIKeyCommand(input: "a", modifierFlags: [], action: #selector(cmdAudio)),
                UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cmdEsc))
            ]
            for c in cmds { c.wantsPriorityOverSystemBehavior = true }
            return cmds
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if isEnabled { becomeFirstResponder() }
        }

        @objc private func cmdPlayPause() { onTogglePlayPause?() }
        @objc private func cmdSeekBack() { onSeekDelta?(-PlaybackTimeFormatter.configuredSkipSeconds) }
        @objc private func cmdSeekForward() { onSeekDelta?(PlaybackTimeFormatter.configuredSkipSeconds) }
        @objc private func cmdVolUp() { onVolumeDelta?(0.08) }
        @objc private func cmdVolDown() { onVolumeDelta?(-0.08) }
        @objc private func cmdMute() { onToggleMute?() }
        @objc private func cmdAspect() { onCycleAspect?() }
        @objc private func cmdSlower() { onStepRate?(-1) }
        @objc private func cmdFaster() { onStepRate?(1) }
        @objc private func cmdSub() { onCycleSubtitle?() }
        @objc private func cmdAudio() { onCycleAudio?() }
        @objc private func cmdEsc() { onDismiss?() }
    }

    func makeUIViewController(context: Context) -> KeyHostController {
        let vc = KeyHostController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        sync(vc)
        return vc
    }

    func updateUIViewController(_ uiViewController: KeyHostController, context: Context) {
        let wasEnabled = uiViewController.lastAppliedEnabled
        sync(uiViewController)
        uiViewController.lastAppliedEnabled = isEnabled
        let hasPresentedModal = Self.hasPresentedModal(from: uiViewController)
        if isEnabled && !hasPresentedModal {
            if !wasEnabled && !uiViewController.isFirstResponder {
                uiViewController.becomeFirstResponder()
            }
        } else if uiViewController.isFirstResponder {
            uiViewController.resignFirstResponder()
        }
    }

    private static func hasPresentedModal(from vc: UIViewController) -> Bool {
        if vc.presentedViewController != nil { return true }
        var cur = vc.view.window?.rootViewController
        while let presented = cur?.presentedViewController {
            var ancestor: UIViewController? = vc
            var insidePresented = false
            while let a = ancestor {
                if a === presented {
                    insidePresented = true
                    break
                }
                ancestor = a.parent
            }
            if !insidePresented {
                return true
            }
            cur = presented
        }
        return false
    }

    private func sync(_ vc: KeyHostController) {
        vc.isEnabled = isEnabled
        vc.onTogglePlayPause = onTogglePlayPause
        vc.onSeekDelta = onSeekDelta
        vc.onVolumeDelta = onVolumeDelta
        vc.onToggleMute = onToggleMute
        vc.onCycleAspect = onCycleAspect
        vc.onStepRate = onStepRate
        vc.onCycleSubtitle = onCycleSubtitle
        vc.onCycleAudio = onCycleAudio
        vc.onDismiss = onDismiss
    }
}

private struct AirRoute: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemOrange
        picker.prioritizesVideoDevices = true
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private extension View {
    @ViewBuilder func glassCapsule() -> some View {
        if #available(iOS 26, *) { glassEffect(.regular, in: Capsule()) }
        else { background(.thinMaterial, in: Capsule()).overlay(Capsule().stroke(.white.opacity(0.18))) }
    }
    @ViewBuilder func glassPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        if #available(iOS 26, *) { glassEffect(.regular, in: shape) }
        else { background(.regularMaterial, in: shape).overlay(shape.stroke(.white.opacity(0.18))) }
    }
}
#endif
