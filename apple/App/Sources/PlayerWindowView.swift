import SharedUI
import CorePlayer
import PlatformHUD
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
import AVFoundation

private struct PlaybackWindowButtons: NSViewRepresentable {
    final class Controls: NSView {
        func install() {
            let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
            let actions: [(NSWindow.ButtonType, Selector)] = [
                (.closeButton, #selector(closeWindow)),
                (.miniaturizeButton, #selector(minimize)),
                (.zoomButton, #selector(fullScreen))
            ]
            for (index, action) in actions.enumerated() {
                guard let button = NSWindow.standardWindowButton(action.0, for: style) else { continue }
                button.target = self
                button.action = action.1
                button.setFrameOrigin(NSPoint(x: index * 20, y: 0))
                addSubview(button)
            }
        }

        @objc private func closeWindow() { window?.performClose(nil) }
        @objc private func minimize() { window?.miniaturize(nil) }
        @objc private func fullScreen() { window?.toggleFullScreen(nil) }
    }

    func makeNSView(context: Context) -> Controls {
        let controls = Controls()
        controls.install()
        return controls
    }

    func updateNSView(_ view: Controls, context: Context) {}
}

@MainActor
final class PlaybackWindowSizing: NSObject, ObservableObject {
    private weak var window: NSWindow?
    private var original: NSRect?
    private var fitting: Task<Void, Never>?
    private var waitingForExit = false
    func attach(_ host: NSWindow) {
        guard window !== host else { return }
        NotificationCenter.default.removeObserver(self)
        window = host
        NotificationCenter.default.addObserver(self, selector: #selector(didExit),
            name: NSWindow.didExitFullScreenNotification, object: host)
    }

    func fit(_ player: PlayerSessionController) {
        fitting?.cancel()
        fitting = Task { [weak self, weak player] in
            for _ in 0..<60 {
                guard !Task.isCancelled, let self, let player else { return }
                let size = player.activeBackendType == .mpv
                    ? player.mpvBackend.driver.queryPresentationSize()
                    : player.avBackend.avPlayer.currentItem?.presentationSize
                if let size, size.width > 0, size.height > 0, let window, let screen = window.screen {
                    guard !window.styleMask.contains(.fullScreen), !window.inLiveResize else { return }
                    let visible = screen.visibleFrame
                    let chrome: CGFloat = 0
                    let scale = min(1 / screen.backingScaleFactor, visible.width / size.width,
                                    (visible.height - chrome) / size.height)
                    let width = max(window.minSize.width, (size.width * scale).rounded())
                    let height = max(window.minSize.height, (size.height * scale).rounded() + chrome)
                    let frame = window.frame
                    if original == nil { original = frame }
                    let x = max(visible.minX, min(frame.midX - width / 2, visible.maxX - width))
                    let y = max(visible.minY, min(frame.maxY - height, visible.maxY - height))
                    animate(window, to: NSRect(x: x, y: y, width: width, height: height))
                    return
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    func restore() {
        fitting?.cancel()
        guard let window, let original else { return }
        if window.styleMask.contains(.fullScreen) {
            waitingForExit = true
            window.toggleFullScreen(nil)
            return
        }
        self.original = nil
        animate(window, to: original)
    }

    @objc private func didExit() {
        guard waitingForExit else { return }
        waitingForExit = false
        restore()
    }

    private func animate(_ window: NSWindow, to frame: NSRect) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.setFrame(frame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(frame, display: true)
            }
        }
    }
}


/// Observe the host window without changing the library's title or window controls.
private struct PlaybackWindowObserver: NSViewRepresentable {
    let sizing: PlaybackWindowSizing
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
            if window.styleMask.contains(.fullScreen) {
                DispatchQueue.main.async { [weak self] in self?.onFullScreenChange(true) }
            }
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
        sizing.attach(window)
        coordinator.attach(to: window)
    }
}
#endif

public struct PlayerWindowView: View {
    #if os(macOS)
    @State private var pointerAtTop = false
    @State private var mouseMonitor: Any?
    @EnvironmentObject private var playbackSize: PlaybackWindowSizing
    #endif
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
    private let resolveExternalSubtitles: ((String) -> [URL])?
    private let onReleaseSession: ((String) async -> Void)?
    private let onDismiss: (() -> Void)?

    public init(
        launchRequest: PlaybackLaunchRequest? = nil,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)? = nil,
        resolveHeaders: ((String) -> [String: String]?)? = nil,
        resolveExternalSubtitles: ((String) -> [URL])? = nil,
        onReleaseSession: ((String) async -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.launchRequest = launchRequest
        self._controller = StateObject(wrappedValue: controller ?? PlayerSessionController())
        self.preferNativeDolbyMode = preferNativeDolbyMode
        self.onSaveProgress = onSaveProgress
        self.resolveHeaders = resolveHeaders
        self.resolveExternalSubtitles = resolveExternalSubtitles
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
        resolveExternalSubtitles: ((String) -> [URL])? = nil,
        onReleaseSession: ((String) async -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            launchRequest: initialURL.map { PlaybackLaunchRequest(url: $0, startPosition: startPosition) },
            controller: controller,
            preferNativeDolbyMode: preferNativeDolbyMode,
            onSaveProgress: onSaveProgress,
            resolveHeaders: resolveHeaders,
            resolveExternalSubtitles: resolveExternalSubtitles,
            onReleaseSession: onReleaseSession,
            onDismiss: onDismiss
        )
    }

    public var body: some View {
        ZStack {
            VideoPlayerSurfaceView(controller: controller)
                #if !os(macOS)
                .ignoresSafeArea()
                #endif

            #if os(macOS)
            PlaybackWindowObserver(
                sizing: playbackSize,
                onFullScreenChange: { enteringFullScreen in
                    isFullScreen = enteringFullScreen
                    hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: enteringFullScreen)
                }
            )
            .frame(width: 0, height: 0)

            MacHUD(
                controller: controller,
                visibility: hudVisibility,
                isFullScreen: isFullScreen,
                onToggleFullScreen: {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                },
                onLoadExternalSubtitle: {
                    openExternalSubtitlePanel()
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
        .overlay(alignment: .topLeading) {
            if hudVisibility.isVisible || pointerAtTop, let onDismiss {
                VStack(alignment: .leading, spacing: 14) {
                    PlaybackWindowButtons()
                        .frame(width: 54, height: 14)
                    Button {
                        controller.pause()
                        onDismiss()
                    } label: {
                        Label("关闭", systemImage: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 32)
                            .background(Color(white: 0.13).opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.leading, 12)
                .padding(.top, 12)
                .transition(.opacity)
            }
        }
        .onAppear {
            guard mouseMonitor == nil else { return }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
                if let window = event.window, window == NSApp.keyWindow {
                    let top = event.locationInWindow.y > window.frame.height - 90
                    if top != pointerAtTop { pointerAtTop = top }
                }
                return event
            }
        }
        .onDisappear {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
        }
        .onExitCommand {
            if isFullScreen { NSApp.keyWindow?.toggleFullScreen(nil) }
            else { onDismiss?() }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active:
                hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            case .ended:
                pointerAtTop = false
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
            #if os(macOS)
            if !Task.isCancelled {
                playbackSize.fit(controller)
            }
            #endif
            let subtitle: URL?
            if let sessionId = request.playbackSessionId {
                subtitle = resolveExternalSubtitles?(sessionId).first
            } else {
                subtitle = await VideoFilenameMetadataParser.localSubtitle(for: request.url)
            }
            guard !Task.isCancelled, controller.currentMediaURL == request.url else { return }
            if let subtitle { controller.loadExternalSubtitle(url: subtitle) }
            errorMessage = nil
            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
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

    #if os(macOS)
    @MainActor
    private func openExternalSubtitlePanel() {
        let panel = NSOpenPanel()
        panel.title = "选择外挂字幕文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "ass"),
            UTType(filenameExtension: "ssa"),
            UTType(filenameExtension: "vtt"),
            UTType(filenameExtension: "sub")
        ].compactMap { $0 }
        if panel.runModal() == .OK, let subURL = panel.url {
            controller.loadExternalSubtitle(url: subURL)
        }
    }
    #endif
}
