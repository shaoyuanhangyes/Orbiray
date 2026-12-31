import CorePlayer
import SwiftUI
#if os(macOS)
import AVKit
#endif

/// macOS Infuse 风格极简播放 HUD：
/// - 顶部保持纯画面（悬停联动显示交通灯与轻透明胶囊操作）
/// - 底部居中悬浮毛玻璃播控条：
///   - 悬停播控条期间自动锁定显隐，不会从鼠标下方突然消失
///   - 上排左：静音（从 0 恢复可听音量）+ 音量滑块
///   - 上排中：快退 / 播放暂停 / 快进（跟随设置步长 10/15/30s）
///   - 上排右：选集（剧集时）、设置齿轮（倍速 / 画面比例 / 章节 / 音轨与增强 / 字幕完整样式）、AirPlay、画中画、全屏
///   - 下排：已播时间 + 带章节刻度与悬停预览的进度条 + 剩余时间/总时长切换
public struct MacHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var isFullScreen: Bool
    public var mediaKey: String
    public var onPictureInPicture: (() -> Void)?
    public var onToggleFullScreen: (() -> Void)?
    public var onLoadExternalSubtitle: (() -> Void)?
    public var onSearchOnlineSubtitle: (() -> Void)?
    public var onScreenshot: (() -> Void)?
    public var onToggleABLoop: (() -> Void)?
    public var onAddBookmark: (() -> Void)?
    public var onToggleMusicMode: (() -> Void)?
    public var onOpenEditablePlaylist: (() -> Void)?
    public var onOpenSubtitleBrowser: (() -> Void)?
    public var onOpenCaptureTools: (() -> Void)?
    public var onOpenSceneBrowser: (() -> Void)?
    public var onOpenCast: (() -> Void)?
    public var onSharePlay: (() -> Void)?

    @Environment(\.playerQueue) private var queue
    @ObservedObject private var bookmarkStore = PlaybackBookmarkStore.shared
    @ObservedObject private var audioRoute = AudioRouteLatencyManager.shared
    @AppStorage(MacOSCStyle.storageKey) private var oscStyleRaw = MacOSCStyle.floating.rawValue
    private var oscStyle: MacOSCStyle { MacOSCStyle(rawValue: oscStyleRaw) ?? .floating }
    @State private var isScrubbing = false
    @State private var scrubStartPosition: Double = 0
    @State private var scrubPosition: Double = 0
    @State private var scrubThumbnail: CGImage?
    @State private var scrubThumbnailTask: Task<Void, Never>?
    @State private var lastThumbnailRequestKey: String?
    private enum MacHoverControl: Equatable {
        case mute
        case volume
        case loop
        case back
        case playPause
        case forward
        case abLoop
        case screenshot
        case playlist
        case episodes
        case settings
        case airplay
        case cast
        case sharePlay
        case music
        case pip
        case fullscreen
        case timeToggle
    }

    @State private var hoverTime: Double?
    @State private var hoverFraction: Double = 0
    @State private var hoveringBar = false
    @State private var hoveredControl: MacHoverControl?
    @State private var isDraggingVolume = false
    @State private var localSettings = false
    @State private var localEpisodes = false
    private var settingsVisible: Binding<Bool>?
    private var episodesVisible: Binding<Bool>?
    private var showSettingsPopover: Bool { settingsVisible?.wrappedValue ?? localSettings }
    private var showEpisodesPopover: Bool { episodesVisible?.wrappedValue ?? localEpisodes }
    @State private var showRemainingTime = true

    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController,
        title: String = "",
        isFullScreen: Bool = false,
        mediaKey: String = "",
        settingsVisible: Binding<Bool>? = nil,
        episodesVisible: Binding<Bool>? = nil,
        onPictureInPicture: (() -> Void)? = nil,
        onToggleFullScreen: (() -> Void)? = nil,
        onLoadExternalSubtitle: (() -> Void)? = nil,
        onSearchOnlineSubtitle: (() -> Void)? = nil,
        onScreenshot: (() -> Void)? = nil,
        onToggleABLoop: (() -> Void)? = nil,
        onAddBookmark: (() -> Void)? = nil,
        onToggleMusicMode: (() -> Void)? = nil,
        onOpenEditablePlaylist: (() -> Void)? = nil,
        onOpenSubtitleBrowser: (() -> Void)? = nil,
        onOpenCaptureTools: (() -> Void)? = nil,
        onOpenSceneBrowser: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil,
        onSharePlay: (() -> Void)? = nil
    ) {
        self.title = title
        self.mediaKey = mediaKey
        self.onPictureInPicture = onPictureInPicture
        self.settingsVisible = settingsVisible
        self.episodesVisible = episodesVisible
        self.controller = controller
        self.visibility = visibility
        self.isFullScreen = isFullScreen
        self.onToggleFullScreen = onToggleFullScreen
        self.onLoadExternalSubtitle = onLoadExternalSubtitle
        self.onSearchOnlineSubtitle = onSearchOnlineSubtitle
        self.onScreenshot = onScreenshot
        self.onToggleABLoop = onToggleABLoop
        self.onAddBookmark = onAddBookmark
        self.onToggleMusicMode = onToggleMusicMode
        self.onOpenEditablePlaylist = onOpenEditablePlaylist
        self.onOpenSubtitleBrowser = onOpenSubtitleBrowser
        self.onOpenCaptureTools = onOpenCaptureTools
        self.onOpenSceneBrowser = onOpenSceneBrowser
        self.onOpenCast = onOpenCast
        self.onSharePlay = onSharePlay
    }

    private var volumeIconName: String {
        if controller.isMuted || controller.volume <= 0.001 {
            return "speaker.slash.fill"
        } else if controller.volume < 0.34 {
            return "speaker.wave.1.fill"
        } else if controller.volume < 0.67 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }

    private var rightTimeText: String {
        let current = isScrubbing ? scrubPosition : controller.currentTime
        if showRemainingTime && controller.duration > 0 {
            let remaining = max(0, controller.duration - current)
            return "-\(PlaybackTimeFormatter.format(remaining))"
        }
        return PlaybackTimeFormatter.format(controller.duration)
    }

    private var skipSeconds: Double {
        PlaybackTimeFormatter.configuredSkipSeconds
    }

    private func updateInteractionLock() {
        visibility.setInteractionLocked(isScrubbing || isDraggingVolume || showSettingsPopover || showEpisodesPopover || hoveringBar, reason: "macHUD")
    }

    private var activeHoverBubbleText: String? {
        let target: MacHoverControl? = isDraggingVolume ? .volume : hoveredControl
        guard let target else { return nil }
        switch target {
        case .mute:
            return (controller.isMuted || controller.volume <= 0.001)
                ? uiText("取消静音 · M", "Unmute · M")
                : uiText("静音 · M", "Mute · M")
        case .volume:
            let pct = Int(((controller.isMuted ? 0 : controller.volume) * 100).rounded())
            return uiText("音量 \(pct)%", "Volume \(pct)%")
        case .loop:
            return uiText("循环模式：\(controller.loopMode.displayName)", "Loop: \(controller.loopMode.displayName)")
        case .back:
            return uiText("快退 \(Int(skipSeconds)) 秒 · ←", "Back \(Int(skipSeconds))s · ←")
        case .playPause:
            return controller.state.isPlaying
                ? uiText("暂停 · 空格", "Pause · Space")
                : uiText("播放 · 空格", "Play · Space")
        case .forward:
            return uiText("快进 \(Int(skipSeconds)) 秒 · →", "Forward \(Int(skipSeconds))s · →")
        case .abLoop:
            if controller.abLoopA == nil {
                return uiText("A-B 区间循环：点击设起点 A", "A-B Loop: Set Point A")
            } else if controller.abLoopB == nil {
                return uiText("A-B 区间循环：点击设终点 B", "A-B Loop: Set Point B")
            } else {
                return uiText("A-B 区间循环中（点击清除）", "A-B Loop Active (Click to Clear)")
            }
        case .screenshot:
            return uiText("无损截屏", "Lossless Screenshot")
        case .playlist:
            return uiText("播放列表", "Playlist")
        case .episodes:
            return uiText("选集", "Episodes")
        case .settings:
            return uiText("音轨、字幕与播放设置", "Audio, Subtitles & Settings")
        case .airplay:
            return uiText("隔空播放 (AirPlay)", "AirPlay")
        case .cast:
            return uiText("投屏（AirPlay 视频 / DLNA）", "Cast (AirPlay Video / DLNA)")
        case .sharePlay:
            return uiText("同播共享 (SharePlay)", "SharePlay")
        case .music:
            return uiText("音乐迷你模式 · ⌥⌘M", "Music Mode · ⌥⌘M")
        case .pip:
            return uiText("画中画 · ⌃⌘P", "PiP · ⌃⌘P")
        case .fullscreen:
            return isFullScreen
                ? uiText("退出全屏 · F", "Exit Fullscreen · F")
                : uiText("进入全屏 · F", "Enter Fullscreen · F")
        case .timeToggle:
            return showRemainingTime
                ? uiText("点击显示总时长", "Click to Show Total Duration")
                : uiText("点击显示剩余时间", "Click to Show Remaining Time")
        }
    }

    public var body: some View {
        let effectiveKey = mediaKey.isEmpty ? (controller.currentMediaURL?.absoluteString ?? "") : mediaKey
        let activeBookmarks = effectiveKey.isEmpty ? [] : bookmarkStore.bookmarks(for: effectiveKey)
        VStack(spacing: 0) {
            if oscStyle == .topAndBottom, (visibility.isVisible || hoveringBar), !title.isEmpty {
                HStack {
                    Spacer(minLength: 130)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 130)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(
                    LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                )
                .padding(.top, isFullScreen ? 58 : 76)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            Spacer()

            if visibility.isVisible || showSettingsPopover || showEpisodesPopover || hoveringBar || isDraggingVolume {
                VStack(spacing: 6) {
                    if let hint = activeHoverBubbleText, !isScrubbing, hoverTime == nil, !showSettingsPopover, !showEpisodesPopover {
                        Text(hint)
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.68), in: Capsule())
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                            .shadow(color: .black.opacity(0.32), radius: 8, y: 3)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }

                VStack(spacing: oscStyle == .minimal ? 4 : 10) {
                    if oscStyle != .minimal {
                    // 上排：左（静音+音量）、中（快退/播放暂停/快进）、右（循环/A-B/截图/选集/设置/AirPlay/音乐模式/画中画/全屏）
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Button {
                                controller.toggleMute()
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: volumeIconName)
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .onHover { setHoveredControl(.mute, hovering: $0) }
                            #endif

                            #if !os(tvOS)
                            Slider(
                                value: Binding(
                                    get: { controller.isMuted ? 0 : Double(controller.volume) },
                                    set: { newVal in
                                        controller.setVolume(Float(newVal))
                                        visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                                    }
                                ),
                                in: 0...1,
                                onEditingChanged: { editing in
                                    isDraggingVolume = editing
                                    if !editing {
                                        hoveringBar = false
                                        hoveredControl = nil
                                    }
                                    updateInteractionLock()
                                    if !editing {
                                        visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                                    }
                                }
                            )
                            .controlSize(.mini)
                            .frame(width: 68)
                            #if os(macOS)
                            .onHover { setHoveredControl(.volume, hovering: $0) }
                            #endif
                            #endif
                        }
                        .frame(minWidth: 96, alignment: .leading)

                        Spacer(minLength: 4)

                        HStack(spacing: 14) {
                            Button {
                                _ = controller.cycleLoopMode()
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: controller.loopMode.systemImage)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(controller.loopMode == .none ? Color.white.opacity(0.55) : Color.accentColor)
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .onHover { setHoveredControl(.loop, hovering: $0) }
                            #endif

                            Button {
                                controller.seekBy(delta: -skipSeconds, exact: false)
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: false))
                                    .font(.system(size: 18, weight: .medium))
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .onHover { setHoveredControl(.back, hovering: $0) }
                            #endif

                            Button {
                                controller.togglePlayPause()
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 22, weight: .semibold))
                                    .contentTransition(.symbolEffect(.replace))
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .onHover { setHoveredControl(.playPause, hovering: $0) }
                            #endif

                            Button {
                                controller.seekBy(delta: skipSeconds, exact: false)
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: true))
                                    .font(.system(size: 18, weight: .medium))
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .onHover { setHoveredControl(.forward, hovering: $0) }
                            #endif

                            if let onToggleABLoop {
                                Button(action: onToggleABLoop) {
                                    Text(controller.abLoopA == nil ? "A-B" : (controller.abLoopB == nil ? "A…" : "A-B"))
                                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(
                                            controller.abLoopA != nil ? Color.accentColor.opacity(0.28) : Color.clear,
                                            in: Capsule()
                                        )
                                        .foregroundStyle(controller.abLoopA != nil ? Color.accentColor : Color.white.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.abLoop, hovering: $0) }
                                #endif
                            }
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 8) {
                            if let onScreenshot {
                                Button(action: onScreenshot) {
                                    Image(systemName: "camera")
                                        .font(.system(size: 14, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.screenshot, hovering: $0) }
                                #endif
                            }

                            if let onOpenEditablePlaylist {
                                Button(action: onOpenEditablePlaylist) {
                                    Image(systemName: "list.bullet.rectangle")
                                        .font(.system(size: 14, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.playlist, hovering: $0) }
                                #endif
                            } else if queue.labels.count > 1 {
                                Button {
                                    (episodesVisible ?? $localEpisodes).wrappedValue.toggle()
                                } label: {
                                    Image(systemName: "list.and.film")
                                        .font(.system(size: 14, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.episodes, hovering: $0) }
                                #endif
                                #if !os(tvOS)
                                .popover(isPresented: episodesVisible ?? $localEpisodes) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(queue.title.isEmpty ? uiText("选集", "Episodes") : queue.title)
                                            .font(.headline)
                                            .lineLimit(1)
                                            .padding(.horizontal, 14)
                                            .padding(.top, 12)
                                        Divider()
                                        ScrollViewReader { reader in
                                            ScrollView {
                                                LazyVStack(alignment: .leading, spacing: 2) {
                                                    ForEach(queue.labels.indices, id: \.self) { idx in
                                                        Button {
                                                            queue.select(idx)
                                                            (episodesVisible ?? $localEpisodes).wrappedValue = false
                                                        } label: {
                                                            HStack {
                                                                Text(queue.labels[idx])
                                                                    .lineLimit(2)
                                                                    .multilineTextAlignment(.leading)
                                                                Spacer()
                                                                if idx == queue.selected {
                                                                    Image(systemName: "checkmark")
                                                                        .foregroundStyle(Color.accentColor)
                                                                }
                                                            }
                                                            .padding(.horizontal, 14)
                                                            .padding(.vertical, 7)
                                                            .contentShape(Rectangle())
                                                        }
                                                        .buttonStyle(.plain)
                                                        .id(idx)
                                                    }
                                                }
                                            }
                                            .onAppear { reader.scrollTo(queue.selected, anchor: .center) }
                                        }
                                    }
                                    .frame(width: 320, height: min(380, max(160, CGFloat(queue.labels.count) * 38 + 64)))
                                    .padding(.bottom, 8)
                                }
                                #endif
                            }

                            Button {
                                (settingsVisible ?? $localSettings).wrappedValue.toggle()
                            } label: {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 15, weight: .medium))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .onHover { setHoveredControl(.settings, hovering: $0) }
                            #endif
                            #if os(tvOS)
                            .sheet(isPresented: settingsVisible ?? $localSettings) {
                                TrackAndDelayPanel(
                                    controller: controller,
                                    mediaKey: effectiveKey,
                                    onLoadExternalSubtitle: onLoadExternalSubtitle,
                                    onSearchOnlineSubtitle: onSearchOnlineSubtitle,
                                    onScreenshot: onScreenshot,
                                    onAddBookmark: onAddBookmark
                                )
                                .padding()
                            }
                            #else
                            .popover(isPresented: settingsVisible ?? $localSettings) {
                                ScrollView {
                                    TrackAndDelayPanel(
                                        controller: controller,
                                        mediaKey: effectiveKey,
                                        onLoadExternalSubtitle: onLoadExternalSubtitle,
                                        onSearchOnlineSubtitle: onSearchOnlineSubtitle,
                                        onScreenshot: onScreenshot,
                                        onAddBookmark: onAddBookmark,
                                        onOpenSubtitleBrowser: onOpenSubtitleBrowser.map { action in
                                            {
                                                (settingsVisible ?? $localSettings).wrappedValue = false
                                                action()
                                            }
                                        },
                                        onOpenCaptureTools: onOpenCaptureTools.map { action in
                                            {
                                                (settingsVisible ?? $localSettings).wrappedValue = false
                                                action()
                                            }
                                        },
                                        onOpenSceneBrowser: onOpenSceneBrowser.map { action in
                                            {
                                                (settingsVisible ?? $localSettings).wrappedValue = false
                                                action()
                                            }
                                        }
                                    )
                                    .padding()
                                }
                                .frame(width: 380, height: 520)
                            }
                            #endif

                            #if os(macOS)
                            MacRoutePickerButton(
                                player: controller.activeBackendType == .avPlayer
                                    ? (controller.avBackend.displayLayer?.player ?? controller.avBackend.avPlayer)
                                    : nil
                            )
                            .frame(width: 24, height: 22)
                            .onHover { setHoveredControl(.airplay, hovering: $0) }
                            #endif
                            if let onOpenCast {
                                Button(action: onOpenCast) {
                                    Image(systemName: "tv.and.hifispeaker.fill")
                                        .font(.system(size: 13, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.cast, hovering: $0) }
                                #endif
                            }
                            if let onSharePlay {
                                Button(action: onSharePlay) {
                                    Image(systemName: "shareplay")
                                        .font(.system(size: 13, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.sharePlay, hovering: $0) }
                                #endif
                            }
                            if let onToggleMusicMode {
                                Button(action: onToggleMusicMode) {
                                    Image(systemName: "music.note")
                                        .font(.system(size: 14, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.music, hovering: $0) }
                                #endif
                            }
                            if let onPictureInPicture {
                                Button(action: onPictureInPicture) {
                                    Image(systemName: "pip.enter").frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.pip, hovering: $0) }
                                #endif
                            }
                            if let onToggleFullScreen {
                                Button(action: onToggleFullScreen) {
                                    Image(systemName: isFullScreen
                                        ? "arrow.down.right.and.arrow.up.left"
                                        : "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 14, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                #if os(macOS)
                                .onHover { setHoveredControl(.fullscreen, hovering: $0) }
                                #endif
                            }
                        }
                        .frame(minWidth: 132, alignment: .trailing)
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    }

                    // 下排：已播时间 + 进度条（含章节刻度、书签金点、A-B 区间高亮与悬停预览）+ 剩余时间/总时长
                    HStack(spacing: 10) {
                        Text(PlaybackTimeFormatter.format(isScrubbing ? scrubPosition : controller.currentTime))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(minWidth: 50, alignment: .leading)

                        #if !os(tvOS)
                        GeometryReader { geo in
                            let barWidth = max(1, geo.size.width)
                            let activePreviewTime: Double? = isScrubbing ? scrubPosition : hoverTime
                            let activeFraction: Double = isScrubbing
                                ? (controller.duration > 0 ? min(1, max(0, scrubPosition / controller.duration)) : 0)
                                : hoverFraction

                            ZStack(alignment: .leading) {
                                Slider(
                                    value: Binding(
                                        get: { isScrubbing ? scrubPosition : controller.currentTime },
                                        set: { newVal in
                                            scrubPosition = newVal
                                            if isScrubbing, let url = controller.currentMediaURL {
                                                requestThumbnailIfNeeded(url: url, at: newVal)
                                            }
                                            if !isScrubbing {
                                                controller.seek(to: newVal, exact: false)
                                            }
                                        }
                                    ),
                                    in: 0...max(controller.duration, 1),
                                    onEditingChanged: { editing in
                                        if editing && !isScrubbing {
                                            scrubStartPosition = controller.currentTime
                                            scrubPosition = controller.currentTime
                                        }
                                        isScrubbing = editing
                                        updateInteractionLock()
                                        if !editing {
                                            scrubThumbnailTask?.cancel()
                                            scrubThumbnailTask = nil
                                            scrubThumbnail = nil
                                            lastThumbnailRequestKey = nil
                                            controller.seek(to: scrubPosition, exact: true)
                                        }
                                        visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                                    }
                                )
                                .controlSize(.small)

                                if controller.duration > 0 && !controller.chapters.isEmpty {
                                    ForEach(controller.chapters.dropFirst()) { chapter in
                                        let ratio = max(0, min(1, chapter.startTime / controller.duration))
                                        Capsule()
                                            .fill(Color.white.opacity(0.65))
                                            .frame(width: 2, height: 7)
                                            .offset(x: ratio * barWidth - 1)
                                            .allowsHitTesting(false)
                                    }
                                }
                                // A-B 循环区间高亮条
                                if controller.duration > 0, let a = controller.abLoopA {
                                    let startX = max(0, min(1, a / controller.duration)) * barWidth
                                    if let b = controller.abLoopB, b > a {
                                        let endX = max(0, min(1, b / controller.duration)) * barWidth
                                        Capsule()
                                            .fill(Color.accentColor.opacity(0.75))
                                            .frame(width: max(3, endX - startX), height: 4)
                                            .offset(x: startX)
                                            .allowsHitTesting(false)
                                    } else {
                                        Circle()
                                            .fill(Color.accentColor)
                                            .frame(width: 6, height: 6)
                                            .offset(x: startX - 3)
                                            .allowsHitTesting(false)
                                    }
                                }
                                // 金色时间书签打点
                                if controller.duration > 0 && !activeBookmarks.isEmpty {
                                    ForEach(activeBookmarks) { bm in
                                        let ratio = max(0, min(1, bm.timestamp / controller.duration))
                                        Circle()
                                            .fill(Color.yellow)
                                            .frame(width: 6, height: 6)
                                            .offset(x: ratio * barWidth - 3)
                                            .allowsHitTesting(false)
                                    }
                                }
                            }
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let loc):
                                    guard !isDraggingVolume, !isScrubbing else { return }
                                    let frac = max(0, min(1, loc.x / barWidth))
                                    hoverFraction = frac
                                    if controller.duration > 0 {
                                        let nextHover = frac * controller.duration
                                        hoverTime = nextHover
                                        if let url = controller.currentMediaURL {
                                            requestThumbnailIfNeeded(url: url, at: nextHover)
                                        }
                                    }
                                case .ended:
                                    hoverTime = nil
                                    if !isScrubbing {
                                        scrubThumbnailTask?.cancel()
                                        scrubThumbnailTask = nil
                                        scrubThumbnail = nil
                                        lastThumbnailRequestKey = nil
                                    }
                                }
                            }
                            .overlay(alignment: .topLeading) {
                                if let previewSec = activePreviewTime {
                                    let clampedX = min(max(activeFraction * barWidth, 76), max(76, barWidth - 76))
                                    ScrubThumbnailOverlay(
                                        image: scrubThumbnail,
                                        seconds: previewSec,
                                        chapterTitle: controller.currentChapter(at: previewSec)?.title,
                                        deltaSeconds: isScrubbing ? (previewSec - scrubStartPosition) : nil
                                    )
                                    .position(x: clampedX, y: scrubThumbnail != nil ? -64 : -26)
                                }
                            }
                        }
                        .frame(height: 22)
                        #endif

                        Button {
                            showRemainingTime.toggle()
                            visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                        } label: {
                            Text(rightTimeText)
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(minWidth: 54, alignment: .trailing)
                        }
                        .buttonStyle(.plain)
                        #if os(macOS)
                        .onHover { setHoveredControl(.timeToggle, hovering: $0) }
                        #endif
                    }
                }
                .padding(.horizontal, oscStyle == .floating || oscStyle == .minimal ? 16 : 20)
                .padding(.vertical, oscStyle == .minimal ? 8 : 12)
                .frame(maxWidth: oscStyle == .bottomBar || oscStyle == .topAndBottom ? .infinity : 700)
                #if !os(tvOS)
                .popover(isPresented: Binding(
                    get: { oscStyle == .minimal && showSettingsPopover },
                    set: { newVal in
                        if !newVal { (settingsVisible ?? $localSettings).wrappedValue = false }
                    }
                )) {
                    ScrollView {
                        TrackAndDelayPanel(
                            controller: controller,
                            mediaKey: effectiveKey,
                            onLoadExternalSubtitle: onLoadExternalSubtitle,
                            onSearchOnlineSubtitle: onSearchOnlineSubtitle,
                            onScreenshot: onScreenshot,
                            onAddBookmark: onAddBookmark,
                            onOpenSubtitleBrowser: onOpenSubtitleBrowser.map { action in
                                {
                                    (settingsVisible ?? $localSettings).wrappedValue = false
                                    action()
                                }
                            },
                            onOpenCaptureTools: onOpenCaptureTools.map { action in
                                {
                                    (settingsVisible ?? $localSettings).wrappedValue = false
                                    action()
                                }
                            },
                            onOpenSceneBrowser: onOpenSceneBrowser.map { action in
                                {
                                    (settingsVisible ?? $localSettings).wrappedValue = false
                                    action()
                                }
                            }
                        )
                        .padding()
                    }
                    .frame(width: 380, height: 520)
                }
                #endif
                .background(
                    ZStack {
                        Color.black.opacity(oscStyle == .floating || oscStyle == .minimal ? 0.45 : 0.68)
                        RoundedRectangle(cornerRadius: oscStyle == .floating || oscStyle == .minimal ? 16 : 0, style: .continuous)
                            .fill(.ultraThinMaterial)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: oscStyle == .floating || oscStyle == .minimal ? 16 : 0, style: .continuous))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: oscStyle == .floating || oscStyle == .minimal ? 16 : 0, style: .continuous)
                        .strokeBorder(.white.opacity(oscStyle == .floating || oscStyle == .minimal ? 0.16 : 0.08), lineWidth: 0.7)
                )
                .shadow(color: .black.opacity(0.38), radius: 20, y: 10)
                #if os(macOS)
                .onHover { hovering in
                    hoveringBar = hovering
                    if !hovering { hoveredControl = nil }
                    updateInteractionLock()
                    if !hovering {
                        visibility.scheduleAutoHide(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                    }
                }
                #endif
                }
                .padding(.bottom, oscStyle == .floating || oscStyle == .minimal ? 22 : 0)
                .padding(.horizontal, oscStyle == .floating || oscStyle == .minimal ? 16 : 0)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.14), value: hoveredControl)
        .animation(.easeInOut(duration: 0.14), value: isDraggingVolume)
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            resetHoverState(clearHoveringBar: true)
        }
        #endif
        .onChange(of: isFullScreen) { _, _ in
            resetHoverState(clearHoveringBar: true)
        }
        .onChange(of: oscStyleRaw) { _, _ in
            resetHoverState(clearHoveringBar: true)
            if oscStyle == .minimal {
                (episodesVisible ?? $localEpisodes).wrappedValue = false
            }
        }
        .onChange(of: visibility.isVisible) { _, visible in
            if !visible {
                resetHoverState(clearHoveringBar: false)
            }
        }
        .onChange(of: controller.currentMediaURL) { _, _ in
            isScrubbing = false
            isDraggingVolume = false
            resetHoverState(clearHoveringBar: true)
        }
        .onChange(of: controller.state.isPlaying) { _, playing in
            if playing {
                if visibility.isVisible {
                    visibility.scheduleAutoHide(isPlaying: true, isFullScreen: isFullScreen)
                }
            } else {
                visibility.reveal(isPlaying: false, isFullScreen: isFullScreen)
            }
        }
        .onChange(of: showSettingsPopover) { _, open in
            if open {
                resetHoverState(clearHoveringBar: false)
            }
            updateInteractionLock()
            if !open {
                visibility.scheduleAutoHide(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            }
        }
        .onChange(of: showEpisodesPopover) { _, open in
            if open {
                resetHoverState(clearHoveringBar: false)
            }
            updateInteractionLock()
            if !open {
                visibility.scheduleAutoHide(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            }
        }
        .onDisappear {
            hoveringBar = false
            hoveredControl = nil
            hoverTime = nil
            isDraggingVolume = false
            isScrubbing = false
            scrubThumbnailTask?.cancel()
            scrubThumbnailTask = nil
            scrubThumbnail = nil
            lastThumbnailRequestKey = nil
            visibility.setInteractionLocked(false, reason: "macHUD")
        }
        .animation(.easeInOut(duration: 0.18), value: visibility.isVisible)
    }

    private func requestThumbnailIfNeeded(url: URL, at seconds: Double) {
        guard seconds.isFinite else { return }
        let bucket = Int((max(0, seconds) / 5.0).rounded())
        let key = "\(url.absoluteString)#\(bucket)"
        guard lastThumbnailRequestKey != key else { return }
        lastThumbnailRequestKey = key
        scrubThumbnailTask?.cancel()
        scrubThumbnailTask = Task {
            let img = await controller.thumbnailGenerator.thumbnail(for: url, at: seconds)
            guard !Task.isCancelled, controller.currentMediaURL == url else { return }
            scrubThumbnail = img
        }
    }

    private func resetHoverState(clearHoveringBar: Bool) {
        hoveredControl = nil
        hoverTime = nil
        scrubThumbnailTask?.cancel()
        scrubThumbnailTask = nil
        scrubThumbnail = nil
        lastThumbnailRequestKey = nil
        if clearHoveringBar && hoveringBar {
            hoveringBar = false
            updateInteractionLock()
            visibility.scheduleAutoHide(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
        }
    }

    private func setHoveredControl(_ control: MacHoverControl, hovering: Bool) {
        if hovering {
            hoveredControl = control
        } else if hoveredControl == control {
            hoveredControl = nil
        }
    }
}

public struct TrackAndDelayPanel: View {
    @ObservedObject public var controller: PlayerSessionController
    public var mediaKey: String
    public var onLoadExternalSubtitle: (() -> Void)?
    public var onSearchOnlineSubtitle: (() -> Void)?
    public var onScreenshot: (() -> Void)?
    public var onAddBookmark: (() -> Void)?
    public var onOpenSubtitleBrowser: (() -> Void)?
    public var onOpenCaptureTools: (() -> Void)?
    public var onOpenSceneBrowser: (() -> Void)?

    @ObservedObject private var bookmarkStore = PlaybackBookmarkStore.shared
    @ObservedObject private var audioRoute = AudioRouteLatencyManager.shared

    public init(
        controller: PlayerSessionController,
        mediaKey: String = "",
        onLoadExternalSubtitle: (() -> Void)? = nil,
        onSearchOnlineSubtitle: (() -> Void)? = nil,
        onScreenshot: (() -> Void)? = nil,
        onAddBookmark: (() -> Void)? = nil,
        onOpenSubtitleBrowser: (() -> Void)? = nil,
        onOpenCaptureTools: (() -> Void)? = nil,
        onOpenSceneBrowser: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.mediaKey = mediaKey
        self.onLoadExternalSubtitle = onLoadExternalSubtitle
        self.onSearchOnlineSubtitle = onSearchOnlineSubtitle
        self.onScreenshot = onScreenshot
        self.onAddBookmark = onAddBookmark
        self.onOpenSubtitleBrowser = onOpenSubtitleBrowser
        self.onOpenCaptureTools = onOpenCaptureTools
        self.onOpenSceneBrowser = onOpenSceneBrowser
    }

    public var body: some View {
        let effectiveKey = mediaKey.isEmpty ? (controller.currentMediaURL?.absoluteString ?? "") : mediaKey
        let savedBookmarks = effectiveKey.isEmpty ? [] : bookmarkStore.bookmarks(for: effectiveKey)
        VStack(alignment: .leading, spacing: 14) {
            Text(uiText("播放倍速", "Playback Speed"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            PlaybackRateButtons(controller: controller)

            Divider()

            // 循环模式、A-B 循环与截图快捷操作
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(uiText("循环模式", "Loop"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { controller.loopMode },
                        set: { controller.setLoopMode($0) }
                    )) {
                        ForEach(PlaybackLoopMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                }

                HStack(spacing: 8) {
                    Button(controller.abLoopA == nil
                           ? uiText("设 A-B 起点", "Set A-B Start")
                           : (controller.abLoopB == nil ? uiText("设 A-B 终点", "Set A-B End") : uiText("清除 A-B", "Clear A-B"))) {
                        _ = controller.cycleABLoop()
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    if let a = controller.abLoopA {
                        Text(controller.abLoopB.map { "\(PlaybackTimeFormatter.format(a)) – \(PlaybackTimeFormatter.format($0))" }
                             ?? "\(PlaybackTimeFormatter.format(a)) – …")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer()
                    if let onScreenshot {
                        Button {
                            onScreenshot()
                        } label: {
                            Label(uiText("截屏", "Capture"), systemImage: "camera")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            Divider()

            // 画面比例、几何变换与 5 项色彩 EQ
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(uiText("画面比例", "Aspect Ratio"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { controller.videoAspectMode },
                        set: { controller.setVideoAspectMode($0) }
                    )) {
                        ForEach(VideoAspectMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                }

                if controller.supportsMPVTuning {
                    HStack(spacing: 8) {
                        Button {
                            _ = controller.rotateVideoClockwise()
                        } label: {
                            Label("\(controller.tuning.videoRotation)°", systemImage: "rotate.right")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            _ = controller.toggleFlipHorizontal()
                        } label: {
                            Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .tint(controller.tuning.flipHorizontal ? Color.accentColor : nil)

                        Button {
                            _ = controller.toggleFlipVertical()
                        } label: {
                            Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .tint(controller.tuning.flipVertical ? Color.accentColor : nil)

                        Spacer()
                        Button(uiText("重置几何", "Reset")) {
                            controller.resetVideoGeometry()
                        }
                        .font(.caption2)
                    }

                    HStack {
                        Text(uiText("画面裁剪", "Crop"))
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.tuning.videoCrop },
                            set: { _ = controller.setVideoCrop($0) }
                        )) {
                            ForEach(VideoCropPreset.allCases.filter { $0 != .custom || controller.tuning.videoCrop == .custom }) { crop in
                                Text(crop.displayName).tag(crop)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 140)
                    }

                    HStack {
                        Text(uiText("画质增强预设", "Enhancement"))
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.tuning.enhancementPreset },
                            set: { _ = controller.setEnhancementPreset($0) }
                        )) {
                            ForEach(BuiltInEnhancementPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 170)
                    }

                    Toggle(uiText("帧率平滑补帧 (Interpolation)", "Smooth Motion Interpolation"), isOn: Binding(
                        get: { controller.tuning.motionInterpolation },
                        set: { _ = controller.setMotionInterpolation($0) }
                    ))
                    .font(.caption)

                    HStack {
                        Text(uiText("3D / VR 投影", "3D / VR Mode"))
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.tuning.projectionMode },
                            set: { _ = controller.setProjectionMode($0) }
                        )) {
                            ForEach(VideoProjectionMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 170)
                    }

                    if controller.tuning.projectionMode.isVRInteractive {
                        HStack(spacing: 8) {
                            Text(String(format: "VR %.0f° / %.0f° · FOV %.0f°", controller.tuning.vrYaw, controller.tuning.vrPitch, controller.tuning.vrFOV))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(uiText("重置视角", "Reset View")) {
                                controller.resetVRViewport()
                            }
                            .font(.caption2)
                        }
                    }

                    #if !os(tvOS)
                    DisclosureGroup(uiText("画面色彩均衡器", "Video Color EQ")) {
                        VStack(spacing: 6) {
                            colorEQSlider(uiText("亮度", "Brightness"), keyPath: \.brightness)
                            colorEQSlider(uiText("对比度", "Contrast"), keyPath: \.contrast)
                            colorEQSlider(uiText("饱和度", "Saturation"), keyPath: \.saturation)
                            colorEQSlider(uiText("伽马", "Gamma"), keyPath: \.gamma)
                            colorEQSlider(uiText("色调", "Hue"), keyPath: \.hue)
                            HStack {
                                Spacer()
                                Button(uiText("重置色彩", "Reset Color")) {
                                    controller.resetVideoColorEQ()
                                }
                                .font(.caption2)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption.weight(.semibold))
                    #endif
                }

                // 场景浏览与采集/裁剪/GIF 对 AVPlayer (MP4/MOV) 与 MPV 均可用，放于 supportsMPVTuning 之外。
                if onOpenSceneBrowser != nil || onOpenCaptureTools != nil {
                    HStack(spacing: 8) {
                        if let onOpenSceneBrowser {
                            Button(action: onOpenSceneBrowser) {
                                Label(uiText("场景浏览", "Scenes"), systemImage: "square.grid.3x3")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                        if let onOpenCaptureTools {
                            Button(action: onOpenCaptureTools) {
                                Label(uiText("采集 / 裁剪 / GIF", "Capture & Export"), systemImage: "scissors")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }

            // 书签列表
            if !effectiveKey.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(uiText("时间书签（\(savedBookmarks.count)）", "Bookmarks (\(savedBookmarks.count))"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            if let onAddBookmark {
                                onAddBookmark()
                            } else {
                                bookmarkStore.add(mediaKey: effectiveKey, timestamp: controller.currentTime)
                            }
                        } label: {
                            Label(uiText("添加当前时刻", "Add Now"), systemImage: "bookmark.fill")
                                .font(.caption2)
                        }
                        #if !os(tvOS)
                        .buttonStyle(.borderless)
                        #endif
                    }
                    ForEach(savedBookmarks) { bm in
                        HStack(spacing: 8) {
                            Button {
                                controller.seek(to: bm.timestamp, exact: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(PlaybackTimeFormatter.format(bm.timestamp))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Color.yellow)
                                        .frame(width: 48, alignment: .leading)
                                    Text(bm.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                                .contentShape(Rectangle())
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                            Spacer()
                            Button {
                                bookmarkStore.remove(id: bm.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                }
            }

            if !controller.chapters.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(uiText("章节（\(controller.chapters.count)）", "Chapters (\(controller.chapters.count))"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    let currentChap = controller.currentChapter()
                    ForEach(controller.chapters) { chapter in
                        Button {
                            controller.seek(to: chapter.startTime, exact: true)
                        } label: {
                            HStack(spacing: 8) {
                                Text(PlaybackTimeFormatter.format(chapter.startTime))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, alignment: .leading)
                                Text(chapter.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                if currentChap?.id == chapter.id {
                                    Image(systemName: "checkmark")
                                        .font(.caption2)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
                    }
                }
            }

            if !controller.discTitles.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(uiText("原盘标题（\(controller.discTitles.count)）", "Disc Titles (\(controller.discTitles.count))"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(controller.discTitles) { title in
                        Button {
                            _ = controller.selectDiscTitle(index: title.id)
                        } label: {
                            HStack {
                                Text(title.label).font(.caption)
                                Spacer()
                                if title.id == controller.currentDiscTitleIndex {
                                    Image(systemName: "checkmark").font(.caption2).foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
                    }
                }
            }

            Divider()

            Text(uiText("音轨", "Audio Tracks"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            AudioTrackButtons(controller: controller)

            if controller.supportsMPVTuning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(uiText("音量增强", "Volume Boost"))
                            .font(.caption)
                        Spacer()
                        ForEach([100, 150, 200, 300], id: \.self) { pct in
                            Button("\(pct)%") { controller.setAudioBoostPercent(pct) }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(controller.audioBoostPercent == pct ? Color.accentColor : Color.secondary)
                        }
                    }

                    Toggle(uiText("人声对白增强", "Dialogue Enhancement"), isOn: Binding(
                        get: { controller.tuning.dialogueEnhancement },
                        set: { _ = controller.setDialogueEnhancement($0) }
                    ))
                    .font(.caption)

                    Toggle(uiText("夜间模式（动态范围压缩）", "Night Mode (DRC)"), isOn: Binding(
                        get: { controller.tuning.compression },
                        set: { enabled in
                            var next = controller.tuning
                            next.compression = enabled
                            controller.applyTuning(next)
                        }
                    ))
                    .font(.caption)

                    Toggle(uiText("动态音量标准化", "Volume Normalization"), isOn: Binding(
                        get: { controller.tuning.normalize },
                        set: { enabled in
                            var next = controller.tuning
                            next.normalize = enabled
                            controller.applyTuning(next)
                        }
                    ))
                    .font(.caption)

                    HStack {
                        Text(uiText("声道与人声", "Channel Mode"))
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.tuning.audioChannelMode },
                            set: { _ = controller.setAudioChannelMode($0) }
                        )) {
                            ForEach(AudioChannelMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 170)
                    }

                    HStack(spacing: 8) {
                        Text(uiText("移调（半音）", "Pitch Shift"))
                            .font(.caption)
                        Spacer()
                        Button("-") { _ = controller.setAudioPitch(semitones: controller.tuning.audioPitchSemitones - 1) }
                            .controlSize(.mini)
                        Text(String(format: "%+.0f", controller.tuning.audioPitchSemitones))
                            .font(.caption.monospacedDigit())
                            .frame(width: 28, alignment: .center)
                        Button("+") { _ = controller.setAudioPitch(semitones: controller.tuning.audioPitchSemitones + 1) }
                            .controlSize(.mini)
                        if abs(controller.tuning.audioPitchSemitones) >= 0.1 {
                            Button(uiText("重置", "Reset")) { _ = controller.setAudioPitch(semitones: 0) }
                                .font(.caption2)
                        }
                    }

                    #if os(macOS)
                    HStack {
                        Text(uiText("音频直通", "Passthrough"))
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.tuning.passthroughCodec },
                            set: { codec in
                                var next = controller.tuning
                                next.passthroughCodec = codec
                                _ = controller.applyTuning(next, persist: true)
                            }
                        )) {
                            ForEach(AudioPassthroughCodec.allCases) { codec in
                                Text(codec.displayName).tag(codec)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 170)
                    }

                    Toggle(uiText("CoreAudio 独占模式（避开系统混音）", "CoreAudio Exclusive Mode"), isOn: Binding(
                        get: { controller.tuning.exclusiveAudioOutput },
                        set: { _ = controller.setExclusiveAudioOutput($0) }
                    ))
                    .font(.caption)
                    #endif

                    HStack {
                        Text(uiText("蓝牙延迟补偿", "Bluetooth Sync"))
                            .font(.caption)
                        Spacer()
                        Button("-0.05") { controller.setBluetoothAudioDelayOffset(audioRoute.bluetoothDelayOffset - 0.05) }
                            .controlSize(.mini)
                        Text(String(format: "%+.2fs", audioRoute.bluetoothDelayOffset))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 44, alignment: .center)
                        Button("+0.05") { controller.setBluetoothAudioDelayOffset(audioRoute.bluetoothDelayOffset + 0.05) }
                            .controlSize(.mini)
                    }

                    HStack {
                        Text(uiText("10 段均衡器预设", "10-Band EQ"))
                            .font(.caption)
                        Spacer()
                        Menu {
                            ForEach(AudioEQPreset.allCases) { preset in
                                Button(preset.displayName) {
                                    _ = controller.applyAudioEQPreset(preset)
                                }
                            }
                        } label: {
                            Text(uiText("选择预设", "Presets"))
                                .font(.caption)
                        }
                    }
                }
            }

            Divider()

            SubtitleControls(
                controller: controller,
                onLoadExternalSubtitle: onLoadExternalSubtitle,
                onSearchOnlineSubtitle: onSearchOnlineSubtitle,
                onOpenSubtitleBrowser: onOpenSubtitleBrowser
            )
        }
    }

    #if !os(tvOS)
    @ViewBuilder
    private func colorEQSlider(_ label: String, keyPath: WritableKeyPath<PlaybackTuning, Int>) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .frame(width: 48, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(controller.tuning[keyPath: keyPath]) },
                    set: { val in
                        var next = controller.tuning
                        next[keyPath: keyPath] = Int(val.rounded())
                        controller.applyTuning(next, persist: true)
                    }
                ),
                in: -100...100,
                step: 1
            )
            .controlSize(.mini)
            Text("\(controller.tuning[keyPath: keyPath])")
                .font(.caption2.monospacedDigit())
                .frame(width: 30, alignment: .trailing)
        }
    }
    #endif
}

#if os(macOS)
private struct MacRoutePickerButton: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.player = player
        picker.isRoutePickerButtonBordered = false
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}
#endif
