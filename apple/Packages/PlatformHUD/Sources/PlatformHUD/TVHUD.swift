import CorePlayer
import SwiftUI
#if os(tvOS)
import AVKit
#endif

/// tvOS Infuse 风格 Siri Remote 焦点友好播控 HUD：
/// - 隐藏态连续按左/右快退/快进不劫持焦点，平滑连击跳转并展示预览浮层
/// - 下滑（或顶部抽屉按钮）呼出多标签信息抽屉：信息 / 字幕 / 音频 / 视频 / 章节
/// - 时间轴带章节刻度、剩余时间与预计结束时间
public struct TVHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var onDismiss: (() -> Void)?
    public var onSearchOnlineSubtitle: (() -> Void)?
    public var onOpenSubtitleBrowser: (() -> Void)?
    public var isUpNextVisible: Bool
    public var skipIntroSegment: MediaSegment?
    public var onSkipIntro: (() -> Void)?
    public var onDismissSkipIntro: (() -> Void)?
    public var onSharePlay: (() -> Void)?

    @Environment(\.playerQueue) private var queue
    @Environment(\.playerSessionID) private var playerSessionID
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var audioRoute = AudioRouteLatencyManager.shared
    @AppStorage(TVDisplayMatchSettings.enabledKey) private var matchDisplayCriteria = true
    @State private var showingDrawer = false
    @State private var drawerTab: DrawerTab = .info
    @State private var showingRate = false
    @State private var showingEpisodes = false
    @State private var signalSnapshot = PlaybackSignal()
    @State private var previewSeconds: Double?
    @State private var previewDelta: Double?
    @State private var previewImage: CGImage?
    @State private var previewHideTask: Task<Void, Never>?
    @State private var previewThumbTask: Task<Void, Never>?
    #if os(tvOS)
    @State private var pipCoordinator: ApplePictureInPictureCoordinator?
    @State private var pipNotice: String?
    #endif
    @FocusState private var focusedControl: Control?
    @FocusState private var drawerFocus: DrawerTab?

    private enum DrawerTab: String, CaseIterable, Identifiable {
        case info, subtitles, audio, video, chapters
        var id: String { rawValue }
        var title: String {
            switch self {
            case .info: return uiText("信息", "Info")
            case .subtitles: return uiText("字幕", "Subtitles")
            case .audio: return uiText("音频", "Audio")
            case .video: return uiText("视频", "Video")
            case .chapters: return uiText("章节", "Chapters")
            }
        }
    }

    private enum Control: Hashable {
        case hiddenBackdrop
        case skipIntro
        case back10
        case playPause
        case forward10
        case episodes
        case rate
        case drawer
        case pip
    }

    private var hasPresentedSheet: Bool {
        showingDrawer || showingRate || showingEpisodes
    }

    private var shouldShowControls: Bool {
        !isUpNextVisible && (visibility.isVisible || showingRate || showingEpisodes)
    }

    private var skipSeconds: Double {
        PlaybackTimeFormatter.configuredSkipSeconds
    }

    @MainActor
    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController? = nil,
        title: String = "",
        onDismiss: (() -> Void)? = nil,
        onSearchOnlineSubtitle: (() -> Void)? = nil,
        onOpenSubtitleBrowser: (() -> Void)? = nil,
        isUpNextVisible: Bool = false,
        skipIntroSegment: MediaSegment? = nil,
        onSkipIntro: (() -> Void)? = nil,
        onDismissSkipIntro: (() -> Void)? = nil,
        onSharePlay: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.visibility = visibility ?? HUDVisibilityController(autoHideDelay: 4.0)
        self.title = title
        self.onDismiss = onDismiss
        self.onSearchOnlineSubtitle = onSearchOnlineSubtitle
        self.onOpenSubtitleBrowser = onOpenSubtitleBrowser
        self.isUpNextVisible = isUpNextVisible
        self.skipIntroSegment = skipIntroSegment
        self.onSkipIntro = onSkipIntro
        self.onDismissSkipIntro = onDismissSkipIntro
        self.onSharePlay = onSharePlay
    }

    private func setFocusDeferred(_ control: Control) {
        Task { @MainActor in
            await Task.yield()
            guard !isUpNextVisible, !showingDrawer else { return }
            focusedControl = control
        }
    }

    public var body: some View {
        ZStack {
            if !shouldShowControls && !showingDrawer {
                Color.clear
                    .contentShape(Rectangle())
                    #if os(tvOS)
                    .focusable(!isUpNextVisible)
                    .focused($focusedControl, equals: .hiddenBackdrop)
                    .onTapGesture {
                        revealControls(focus: .playPause)
                    }
                    #endif
            }

            // 连续快进/快退时的轻量化时间浮层（不抢占底部按钮焦点）
            if !shouldShowControls && !showingDrawer, let previewSeconds {
                VStack {
                    Spacer()
                    ScrubThumbnailOverlay(
                        image: previewImage,
                        seconds: previewSeconds,
                        chapterTitle: controller.currentChapter(at: previewSeconds)?.title,
                        deltaSeconds: previewDelta
                    )
                    .padding(.bottom, 64)
                }
                .transition(.opacity)
            }

            #if os(tvOS)
            if let pipNotice {
                VStack {
                    Text(pipNotice)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 44)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
                .task(id: pipNotice) {
                    try? await Task.sleep(for: .seconds(2.5))
                    if !Task.isCancelled { self.pipNotice = nil }
                }
            }
            #endif

            // Infuse 风格顶部多标签抽屉（信息 / 字幕 / 音频 / 视频 / 章节）
            if showingDrawer {
                VStack {
                    topDrawer
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // 片头跳过按钮纳入 TVHUD 焦点与 Menu 树内，避免跳焦后误退出播放器
            if !isUpNextVisible, !showingDrawer, skipIntroSegment != nil, let onSkipIntro {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            onSkipIntro()
                            setFocusDeferred(shouldShowControls ? .playPause : .hiddenBackdrop)
                        } label: {
                            Label(uiText("跳过片头", "Skip Intro"), systemImage: "forward.fill")
                                .font(.headline)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 12)
                        }
                        .focused($focusedControl, equals: .skipIntro)
                    }
                    .padding(.trailing, 44)
                    .padding(.bottom, shouldShowControls ? 220 : 56)
                }
                .transition(.opacity)
            }

            if shouldShowControls && !showingDrawer {
                VStack {
                    Spacer()
                    VStack(spacing: 16) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title)
                                    .font(.title3.weight(.semibold))
                                    .lineLimit(1)
                                HStack(spacing: 10) {
                                    if queue.labels.count > 1, queue.labels.indices.contains(queue.selected) {
                                        Text(queue.labels[queue.selected])
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    if let chap = controller.currentChapter() {
                                        Text("· \(chap.title)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                let remaining = max(0, controller.duration - controller.currentTime)
                                Text("\(PlaybackTimeFormatter.format(controller.currentTime))  /  -\(PlaybackTimeFormatter.format(remaining))")
                                    .font(.callout.monospacedDigit())
                                if let endClock = PlaybackTimeFormatter.estimatedEndTimeText(remainingSeconds: remaining, rate: controller.playbackRate) {
                                    Text(uiText("预计 \(endClock) 结束", "Ends at \(endClock)"))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        GeometryReader { geo in
                            let w = max(1, geo.size.width)
                            let fraction = controller.duration > 0 ? min(max(controller.currentTime / controller.duration, 0), 1) : 0
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.24)).frame(height: 8)
                                Capsule().fill(.white).frame(width: w * fraction, height: 8)
                                if controller.duration > 0 && !controller.chapters.isEmpty {
                                    ForEach(controller.chapters.dropFirst()) { chapter in
                                        let ratio = max(0, min(1, chapter.startTime / controller.duration))
                                        Capsule()
                                            .fill(.black.opacity(0.6))
                                            .frame(width: 2.5, height: 8)
                                            .offset(x: ratio * w - 1)
                                    }
                                }
                            }
                        }
                        .frame(height: 10)
                        .overlay(alignment: .top) {
                            if let previewSeconds {
                                ScrubThumbnailOverlay(
                                    image: previewImage,
                                    seconds: previewSeconds,
                                    chapterTitle: controller.currentChapter(at: previewSeconds)?.title,
                                    deltaSeconds: previewDelta
                                )
                                .offset(y: -118)
                            }
                        }

                        HStack(spacing: 24) {
                            Button {
                                performSkip(delta: -skipSeconds)
                                visibility.reveal(isPlaying: controller.state.isPlaying)
                            } label: {
                                Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: false))
                            }
                            .focused($focusedControl, equals: .back10)

                            Button {
                                controller.togglePlayPause()
                                visibility.reveal(isPlaying: controller.state.isPlaying)
                            } label: {
                                Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            .focused($focusedControl, equals: .playPause)

                            Button {
                                performSkip(delta: skipSeconds)
                                visibility.reveal(isPlaying: controller.state.isPlaying)
                            } label: {
                                Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: true))
                            }
                            .focused($focusedControl, equals: .forward10)

                            if queue.labels.count > 1 {
                                Button(uiText("选集", "Episodes"), systemImage: "list.bullet") {
                                    showingEpisodes = true
                                }
                                .focused($focusedControl, equals: .episodes)
                            }

                            Button(PlaybackTimeFormatter.formatRate(controller.playbackRate), systemImage: "speedometer") {
                                showingRate = true
                            }
                            .focused($focusedControl, equals: .rate)

                            Button(uiText("信息与设置", "Settings"), systemImage: "slider.horizontal.3") {
                                openDrawer(tab: .subtitles)
                            }
                            .focused($focusedControl, equals: .drawer)

                            #if os(tvOS)
                            if canUseTVPiP {
                                Button(
                                    uiText("画中画", "PiP"),
                                    systemImage: controller.isPictureInPictureActive ? "pip.exit" : "pip.enter"
                                ) {
                                    toggleTVPiP()
                                }
                                .focused($focusedControl, equals: .pip)
                            }
                            #endif
                            if let onSharePlay {
                                Button(uiText("同播共享", "SharePlay"), systemImage: "shareplay") {
                                    onSharePlay()
                                }
                            }
                        }
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(32)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            #if os(tvOS)
            // Siri Remote 触控盘连续擦洗桥接：仅暂停且无弹窗/抽屉时激活，挂载到窗口级避免与方向键焦点冲突
            if !showingDrawer && !showingRate && !showingEpisodes && !isUpNextVisible && !controller.state.isPlaying {
                TVRemoteScrubBridge(
                    isEnabled: controller.duration > 0,
                    onScrubDeltaSeconds: { delta in
                        performContinuousRemoteScrub(delta: delta)
                    },
                    onScrubEnd: {
                        commitContinuousRemoteScrub()
                    }
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
            #endif
        }
        .sheet(isPresented: $showingEpisodes) {
            episodesSheet
        }
        .sheet(isPresented: $showingRate) {
            rateSheet
        }
        .animation(.easeOut(duration: 0.2), value: shouldShowControls)
        .animation(.easeOut(duration: 0.2), value: showingDrawer)
        .modifier(tvLifecycleModifier)
        #if os(tvOS)
        .modifier(tvRemoteAndPiPModifier)
        #endif
    }

    private var tvLifecycleModifier: some ViewModifier {
        TVLifecycleObserverModifier(
            onAppear: {
                revealControls(focus: .playPause)
                #if os(tvOS)
                ensureTVPiPCoordinator().sync(autoStartEnabled: false)
                #endif
            },
            scenePhase: scenePhase,
            onScenePhase: { phase in
                #if os(tvOS)
                if phase == .active {
                    if controller.activeBackendType == .mpv && !controller.isPictureInPictureActive {
                        controller.mpvBackend.setBackgroundVideoSuspended(false)
                    }
                    ensureTVPiPCoordinator().sync(autoStartEnabled: false)
                }
                #endif
            },
            matchDisplayCriteria: matchDisplayCriteria,
            onMatchDisplayCriteria: { enabled in
                #if os(tvOS)
                if !enabled {
                    TVDisplayCriteriaManager.shared.reset()
                } else if controller.activeBackendType == .avPlayer {
                    TVDisplayCriteriaManager.shared.applyFromAVPlayerItem(controller.avBackend.avPlayer.currentItem)
                } else if let target = (controller.mpvBackend.driver as? DynamicLibMPVDriver)?.queryDisplayMatchTarget() {
                    TVDisplayCriteriaManager.shared.apply(target: target)
                }
                #endif
            },
            hasPresentedSheet: hasPresentedSheet,
            onHasPresentedSheet: { locked in
                visibility.setInteractionLocked(locked, reason: "tvHUD")
                if !locked {
                    revealControls(focus: .playPause)
                }
            },
            skipIntroSegmentID: skipIntroSegment?.id,
            onSkipIntroSegmentID: { newId in
                if newId != nil {
                    if !shouldShowControls && !showingDrawer && !isUpNextVisible {
                        setFocusDeferred(.skipIntro)
                    }
                } else if focusedControl == .skipIntro {
                    setFocusDeferred(shouldShowControls ? .playPause : .hiddenBackdrop)
                }
            },
            isPlaying: controller.state.isPlaying,
            onIsPlaying: { playing in
                if playing {
                    if visibility.isVisible && !hasPresentedSheet {
                        visibility.scheduleAutoHide(isPlaying: true)
                    }
                } else {
                    visibility.reveal(isPlaying: false)
                }
            },
            isVisible: visibility.isVisible,
            onIsVisible: { visible in
                if visible {
                    if !isUpNextVisible && !showingDrawer && (focusedControl == nil || focusedControl == .hiddenBackdrop) {
                        setFocusDeferred(.playPause)
                    }
                } else if !isUpNextVisible && !showingDrawer {
                    setFocusDeferred(skipIntroSegment != nil ? .skipIntro : .hiddenBackdrop)
                }
            },
            isUpNextVisible: isUpNextVisible,
            onIsUpNextVisible: { visible in
                if visible {
                    showingDrawer = false
                    showingRate = false
                    showingEpisodes = false
                } else {
                    setFocusDeferred(shouldShowControls ? .playPause : .hiddenBackdrop)
                }
            },
            chaptersEmpty: controller.chapters.isEmpty,
            onChaptersEmpty: { empty in
                if empty && drawerTab == .chapters {
                    drawerTab = .info
                }
            }
        )
    }

    #if os(tvOS)
    private var tvRemoteAndPiPModifier: some ViewModifier {
        TVRemoteAndPiPModifier(
            controller: controller,
            onPlayPause: {
                controller.togglePlayPause()
                if !showingDrawer && !isUpNextVisible {
                    revealControls(focus: shouldShowControls ? (focusedControl ?? .playPause) : .playPause)
                }
            },
            onMove: { direction in
                guard !isUpNextVisible, !showingDrawer else { return }
                if !shouldShowControls {
                    let keepSkipFocus = (focusedControl == .skipIntro && skipIntroSegment != nil)
                    switch direction {
                    case .left:
                        performSkip(delta: -skipSeconds)
                        setFocusDeferred(keepSkipFocus ? .skipIntro : .hiddenBackdrop)
                    case .right:
                        performSkip(delta: skipSeconds)
                        setFocusDeferred(keepSkipFocus ? .skipIntro : .hiddenBackdrop)
                    case .down:
                        openDrawer(tab: .info)
                    case .up:
                        revealControls(focus: .playPause)
                    @unknown default:
                        revealControls(focus: .playPause)
                    }
                } else {
                    visibility.reveal(isPlaying: controller.state.isPlaying)
                }
            },
            onExit: {
                guard !isUpNextVisible else { return }
                if hasPresentedSheet {
                    showingDrawer = false
                    showingRate = false
                    showingEpisodes = false
                    revealControls(focus: .playPause)
                } else if visibility.isVisible {
                    previewSeconds = nil
                    previewDelta = nil
                    previewImage = nil
                    previewHideTask?.cancel()
                    previewThumbTask?.cancel()
                    visibility.hide()
                    setFocusDeferred(skipIntroSegment != nil ? .skipIntro : .hiddenBackdrop)
                } else if skipIntroSegment != nil, let onDismissSkipIntro {
                    onDismissSkipIntro()
                    setFocusDeferred(.hiddenBackdrop)
                } else {
                    onDismiss?()
                }
            },
            onSyncPiP: {
                ensureTVPiPCoordinator().sync(autoStartEnabled: false)
            },
            onSyncTime: {
                pipCoordinator?.syncTimeIfDrifted()
            },
            onDisappear: {
                visibility.setInteractionLocked(false, reason: "tvHUD")
                previewHideTask?.cancel()
                previewThumbTask?.cancel()
                cleanupTVPiP()
            }
        )
    }
    #endif

    private func openDrawer(tab: DrawerTab) {
        let resolvedTab: DrawerTab = (tab == .chapters && controller.chapters.isEmpty) ? .info : tab
        drawerTab = resolvedTab
        showingDrawer = true
        visibility.setInteractionLocked(true, reason: "tvHUD")
        Task { @MainActor in
            await Task.yield()
            if showingDrawer { drawerFocus = resolvedTab }
        }
        Task {
            signalSnapshot = await PlaybackSignal.read(controller)
        }
    }

    private var availableDrawerTabs: [DrawerTab] {
        controller.chapters.isEmpty
            ? [.info, .subtitles, .audio, .video]
            : DrawerTab.allCases
    }

    private var topDrawer: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 18) {
                ForEach(availableDrawerTabs) { tab in
                    Button {
                        drawerTab = tab
                        if tab == .info {
                            Task { signalSnapshot = await PlaybackSignal.read(controller) }
                        }
                    } label: {
                        Text(tab.title)
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(drawerTab == tab ? Color.white.opacity(0.24) : Color.clear, in: Capsule())
                    }
                    .focused($drawerFocus, equals: tab)
                }
                Spacer()
                Button(uiText("关闭", "Done")) {
                    showingDrawer = false
                }
            }

            Divider()

            ScrollView {
                switch drawerTab {
                case .info:
                    VStack(alignment: .leading, spacing: 10) {
                        Text(title).font(.title3.bold())
                        HStack(spacing: 24) {
                            drawerMeta(uiText("引擎", "Engine"), signalSnapshot.engine)
                            if !signalSnapshot.resolution.isEmpty {
                                drawerMeta(uiText("分辨率", "Resolution"), signalSnapshot.resolution)
                            }
                            if !signalSnapshot.videoCodec.isEmpty {
                                drawerMeta(uiText("编码", "Codec"), signalSnapshot.videoCodec)
                            }
                            drawerMeta(uiText("色彩", "Color"), signalSnapshot.source)
                            drawerMeta(uiText("音频", "Audio"), signalSnapshot.audio)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                case .subtitles:
                    SubtitleControls(
                        controller: controller,
                        onLoadExternalSubtitle: nil,
                        onSearchOnlineSubtitle: onSearchOnlineSubtitle.map { action in
                            {
                                showingDrawer = false
                                action()
                            }
                        },
                        onOpenSubtitleBrowser: onOpenSubtitleBrowser.map { action in
                            {
                                showingDrawer = false
                                action()
                            }
                        }
                    )
                case .audio:
                    VStack(alignment: .leading, spacing: 14) {
                        AudioTrackButtons(controller: controller)
                        if controller.supportsMPVTuning {
                            Divider()
                            HStack(spacing: 16) {
                                Text(uiText("音量增强", "Volume Boost")).font(.callout)
                                ForEach([100, 150, 200, 300], id: \.self) { pct in
                                    Button {
                                        controller.setAudioBoostPercent(pct)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text("\(pct)%")
                                            if controller.audioBoostPercent == pct {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                            Toggle(uiText("人声对白增强", "Dialogue Enhancement"), isOn: Binding(
                                get: { controller.tuning.dialogueEnhancement },
                                set: { _ = controller.setDialogueEnhancement($0) }
                            ))
                            Toggle(uiText("夜间模式（DRC）", "Night Mode (DRC)"), isOn: Binding(
                                get: { controller.tuning.compression },
                                set: { v in var t = controller.tuning; t.compression = v; controller.applyTuning(t) }
                            ))
                            Toggle(uiText("音量标准化", "Volume Normalization"), isOn: Binding(
                                get: { controller.tuning.normalize },
                                set: { v in var t = controller.tuning; t.normalize = v; controller.applyTuning(t) }
                            ))
                            Toggle(uiText("变速不变调", "Keep Audio Pitch"), isOn: Binding(
                                get: { controller.tuning.audioPitchCorrection },
                                set: { _ = controller.setAudioPitch(correction: $0) }
                            ))
                            Text(uiText("声道模式 / 人声消除", "Channel Mode")).font(.callout)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(AudioChannelMode.allCases) { mode in
                                        Button {
                                            _ = controller.setAudioChannelMode(mode)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(mode.displayName)
                                                if controller.tuning.audioChannelMode == mode {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            Text(uiText("10 段均衡器预设", "10-Band EQ")).font(.callout)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(AudioEQPreset.allCases) { preset in
                                        Button {
                                            _ = controller.applyAudioEQPreset(preset)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(preset.displayName)
                                                if controller.tuning.eqBands == preset.bands {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            Divider()
                            Text(uiText("多声道 LPCM 输出", "Multichannel LPCM Output")).font(.callout)
                            HStack(spacing: 12) {
                                ForEach(AudioOutputChannelLayout.allCases) { layout in
                                    Button {
                                        controller.setAudioOutputChannelLayout(layout)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(layout.displayName)
                                            if controller.audioOutputChannelLayout == layout {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                            HStack(spacing: 14) {
                                Text(uiText("蓝牙延迟补偿", "Bluetooth Sync")).font(.callout)
                                Button("-0.05s") { controller.setBluetoothAudioDelayOffset(audioRoute.bluetoothDelayOffset - 0.05) }
                                Text(String(format: "%+.2fs", audioRoute.bluetoothDelayOffset)).monospacedDigit()
                                Button("+0.05s") { controller.setBluetoothAudioDelayOffset(audioRoute.bluetoothDelayOffset + 0.05) }
                            }
                        } else if controller.mpvBackend.isAvailable {
                            Button(uiText("切换到 MPV 启用音量增强与夜间模式", "Switch to MPV for Boost & Night Mode")) {
                                controller.enableAdvancedPlayback()
                                showingDrawer = false
                            }
                        }
                    }
                case .video:
                    VStack(alignment: .leading, spacing: 14) {
                        Text(uiText("画面比例", "Aspect Ratio")).font(.headline)
                        HStack(spacing: 14) {
                            ForEach(VideoAspectMode.allCases) { mode in
                                Button {
                                    controller.setVideoAspectMode(mode)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(mode.displayName)
                                        if controller.videoAspectMode == mode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                        HStack(spacing: 16) {
                            Button(uiText("循环：\(controller.loopMode.displayName)", "Loop: \(controller.loopMode.displayName)")) {
                                _ = controller.cycleLoopMode()
                            }
                            Button(controller.abLoopA == nil
                                   ? uiText("A-B 起点", "Set A-B Start")
                                   : (controller.abLoopB == nil ? uiText("A-B 终点", "Set A-B End") : uiText("清除 A-B", "Clear A-B"))) {
                                _ = controller.cycleABLoop()
                            }
                            if controller.supportsMPVTuning {
                                Button(uiText("旋转 \(controller.tuning.videoRotation)°", "Rotate \(controller.tuning.videoRotation)°")) {
                                    _ = controller.rotateVideoClockwise()
                                }
                                Button(uiText("重置几何", "Reset Geometry")) {
                                    controller.resetVideoGeometry()
                                }
                                Button(controller.tuning.motionInterpolation ? uiText("补帧：开", "Interpolation: On") : uiText("补帧：关", "Interpolation: Off")) {
                                    _ = controller.setMotionInterpolation(!controller.tuning.motionInterpolation)
                                }
                            }
                        }
                        Toggle(uiText("自动匹配帧率与动态范围 (HDMI)", "Match Frame Rate & Dynamic Range"), isOn: $matchDisplayCriteria)
                        if controller.supportsMPVTuning {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(BuiltInEnhancementPreset.allCases) { preset in
                                        Button {
                                            _ = controller.setEnhancementPreset(preset)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(preset.displayName)
                                                if controller.tuning.enhancementPreset == preset {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            // tvOS 遥控器无自由拖拽环视手势，仅保留 2D 与 3D SBS/OU/红蓝投影模式。
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(VideoProjectionMode.allCases.filter { !$0.isVRInteractive }) { mode in
                                        Button {
                                            _ = controller.setProjectionMode(mode)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(mode.displayName)
                                                if controller.tuning.projectionMode == mode {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            Text(uiText("HDR 色调映射曲线", "HDR Tone Mapping")).font(.callout)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(["auto", "bt.2390", "bt.2446a", "reinhard", "mobius", "hable", "clip"], id: \.self) { curve in
                                        Button {
                                            var t = controller.tuning; t.mapping = curve; _ = controller.applyTuning(t)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(curve == "auto" ? uiText("自动", "Auto") : curve)
                                                if controller.tuning.mapping == curve { Image(systemName: "checkmark") }
                                            }
                                        }
                                    }
                                }
                            }
                            Text(uiText("HDR 目标峰值亮度", "HDR Target Peak")).font(.callout)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach([0, 203, 400, 800, 1000, 2000], id: \.self) { nit in
                                        Button {
                                            var t = controller.tuning; t.peak = nit; _ = controller.applyTuning(t)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(nit == 0 ? uiText("自动", "Auto") : "\(nit) nit")
                                                if controller.tuning.peak == nit { Image(systemName: "checkmark") }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if !controller.discTitles.isEmpty {
                            Text(uiText("原盘标题", "Disc Titles")).font(.headline)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(controller.discTitles) { item in
                                        Button {
                                            _ = controller.selectDiscTitle(index: item.id)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(item.label)
                                                if controller.currentDiscTitleIndex == item.id {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if controller.activeBackendType == .avPlayer && controller.mpvBackend.isAvailable {
                            Button(uiText("切换到 MPV 播放内核", "Switch to MPV Backend")) {
                                controller.enableAdvancedPlayback()
                                showingDrawer = false
                            }
                        }
                    }
                case .chapters:
                    VStack(alignment: .leading, spacing: 10) {
                        let currentChap = controller.currentChapter()
                        ForEach(controller.chapters) { chapter in
                            Button {
                                controller.seek(to: chapter.startTime, exact: true)
                                showingDrawer = false
                            } label: {
                                HStack {
                                    Text(PlaybackTimeFormatter.format(chapter.startTime)).monospacedDigit().foregroundStyle(.secondary)
                                    Text(chapter.title)
                                    Spacer()
                                    if currentChap?.id == chapter.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 360)
        }
        .padding(32)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, 48)
        .padding(.top, 32)
    }

    private func drawerMeta(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium))
        }
    }

    private var rateSheet: some View {
        VStack(spacing: 16) {
            HStack {
                Text(uiText("播放倍速", "Playback Speed")).font(.headline)
                Spacer()
                Button(uiText("完成", "Done")) { showingRate = false }
            }
            .padding()
            List {
                PlaybackRateButtons(controller: controller)
            }
        }
    }

    private var episodesSheet: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(uiText("选集", "Episodes")).font(.headline)
                    if !queue.title.isEmpty {
                        Text(queue.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if queue.labels.indices.contains(queue.selected - 1) {
                    Button(uiText("上一集", "Previous")) {
                        queue.select(queue.selected - 1)
                        showingEpisodes = false
                    }
                }
                if queue.labels.indices.contains(queue.selected + 1) {
                    Button(uiText("下一集", "Next")) {
                        queue.select(queue.selected + 1)
                        showingEpisodes = false
                    }
                }
                Button(uiText("完成", "Done")) { showingEpisodes = false }
            }
            .padding(.horizontal)
            .padding(.top)

            List {
                ForEach(queue.labels.indices, id: \.self) { idx in
                    Button {
                        queue.select(idx)
                        showingEpisodes = false
                    } label: {
                        HStack {
                            Text(queue.labels[idx])
                                .lineLimit(2)
                            Spacer()
                            if idx == queue.selected {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
    }

    private func performSkip(delta: Double) {
        let base = previewSeconds ?? controller.currentTime
        let target = max(0, controller.duration > 0 ? min(controller.duration, base + delta) : base + delta)
        let exact = abs(delta) <= 20.0 || !PlaybackTimeFormatter.preferKeyframeSeek
        controller.seek(to: target, exact: exact)
        previewDelta = (previewDelta ?? 0) + (target - base)
        showPreview(at: target, autoHide: true)
    }

    #if os(tvOS)
    private func performContinuousRemoteScrub(delta: Double) {
        guard controller.duration > 0 else { return }
        let base = previewSeconds ?? controller.currentTime
        let target = max(0, min(controller.duration, base + delta))
        previewDelta = target - controller.currentTime
        showPreview(at: target, autoHide: false)
    }

    private func commitContinuousRemoteScrub() {
        if let target = previewSeconds {
            controller.seek(to: target, exact: true)
            visibility.reveal(isPlaying: controller.state.isPlaying)
        }
        schedulePreviewAutoHide()
    }
    #endif

    private func revealControls(focus: Control) {
        visibility.reveal(isPlaying: controller.state.isPlaying)
        if !isUpNextVisible {
            setFocusDeferred(focus)
        }
    }

    #if os(tvOS)
    private var canUseTVPiP: Bool {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return false }
        switch controller.activeBackendType {
        case .avPlayer:
            return controller.avBackend.displayLayer != nil
        case .mpv:
            return controller.mpvBackend.pipDisplayLayer != nil
        }
    }

    private func ensureTVPiPCoordinator() -> ApplePictureInPictureCoordinator {
        if let existing = pipCoordinator {
            return existing
        }
        let created = ApplePictureInPictureCoordinator(controller: controller, sessionID: playerSessionID)
        pipCoordinator = created
        return created
    }

    private func toggleTVPiP() {
        if let errorMessage = ensureTVPiPCoordinator().togglePiP(autoStartEnabled: false) {
            pipNotice = errorMessage
        }
    }

    private func cleanupTVPiP() {
        pipCoordinator?.invalidate()
        pipCoordinator = nil
    }
    #endif

    private func showPreview(at target: Double, autoHide: Bool = true) {
        previewSeconds = target
        previewHideTask?.cancel()
        previewThumbTask?.cancel()
        if autoHide {
            schedulePreviewAutoHide()
        }
        if let url = controller.currentMediaURL {
            previewThumbTask = Task { @MainActor in
                let img = await controller.thumbnailGenerator.thumbnail(for: url, at: target)
                guard !Task.isCancelled, previewSeconds != nil, controller.currentMediaURL == url else { return }
                previewImage = img
            }
        }
    }

    private func schedulePreviewAutoHide() {
        previewHideTask?.cancel()
        // 独立 1.5s 定时收起，绝不被远端缩略图提取阻塞导致 previewSeconds 过期。
        previewHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            previewThumbTask?.cancel()
            previewSeconds = nil
            previewDelta = nil
            previewImage = nil
        }
    }
}

#if os(tvOS)
/// Siri Remote 触控盘连续擦洗桥接：挂载至 `UIWindow` 以接收间接触控滑动（`UITouch.TouchType.indirect`），
/// 仅在暂停且无弹窗时启用，实现平滑连续时间轴擦洗与松手精准定位。
private struct TVRemoteScrubBridge: UIViewRepresentable {
    let isEnabled: Bool
    let onScrubDeltaSeconds: (Double) -> Void
    let onScrubEnd: () -> Void

    final class AnchorView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    final class Coordinator: NSObject {
        var isEnabled = true
        var onScrubDeltaSeconds: (Double) -> Void
        var onScrubEnd: () -> Void
        private var lastTranslationX: CGFloat = 0
        private weak var attachedWindow: UIWindow?
        private lazy var panRecognizer: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            pan.cancelsTouchesInView = false
            return pan
        }()

        init(onScrubDeltaSeconds: @escaping (Double) -> Void, onScrubEnd: @escaping () -> Void) {
            self.onScrubDeltaSeconds = onScrubDeltaSeconds
            self.onScrubEnd = onScrubEnd
        }

        func attach(to window: UIWindow?) {
            if attachedWindow === window { return }
            if let old = attachedWindow {
                old.removeGestureRecognizer(panRecognizer)
            }
            attachedWindow = window
            if let window {
                window.addGestureRecognizer(panRecognizer)
            }
        }

        func detach() {
            attach(to: nil)
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard isEnabled else { return }
            let tx = recognizer.translation(in: recognizer.view).x
            switch recognizer.state {
            case .began:
                lastTranslationX = tx
            case .changed:
                let dx = tx - lastTranslationX
                guard abs(dx) >= 3 else { return }
                lastTranslationX = tx
                let velocityScale = min(3.5, max(0.35, abs(recognizer.velocity(in: recognizer.view).x) / 480.0))
                let deltaSeconds = Double(dx) * 0.12 * Double(velocityScale)
                onScrubDeltaSeconds(deltaSeconds)
            case .ended, .cancelled:
                lastTranslationX = 0
                onScrubEnd()
            default:
                break
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScrubDeltaSeconds: onScrubDeltaSeconds, onScrubEnd: onScrubEnd)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onScrubDeltaSeconds = onScrubDeltaSeconds
        context.coordinator.onScrubEnd = onScrubEnd
        context.coordinator.attach(to: uiView.window)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        uiView.onWindowChange = nil
        coordinator.detach()
    }
}

private struct TVRemoteAndPiPModifier: ViewModifier {
    @ObservedObject var controller: PlayerSessionController
    let onPlayPause: () -> Void
    let onMove: (MoveCommandDirection) -> Void
    let onExit: () -> Void
    let onSyncPiP: () -> Void
    let onSyncTime: () -> Void
    let onDisappear: () -> Void

    func body(content: Content) -> some View {
        content
            .onPlayPauseCommand(perform: onPlayPause)
            .onMoveCommand(perform: onMove)
            .onExitCommand(perform: onExit)
            .onChange(of: controller.activeBackendType) { _, _ in onSyncPiP() }
            .onChange(of: controller.avDisplayLayerVersion) { _, _ in onSyncPiP() }
            .onChange(of: controller.mpvPiPLayerVersion) { _, _ in onSyncPiP() }
            .onChange(of: controller.videoAspectVersion) { _, _ in onSyncPiP() }
            .onChange(of: controller.state) { _, _ in onSyncPiP() }
            .onChange(of: controller.duration) { _, _ in onSyncPiP() }
            .onChange(of: controller.playbackRate) { _, _ in onSyncPiP() }
            .onChange(of: controller.currentTime) { _, _ in onSyncTime() }
            .onDisappear(perform: onDisappear)
    }
}
#endif

private struct TVLifecycleObserverModifier: ViewModifier {
    let onAppear: () -> Void
    let scenePhase: ScenePhase
    let onScenePhase: (ScenePhase) -> Void
    let matchDisplayCriteria: Bool
    let onMatchDisplayCriteria: (Bool) -> Void
    let hasPresentedSheet: Bool
    let onHasPresentedSheet: (Bool) -> Void
    let skipIntroSegmentID: String?
    let onSkipIntroSegmentID: (String?) -> Void
    let isPlaying: Bool
    let onIsPlaying: (Bool) -> Void
    let isVisible: Bool
    let onIsVisible: (Bool) -> Void
    let isUpNextVisible: Bool
    let onIsUpNextVisible: (Bool) -> Void
    let chaptersEmpty: Bool
    let onChaptersEmpty: (Bool) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: onAppear)
            .onChange(of: scenePhase) { _, phase in onScenePhase(phase) }
            .onChange(of: matchDisplayCriteria) { _, enabled in onMatchDisplayCriteria(enabled) }
            .onChange(of: hasPresentedSheet) { _, locked in onHasPresentedSheet(locked) }
            .onChange(of: skipIntroSegmentID) { _, id in onSkipIntroSegmentID(id) }
            .onChange(of: isPlaying) { _, playing in onIsPlaying(playing) }
            .onChange(of: isVisible) { _, visible in onIsVisible(visible) }
            .onChange(of: isUpNextVisible) { _, visible in onIsUpNextVisible(visible) }
            .onChange(of: chaptersEmpty) { _, empty in onChaptersEmpty(empty) }
    }
}

