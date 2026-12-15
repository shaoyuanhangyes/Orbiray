import CorePlayer
import PlatformHUD
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit

/// macOS 无边框透明标题栏桥接（对标 IINA 悬浮播放窗）：
/// - 同步系统窗口标题、控制红黄绿交通灯按钮随 HUD 显隐
/// - 监听全屏进入/退出通知，全屏后自动隐藏标题栏与播控条
private struct BorderlessWindowBridge: NSViewRepresentable {
    var title: String
    var showWindowChrome: Bool
    var onFullScreenChange: (Bool) -> Void

    final class Coordinator: NSObject {
        var onFullScreenChange: (Bool) -> Void
        private weak var observedWindow: NSWindow?

        init(onFullScreenChange: @escaping (Bool) -> Void) {
            self.onFullScreenChange = onFullScreenChange
        }

        func attach(to window: NSWindow) {
            guard observedWindow !== window else { return }
            detach()
            observedWindow = window
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(handleWillEnterFullScreen), name: NSWindow.willEnterFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(handleDidEnterFullScreen), name: NSWindow.didEnterFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWillExitFullScreen), name: NSWindow.willExitFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(handleDidExitFullScreen), name: NSWindow.didExitFullScreenNotification, object: window)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observedWindow = nil
        }

        @objc private func handleWillEnterFullScreen() {
            onFullScreenChange(true)
        }

        @objc private func handleDidEnterFullScreen() {
            onFullScreenChange(true)
        }

        @objc private func handleWillExitFullScreen() {
            onFullScreenChange(false)
        }

        @objc private func handleDidExitFullScreen() {
            onFullScreenChange(false)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onFullScreenChange: onFullScreenChange)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                configure(window: window, coordinator: context.coordinator)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onFullScreenChange = onFullScreenChange
        if let window = nsView.window {
            configure(window: window, coordinator: context.coordinator)
        }
    }

    private func configure(window: NSWindow, coordinator: Coordinator) {
        // 对标 Infuse：不在窗口导航栏/标题栏显示任何文件名
        window.title = ""
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.backgroundColor = .black
        // 禁止独立播放窗被 macOS Saved Application State 持久化或冷启动恢复
        window.isRestorable = false
        window.restorationClass = nil

        let isFS = window.styleMask.contains(.fullScreen)
        let shouldShowButtons = showWindowChrome && !isFS
        for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let btn = window.standardWindowButton(buttonType) {
                btn.isHidden = !shouldShowButtons
                btn.alphaValue = shouldShowButtons ? 1.0 : 0.0
            }
        }
        coordinator.attach(to: window)
    }
}
#endif

public struct PlayerWindowView: View {
    @StateObject private var controller: PlayerSessionController
    @StateObject private var hudVisibility = HUDVisibilityController(autoHideDelay: 2.5)
    @State private var currentTitle: String = ""
    @State private var isFullScreen: Bool = false
    @State private var activeItemId: String?
    @State private var activePlaybackSessionId: String?
    @State private var errorMessage: String?
    @State private var isDropTargeted = false

    private let launchRequest: PlaybackLaunchRequest?
    private let preferNativeDolbyMode: Bool
    private let onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)?
    private let resolveHeaders: ((String) -> [String: String]?)?
    private let onReleaseSession: ((String) async -> Void)?
    private let onDismiss: (() -> Void)?

    public init(
        launchRequest: PlaybackLaunchRequest? = nil,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)? = nil,
        resolveHeaders: ((String) -> [String: String]?)? = nil,
        onReleaseSession: ((String) async -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.launchRequest = launchRequest
        self._controller = StateObject(wrappedValue: controller ?? PlayerSessionController())
        self.preferNativeDolbyMode = preferNativeDolbyMode
        self.onSaveProgress = onSaveProgress
        self.resolveHeaders = resolveHeaders
        self.onReleaseSession = onReleaseSession
        self.onDismiss = onDismiss
    }

    public init(
        initialURL: URL?,
        startPosition: Double = 0,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)? = nil,
        resolveHeaders: ((String) -> [String: String]?)? = nil,
        onReleaseSession: ((String) async -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            launchRequest: initialURL.map { PlaybackLaunchRequest(url: $0, startPosition: startPosition) },
            controller: controller,
            preferNativeDolbyMode: preferNativeDolbyMode,
            onSaveProgress: onSaveProgress,
            resolveHeaders: resolveHeaders,
            onReleaseSession: onReleaseSession,
            onDismiss: onDismiss
        )
    }

    public var body: some View {
        ZStack {
            VideoPlayerSurfaceView(controller: controller)
                .ignoresSafeArea()

            #if os(macOS)
            BorderlessWindowBridge(
                title: currentTitle,
                showWindowChrome: hudVisibility.isVisible,
                onFullScreenChange: { enteringFullScreen in
                    isFullScreen = enteringFullScreen
                    if enteringFullScreen {
                        hudVisibility.hide()
                    }
                }
            )
            .frame(width: 0, height: 0)

            MacHUD(
                controller: controller,
                visibility: hudVisibility,
                isFullScreen: isFullScreen,
                onToggleFullScreen: {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
            )
            #elseif os(iOS)
            IOSHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                onDismiss: onDismiss
            )
            #elseif os(tvOS)
            TVHUD(controller: controller, title: currentTitle)
            #endif

            if let errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.yellow)
                    Text(errorMessage)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding()
            }
        }
        .background(Color.black)
        #if os(macOS)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            case .ended:
                hudVisibility.hideAfterMouseExit()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let first = providers.first else { return false }
            _ = first.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    let ext = url.pathExtension.lowercased()
                    let subtitleExtensions: Set<String> = ["ass", "ssa", "srt", "vtt", "sub"]
                    if subtitleExtensions.contains(ext), controller.currentMediaURL != nil {
                        controller.loadExternalSubtitle(url: url)
                    } else {
                        persistCurrentProgressIfNeeded()
                        await loadRequest(PlaybackLaunchRequest(url: url))
                    }
                }
            }
            return true
        }
        .focusable()
        .onKeyPress(.space) {
            controller.togglePlayPause()
            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            controller.seekBy(delta: -5, exact: false)
            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            controller.seekBy(delta: 5, exact: false)
            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            return .handled
        }
        #endif
        .onChange(of: controller.state) { _, newState in
            if newState == .paused || newState == .ended {
                persistCurrentProgressIfNeeded()
            } else if case .failed(let message) = newState {
                errorMessage = message
            }
        }
        .task(id: launchRequest?.id) {
            if let launchRequest {
                await loadRequest(launchRequest)
            }
        }
        .task(id: activeItemId) {
            guard activeItemId != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if controller.state.isPlaying {
                    persistCurrentProgressIfNeeded()
                }
            }
        }
        .onDisappear {
            controller.pause()
            persistCurrentProgressIfNeeded()
            controller.stop()
            if let sessionId = activePlaybackSessionId {
                activePlaybackSessionId = nil
                let release = onReleaseSession
                Task {
                    await release?(sessionId)
                }
            }
        }
    }

    @MainActor
    private func loadRequest(_ request: PlaybackLaunchRequest) async {
        if let previousSession = activePlaybackSessionId, previousSession != request.playbackSessionId {
            activePlaybackSessionId = nil
            await onReleaseSession?(previousSession)
        }
        errorMessage = nil
        currentTitle = Self.formattedWindowTitle(for: request)
        activeItemId = request.itemId
        activePlaybackSessionId = request.playbackSessionId
        do {
            let headers = request.playbackSessionId.flatMap { resolveHeaders?($0) }
            let hints: MediaRoutingHints
            if let ext = request.hintsExtension, !ext.isEmpty {
                hints = MediaRoutingHints(
                    containerExtension: ext.lowercased(),
                    deviceSupportsNativeDolbyVision: preferNativeDolbyMode
                )
            } else {
                hints = MediaRoutingHints.inferred(from: request.url, preferNativeDolbyMode: preferNativeDolbyMode)
            }
            try await controller.load(
                url: request.url,
                startPosition: request.startPosition,
                headers: headers,
                hints: hints,
                autoPlay: true
            )
            errorMessage = nil
            if isFullScreen {
                hudVisibility.hide()
            } else {
                hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func persistCurrentProgressIfNeeded() {
        guard let itemId = activeItemId, controller.duration > 0 else { return }
        let selectedAudio = controller.audioTracks.first(where: { $0.isSelected })?.id
        let selectedSub = controller.subtitleTracks.first(where: { $0.isSelected })?.id
        onSaveProgress?(itemId, controller.currentTime, controller.duration, selectedAudio, selectedSub)
    }

    private static func formattedWindowTitle(for request: PlaybackLaunchRequest) -> String {
        let baseTitle = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (request.hintsExtension?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0.lowercased() }
            ?? {
                let pathExt = request.url.pathExtension.lowercased()
                return pathExt.isEmpty ? nil : pathExt
            }()
        if let ext, !baseTitle.lowercased().hasSuffix(".\(ext)") {
            return "\(baseTitle).\(ext)"
        }
        return baseTitle
    }
}
