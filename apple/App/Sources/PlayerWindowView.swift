import CorePlayer
import PlatformHUD
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit

/// macOS 无边框透明标题栏桥接（对标 IINA 轻模式悬浮播放窗）。
private struct BorderlessWindowBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.isMovableByWindowBackground = true
                window.backgroundColor = .black
                // 禁止独立播放窗被 macOS Saved Application State 持久化或冷启动恢复
                window.isRestorable = false
                window.restorationClass = nil
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window, window.isRestorable {
            window.isRestorable = false
            window.restorationClass = nil
        }
    }
}
#endif

public struct PlayerWindowView: View {
    @StateObject private var controller: PlayerSessionController
    @StateObject private var hudVisibility = HUDVisibilityController(autoHideDelay: 3.0)
    @State private var currentTitle: String = ""
    @State private var activeItemId: String?
    @State private var errorMessage: String?
    @State private var isDropTargeted = false

    private let launchRequest: PlaybackLaunchRequest?
    private let preferNativeDolbyMode: Bool
    private let onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)?
    private let onDismiss: (() -> Void)?

    public init(
        launchRequest: PlaybackLaunchRequest? = nil,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.launchRequest = launchRequest
        self._controller = StateObject(wrappedValue: controller ?? PlayerSessionController())
        self.preferNativeDolbyMode = preferNativeDolbyMode
        self.onSaveProgress = onSaveProgress
        self.onDismiss = onDismiss
    }

    public init(
        initialURL: URL?,
        startPosition: Double = 0,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        onSaveProgress: ((String, Double, Double, Int?, Int?) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            launchRequest: initialURL.map { PlaybackLaunchRequest(url: $0, startPosition: startPosition) },
            controller: controller,
            preferNativeDolbyMode: preferNativeDolbyMode,
            onSaveProgress: onSaveProgress,
            onDismiss: onDismiss
        )
    }

    public var body: some View {
        ZStack {
            VideoPlayerSurfaceView(controller: controller)
                .ignoresSafeArea()

            #if os(macOS)
            BorderlessWindowBridge()
                .frame(width: 0, height: 0)

            MacHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                onOpenFile: openLocalVideoPanel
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
                hudVisibility.reveal(isPlaying: controller.state.isPlaying)
            case .ended:
                hudVisibility.scheduleAutoHide(isPlaying: controller.state.isPlaying)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let first = providers.first else { return false }
            _ = first.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    persistCurrentProgressIfNeeded()
                    await loadRequest(PlaybackLaunchRequest(url: url))
                }
            }
            return true
        }
        .focusable()
        .onKeyPress(.space) {
            controller.togglePlayPause()
            hudVisibility.reveal(isPlaying: controller.state.isPlaying)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            controller.seekBy(delta: -5, exact: false)
            hudVisibility.reveal(isPlaying: controller.state.isPlaying)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            controller.seekBy(delta: 5, exact: false)
            hudVisibility.reveal(isPlaying: controller.state.isPlaying)
            return .handled
        }
        #endif
        .onChange(of: controller.state) { _, newState in
            if newState == .paused || newState == .ended {
                persistCurrentProgressIfNeeded()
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
        }
    }

    @MainActor
    private func loadRequest(_ request: PlaybackLaunchRequest) async {
        errorMessage = nil
        currentTitle = request.title
        activeItemId = request.itemId
        do {
            let hints = MediaRoutingHints.inferred(from: request.url, preferNativeDolbyMode: preferNativeDolbyMode)
            try await controller.load(
                url: request.url,
                startPosition: request.startPosition,
                hints: hints,
                autoPlay: true
            )
            hudVisibility.reveal(isPlaying: controller.state.isPlaying)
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

    #if os(macOS)
    @MainActor
    private func openLocalVideoPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .audiovisualContent]
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                persistCurrentProgressIfNeeded()
                await loadRequest(PlaybackLaunchRequest(url: url))
            }
        }
    }
    #endif
}
