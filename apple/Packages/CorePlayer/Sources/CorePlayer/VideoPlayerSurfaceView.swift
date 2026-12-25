import AVFoundation
import QuartzCore
import SwiftUI

#if os(macOS)
import AppKit

public final class MetalHostNSView: NSView {
    public let metalLayer: CAMetalLayer = PlaybackMetalLayer()

    func restoreDrawableSize() {
        let size = metalLayer.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = metalLayer.contentsScale
        let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        if metalLayer.drawableSize != pixels { metalLayer.drawableSize = pixels }
    }

    private var videoAspect: CGFloat = 0
    weak var driver: DynamicLibMPVDriver?

    private var lastScreen: NSScreen?
    @objc private func restoreRefresh() {
        if driver?.matchingRefresh == true { driver?.matchRefresh(false) }
    }

    @objc private func refreshDisplay() {
        guard let screen = window?.screen else { return }
        if lastScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber !=
            screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            lastScreen = screen
            if driver?.matchingRefresh == true { driver?.matchRefresh(true) }
        }
        driver?.updateDisplayHDR(screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1)
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(metalLayer)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.removeObserver(self, name: NSApplication.willTerminateNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(restoreRefresh), name: NSApplication.willTerminateNotification, object: nil)
            center.addObserver(self, selector: #selector(refreshDisplay), name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(refreshDisplay), name: NSApplication.didChangeScreenParametersNotification, object: nil)
            refreshDisplay()
        }
        needsLayout = true
    }

    func setVideoAspect(_ aspect: CGFloat) {
        guard aspect.isFinite, aspect > 0, aspect != videoAspect else { return }
        videoAspect = aspect
        needsLayout = true
    }

    public override func layout() {
        super.layout()
        guard !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // MPVKit's MoltenVK context reads drawableSize only on VO reconfiguration.
        // Keep its canvas stable and scale the entire composition, including subtitles.
        if metalLayer.bounds.isEmpty {
            guard let screen = window?.screen ?? NSScreen.main else { return }
            let size = screen.frame.size
            let scale = min(screen.backingScaleFactor, 3840 / max(size.width, size.height))
            metalLayer.bounds = CGRect(origin: .zero, size: size)
            metalLayer.contentsScale = scale
            restoreDrawableSize()
        }
        let canvas = metalLayer.bounds.size
        let ratio = videoAspect > 0 ? videoAspect : canvas.width / canvas.height
        let fitted = Self.presentationScale(canvas: canvas, viewport: bounds.size, aspect: ratio)
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        metalLayer.setAffineTransform(CGAffineTransform(scaleX: fitted, y: fitted))
    }

    static func presentationScale(canvas: CGSize, viewport: CGSize, aspect: CGFloat) -> CGFloat {
        // Scale against the visible video rectangle, excluding MPV's letterbox bars.
        min(viewport.width / aspect, viewport.height) / min(canvas.width / aspect, canvas.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

public struct MPVMetalSurfaceView: NSViewRepresentable {
    public let backend: MPVBackend

    public init(backend: MPVBackend) {
        self.backend = backend
    }

    public func makeNSView(context: Context) -> MetalHostNSView {
        let view = MetalHostNSView(frame: .zero)
        view.driver = backend.driver as? DynamicLibMPVDriver
        backend.attachMetalLayer(view.metalLayer)
        return view
    }

    public func updateNSView(_ nsView: MetalHostNSView, context: Context) {
        nsView.needsLayout = true
    }
}

public final class AVPlayerLayerHostNSView: NSView {
    public let playerLayer = AVPlayerLayer()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = playerLayer
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

public struct AVPlayerSurfaceView: NSViewRepresentable {
    public let player: AVPlayer

    public init(player: AVPlayer) {
        self.player = player
    }

    public func makeNSView(context: Context) -> AVPlayerLayerHostNSView {
        let view = AVPlayerLayerHostNSView(frame: .zero)
        view.playerLayer.player = player
        return view
    }

    public func updateNSView(_ nsView: AVPlayerLayerHostNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

#elseif os(iOS) || os(tvOS)
import UIKit

public final class MetalHostUIView: UIView {
    public let metalLayer: CAMetalLayer = PlaybackMetalLayer()
    private var aspect: CGFloat = 0
    private var canvasScreenSize: CGSize = .zero
    private var canvasScale: CGFloat = 0

    func setVideoAspect(_ value: CGFloat) {
        guard value > 0, value.isFinite, aspect != value else { return }
        aspect = value
        setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard let screen = window?.screen, !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // 同屏 90° 旋转保持 MoltenVK swapchain 稳定；折叠屏外屏↔内屏切换物理分辨率变化时自动重建画布与像素密度。
        let size = screen.bounds.size
        let normalizedCanvas = CGSize(width: max(size.width, size.height), height: min(size.width, size.height))
        let screenChanged = abs(canvasScreenSize.width - normalizedCanvas.width) > 1
            || abs(canvasScreenSize.height - normalizedCanvas.height) > 1
            || abs(canvasScale - screen.scale) > 0.01
        if metalLayer.superlayer == nil {
            clipsToBounds = true
            layer.addSublayer(metalLayer)
        }
        if screenChanged || metalLayer.bounds.isEmpty {
            canvasScreenSize = normalizedCanvas
            canvasScale = screen.scale
            metalLayer.bounds = CGRect(origin: .zero, size: normalizedCanvas)
            metalLayer.contentsScale = screen.scale
            metalLayer.drawableSize = CGSize(
                width: (normalizedCanvas.width * screen.scale).rounded(),
                height: (normalizedCanvas.height * screen.scale).rounded()
            )
        }
        let canvas = metalLayer.bounds.size
        guard canvas.width > 0, canvas.height > 0 else { return }
        let ratio = aspect > 0 ? aspect : canvas.width / canvas.height
        let scale = min(bounds.width / ratio, bounds.height) / min(canvas.width / ratio, canvas.height)
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        metalLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
    }
}

public struct MPVMetalSurfaceView: UIViewRepresentable {
    public let backend: MPVBackend

    public init(backend: MPVBackend) {
        self.backend = backend
    }

    public func makeUIView(context: Context) -> MetalHostUIView {
        let view = MetalHostUIView(frame: .zero)
        view.backgroundColor = .black
        backend.attachMetalLayer(view.metalLayer)
        return view
    }

    public func updateUIView(_ uiView: MetalHostUIView, context: Context) {}
}

public final class AVPlayerLayerHostUIView: UIView {
    public override class var layerClass: AnyClass { AVPlayerLayer.self }
    public var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

public struct AVPlayerSurfaceView: UIViewRepresentable {
    public let player: AVPlayer

    let backend: AVBackend?
    public init(player: AVPlayer, backend: AVBackend? = nil) {
        self.backend = backend
        self.player = player
    }

    public func makeUIView(context: Context) -> AVPlayerLayerHostUIView {
        let view = AVPlayerLayerHostUIView(frame: .zero)
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        backend?.displayLayer = view.playerLayer
        return view
    }

    public func updateUIView(_ uiView: AVPlayerLayerHostUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}
#endif

/// 统一视频渲染表面：按活跃内核自动切换 `AVPlayerLayer` 或 `CAMetalLayer`（`MPVBackend`）。
public struct VideoPlayerSurfaceView: View {
    @ObservedObject public var controller: PlayerSessionController

    public init(controller: PlayerSessionController) {
        self.controller = controller
    }

    public var body: some View {
        ZStack {
            Color.black
            switch controller.activeBackendType {
            case .avPlayer:
                #if os(macOS)
                AVPlayerSurfaceView(player: controller.avBackend.avPlayer)
                #else
                AVPlayerSurfaceView(player: controller.avBackend.avPlayer, backend: controller.avBackend)
                #endif
            case .mpv:
                MPVMetalSurfaceView(backend: controller.mpvBackend)
            }
        }
    }
}
