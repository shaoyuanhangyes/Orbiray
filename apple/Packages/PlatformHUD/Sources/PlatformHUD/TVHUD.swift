import CorePlayer
import SwiftUI
#if os(tvOS)
import AVKit
#endif

/// tvOS Siri Remote 焦点友好播控条：支持遥控器播放/暂停、自动/手动隐藏与恢复、选集、倍速、音轨、字幕与画中画。
public struct TVHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var onDismiss: (() -> Void)?
    public var onSearchOnlineSubtitle: (() -> Void)?
    public var isUpNextVisible: Bool

    @Environment(\.playerQueue) private var queue
    @State private var subtitles = false
    @State private var showingRate = false
    @State private var showingAudio = false
    @State private var showingEpisodes = false
    @State private var previewSeconds: Double?
    @State private var previewImage: CGImage?
    @State private var previewTask: Task<Void, Never>?
    #if os(tvOS)
    @State private var pip: AVPictureInPictureController?
    @State private var pipObservation: NSKeyValueObservation?
    @State private var pipPendingStart = false
    #endif
    @FocusState private var focusedControl: Control?

    private enum Control: Hashable {
        case hiddenBackdrop
        case back10
        case playPause
        case forward10
        case episodes
        case subtitles
        case pip
    }

    private var hasPresentedSheet: Bool {
        subtitles || showingRate || showingAudio || showingEpisodes
    }

    private var shouldShowControls: Bool {
        visibility.isVisible || hasPresentedSheet || previewSeconds != nil
    }

    @MainActor
    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController? = nil,
        title: String = "",
        onDismiss: (() -> Void)? = nil,
        onSearchOnlineSubtitle: (() -> Void)? = nil,
        isUpNextVisible: Bool = false
    ) {
        self.controller = controller
        self.visibility = visibility ?? HUDVisibilityController(autoHideDelay: 4.0)
        self.title = title
        self.onDismiss = onDismiss
        self.onSearchOnlineSubtitle = onSearchOnlineSubtitle
        self.isUpNextVisible = isUpNextVisible
    }

    public var body: some View {
        ZStack {
            if !shouldShowControls {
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

            if shouldShowControls {
                VStack {
                    Spacer()
                    VStack(spacing: 16) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(.title3.weight(.semibold))
                                    .lineLimit(1)
                                if queue.labels.count > 1, queue.labels.indices.contains(queue.selected) {
                                    Text(queue.labels[queue.selected])
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Text("\(PlaybackTimeFormatter.format(controller.currentTime)) / \(PlaybackTimeFormatter.format(controller.duration))")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        ProgressView(value: controller.duration > 0 ? min(controller.currentTime / controller.duration, 1.0) : 0)
                            .overlay(alignment: .top) {
                                if let previewSeconds {
                                    ScrubThumbnailOverlay(image: previewImage, seconds: previewSeconds)
                                        .offset(y: -118)
                                }
                            }

                        HStack(spacing: 24) {
                            Button {
                                let target = max(0, controller.currentTime - 10)
                                controller.seekBy(delta: -10, exact: false)
                                showPreview(at: target)
                                visibility.reveal(isPlaying: controller.state.isPlaying)
                            } label: {
                                Image(systemName: "gobackward.10")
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
                                let target = controller.duration > 0
                                    ? min(controller.duration, controller.currentTime + 10)
                                    : controller.currentTime + 10
                                controller.seekBy(delta: 10, exact: false)
                                showPreview(at: target)
                                visibility.reveal(isPlaying: controller.state.isPlaying)
                            } label: {
                                Image(systemName: "goforward.10")
                            }
                            .focused($focusedControl, equals: .forward10)

                            if queue.labels.count > 1 {
                                Button(uiText("选集", "Episodes"), systemImage: "list.bullet") {
                                    showingEpisodes = true
                                }
                                .focused($focusedControl, equals: .episodes)
                                .sheet(isPresented: $showingEpisodes) {
                                    episodesSheet
                                }
                            }

                            #if os(tvOS)
                            PlaybackChoiceMenus(controller: controller, showingRate: $showingRate, showingAudio: $showingAudio)
                            Button(uiText("字幕"), systemImage: "captions.bubble") { subtitles = true }
                                .focused($focusedControl, equals: .subtitles)
                                .sheet(isPresented: $subtitles) {
                                    SubtitleSheet(controller: controller, onSearchOnlineSubtitle: onSearchOnlineSubtitle)
                                }
                            if controller.activeBackendType == .avPlayer,
                               let layer = controller.avBackend.displayLayer,
                               AVPictureInPictureController.isPictureInPictureSupported() {
                                Button(uiText("画中画", "PiP"), systemImage: "pip.enter") {
                                    ensurePiPController(for: layer)
                                    if pip?.isPictureInPictureActive == true {
                                        cancelPendingPiP()
                                        pip?.stopPictureInPicture()
                                    } else if pip?.isPictureInPicturePossible == true {
                                        cancelPendingPiP()
                                        pip?.startPictureInPicture()
                                    } else if let pipController = pip {
                                        pipPendingStart = true
                                        pipObservation?.invalidate()
                                        pipObservation = pipController.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { ctrl, _ in
                                            DispatchQueue.main.async {
                                                guard pipPendingStart, pip === ctrl, ctrl.isPictureInPicturePossible else { return }
                                                cancelPendingPiP()
                                                ctrl.startPictureInPicture()
                                            }
                                        }
                                    }
                                }
                                .focused($focusedControl, equals: .pip)
                            }
                            #endif
                        }
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(32)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: shouldShowControls)
        .onAppear {
            revealControls(focus: .playPause)
            #if os(tvOS)
            if controller.activeBackendType == .avPlayer,
               let layer = controller.avBackend.displayLayer {
                ensurePiPController(for: layer)
            }
            #endif
        }
        .onChange(of: hasPresentedSheet) { _, locked in
            visibility.isInteractionLocked = locked
            if !locked {
                revealControls(focus: .playPause)
            }
        }
        .onChange(of: controller.state.isPlaying) { _, playing in
            if playing {
                if visibility.isVisible && !hasPresentedSheet {
                    visibility.scheduleAutoHide(isPlaying: true)
                }
            } else {
                visibility.reveal(isPlaying: false)
            }
        }
        .onChange(of: visibility.isVisible) { _, visible in
            if visible {
                if !isUpNextVisible && (focusedControl == nil || focusedControl == .hiddenBackdrop) {
                    focusedControl = .playPause
                }
            } else if !isUpNextVisible {
                focusedControl = .hiddenBackdrop
            }
        }
        #if os(tvOS)
        .onPlayPauseCommand {
            controller.togglePlayPause()
            revealControls(focus: shouldShowControls ? (focusedControl ?? .playPause) : .playPause)
        }
        .onMoveCommand { direction in
            guard !isUpNextVisible else { return }
            if !shouldShowControls {
                switch direction {
                case .left:
                    let target = max(0, controller.currentTime - 10)
                    controller.seekBy(delta: -10, exact: false)
                    showPreview(at: target)
                    revealControls(focus: .back10)
                case .right:
                    let target = controller.duration > 0
                        ? min(controller.duration, controller.currentTime + 10)
                        : controller.currentTime + 10
                    controller.seekBy(delta: 10, exact: false)
                    showPreview(at: target)
                    revealControls(focus: .forward10)
                case .up, .down:
                    revealControls(focus: .playPause)
                @unknown default:
                    revealControls(focus: .playPause)
                }
            } else {
                visibility.reveal(isPlaying: controller.state.isPlaying)
            }
        }
        .onExitCommand {
            guard !isUpNextVisible else { return }
            if hasPresentedSheet {
                subtitles = false
                showingRate = false
                showingAudio = false
                showingEpisodes = false
                revealControls(focus: .playPause)
            } else if visibility.isVisible {
                previewSeconds = nil
                previewImage = nil
                previewTask?.cancel()
                visibility.hide()
                focusedControl = .hiddenBackdrop
            } else {
                onDismiss?()
            }
        }
        .onChange(of: controller.avBackend.displayLayer.map(ObjectIdentifier.init)) { _, _ in
            if controller.activeBackendType == .avPlayer,
               let layer = controller.avBackend.displayLayer {
                ensurePiPController(for: layer)
            } else {
                pip?.stopPictureInPicture()
                pip = nil
            }
        }
        .onDisappear {
            previewTask?.cancel()
            cancelPendingPiP()
            pip = nil
        }
        #endif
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
                Button(uiText("完成")) { showingEpisodes = false }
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

    private func revealControls(focus: Control) {
        visibility.reveal(isPlaying: controller.state.isPlaying)
        if !isUpNextVisible {
            focusedControl = focus
        }
    }

    #if os(tvOS)
    private func cancelPendingPiP() {
        pipPendingStart = false
        pipObservation?.invalidate()
        pipObservation = nil
    }

    private func ensurePiPController(for layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            cancelPendingPiP()
            pip = nil
            return
        }
        if pip == nil || pip?.playerLayer !== layer {
            cancelPendingPiP()
            pip?.stopPictureInPicture()
            pip = AVPictureInPictureController(playerLayer: layer)
        }
    }
    #endif

    private func showPreview(at target: Double) {
        previewSeconds = target
        previewTask?.cancel()
        previewTask = Task {
            if let url = controller.currentMediaURL {
                let img = await controller.thumbnailGenerator.thumbnail(for: url, at: target)
                guard !Task.isCancelled else { return }
                previewImage = img
            }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            previewSeconds = nil
            previewImage = nil
        }
    }
}
