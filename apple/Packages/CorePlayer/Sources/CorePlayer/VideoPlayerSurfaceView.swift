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
    private var aspectMode: VideoAspectMode = .fit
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

    func resetVideoAspect() {
        guard videoAspect != 0 else { return }
        videoAspect = 0
        needsLayout = true
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        guard mode != aspectMode else { return }
        aspectMode = mode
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
        let baseRatio = videoAspect > 0 ? videoAspect : canvas.width / canvas.height
        let effectiveRatio = aspectMode.forcedAspectRatio.map { CGFloat($0) } ?? baseRatio
        let transform = Self.presentationTransform(
            canvas: canvas,
            viewport: bounds.size,
            aspect: effectiveRatio,
            mode: aspectMode
        )
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        metalLayer.setAffineTransform(transform)
    }

    static func presentationScale(canvas: CGSize, viewport: CGSize, aspect: CGFloat) -> CGFloat {
        // Scale against the visible video rectangle, excluding MPV's letterbox bars.
        min(viewport.width / aspect, viewport.height) / min(canvas.width / aspect, canvas.height)
    }

    static func presentationTransform(
        canvas: CGSize,
        viewport: CGSize,
        aspect: CGFloat,
        mode: VideoAspectMode
    ) -> CGAffineTransform {
        guard canvas.width > 0, canvas.height > 0, viewport.width > 0, viewport.height > 0, aspect > 0 else {
            return .identity
        }
        let contentHeight = min(canvas.width / aspect, canvas.height)
        let contentWidth = contentHeight * aspect
        switch mode {
        case .fill:
            let scale = max(viewport.width / contentWidth, viewport.height / contentHeight)
            return CGAffineTransform(scaleX: scale, y: scale)
        case .stretch:
            return CGAffineTransform(scaleX: viewport.width / canvas.width, y: viewport.height / canvas.height)
        case .fit, .ratio16x9, .ratio235, .ratio4x3:
            let scale = min(viewport.width / contentWidth, viewport.height / contentHeight)
            return CGAffineTransform(scaleX: scale, y: scale)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

public struct MPVMetalSurfaceView: NSViewRepresentable {
    public let backend: MPVBackend
    public let aspectMode: VideoAspectMode

    public init(backend: MPVBackend, aspectMode: VideoAspectMode = .fit) {
        self.backend = backend
        self.aspectMode = aspectMode
    }

    public func makeNSView(context: Context) -> MetalHostNSView {
        let view = MetalHostNSView(frame: .zero)
        view.driver = backend.driver as? DynamicLibMPVDriver
        view.setAspectMode(aspectMode)
        backend.attachMetalLayer(view.metalLayer)
        return view
    }

    public func updateNSView(_ nsView: MetalHostNSView, context: Context) {
        let nextDriver = backend.driver as? DynamicLibMPVDriver
        if nsView.driver !== nextDriver {
            nsView.driver = nextDriver
            backend.attachMetalLayer(nsView.metalLayer)
        }
        nsView.setAspectMode(aspectMode)
        nsView.needsLayout = true
    }
}

public final class AVPlayerLayerHostNSView: NSView {
    public let playerLayer = AVPlayerLayer()
    private var aspectMode: VideoAspectMode = .fit

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        guard mode != aspectMode else { return }
        aspectMode = mode
        needsLayout = true
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        applyAVAspectLayout(layer: playerLayer, bounds: bounds, mode: aspectMode)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

public struct AVPlayerSurfaceView: NSViewRepresentable {
    public let player: AVPlayer
    let backend: AVBackend?
    public let aspectMode: VideoAspectMode

    public init(player: AVPlayer, backend: AVBackend? = nil, aspectMode: VideoAspectMode = .fit) {
        self.player = player
        self.backend = backend
        self.aspectMode = aspectMode
    }

    public func makeNSView(context: Context) -> AVPlayerLayerHostNSView {
        let view = AVPlayerLayerHostNSView(frame: .zero)
        view.playerLayer.player = player
        view.setAspectMode(aspectMode)
        backend?.displayLayer = view.playerLayer
        return view
    }

    public func updateNSView(_ nsView: AVPlayerLayerHostNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
        backend?.displayLayer = nsView.playerLayer
        nsView.setAspectMode(aspectMode)
    }

    public static func dismantleNSView(_ nsView: AVPlayerLayerHostNSView, coordinator: ()) {
        nsView.playerLayer.player = nil
    }
}

#elseif os(iOS) || os(tvOS)
import UIKit

public final class MetalHostUIView: UIView {
    /// 隔离的底层画中画容器：独立持有 `AVSampleBufferDisplayLayer`，
    /// 防止 AVKit 在停止 PiP 重新挂载 `pipDisplayLayer` 时将其插到 `metalLayer` 之上造成全屏黑屏。
    private let pipContainerView: UIView = {
        let v = UIView(frame: .zero)
        v.backgroundColor = .clear
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        return v
    }()
    /// 隔离的顶层全屏 Metal 渲染容器：始终位于 `pipContainerView` 之上。
    private let metalContainerView: UIView = {
        let v = UIView(frame: .zero)
        v.backgroundColor = .black
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        return v
    }()

    public let metalLayer: CAMetalLayer = PlaybackMetalLayer()
    /// 专供 iOS / tvOS 画中画使用的 `AVSampleBufferDisplayLayer`（托管在底层 `pipContainerView` 内），
    /// 置 `isOpaque = true` 匹配 libmpv `bgr0` 零损耗字幕合成格式，并由底层独立容器与顶层 `metalContainerView` 彻底隔离。
    public let pipDisplayLayer: AVSampleBufferDisplayLayer = {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.isOpaque = true
        layer.backgroundColor = UIColor.black.cgColor
        return layer
    }()
    weak var attachedBackend: MPVBackend?
    private var aspect: CGFloat = 0
    private var aspectMode: VideoAspectMode = .fit
    private var canvasScreenSize: CGSize = .zero
    private var canvasScale: CGFloat = 0
    private var isPiPActiveOnLayer = false

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        addSubview(pipContainerView)
        addSubview(metalContainerView)
        pipContainerView.layer.addSublayer(pipDisplayLayer)
        metalContainerView.layer.addSublayer(metalLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 退出画中画切换回 `gpu-next` 前强制恢复 `CAMetalLayer` 的 `drawableSize` 与前台层级：
    /// `revealImmediately == false` 时先将 `metalContainerView.alpha = 0`，让底层 `pipDisplayLayer` 继续无缝显示最后一帧视频，
    /// 待 `gpu-next` 首帧真正上屏后再平滑淡入，彻底消除闪黑与切换卡顿。
    func prepareMetalLayerForForegroundRestore(revealImmediately: Bool = true) {
        isPiPActiveOnLayer = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        bringSubviewToFront(metalContainerView)
        metalContainerView.isHidden = false
        metalLayer.isHidden = false
        metalContainerView.alpha = revealImmediately ? 1.0 : 0.0
        if let screen = window?.screen {
            let size = screen.bounds.size
            let normalizedCanvas = CGSize(width: max(size.width, size.height), height: min(size.width, size.height))
            canvasScreenSize = normalizedCanvas
            canvasScale = screen.scale
            metalLayer.bounds = CGRect(origin: .zero, size: normalizedCanvas)
            metalLayer.contentsScale = screen.scale
            metalLayer.drawableSize = CGSize(
                width: (normalizedCanvas.width * screen.scale).rounded(),
                height: (normalizedCanvas.height * screen.scale).rounded()
            )
        } else if !metalLayer.bounds.isEmpty {
            let scale = max(metalLayer.contentsScale, 1.0)
            metalLayer.drawableSize = CGSize(
                width: (metalLayer.bounds.width * scale).rounded(),
                height: (metalLayer.bounds.height * scale).rounded()
            )
        }
        setNeedsLayout()
    }

    func revealMetalLayerSmoothly() {
        bringSubviewToFront(metalContainerView)
        metalContainerView.isHidden = false
        metalLayer.isHidden = false
        guard metalContainerView.alpha < 0.99 else { return }
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            self.metalContainerView.alpha = 1.0
        }
    }

    func setMetalLayerHiddenForPiP(_ hidden: Bool) {
        isPiPActiveOnLayer = hidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        metalContainerView.isHidden = hidden
        metalLayer.isHidden = hidden
        metalContainerView.alpha = hidden ? 0.0 : 1.0
        if !hidden {
            bringSubviewToFront(metalContainerView)
        }
    }

    func setVideoAspect(_ value: CGFloat) {
        guard value > 0, value.isFinite, aspect != value else { return }
        aspect = value
        setNeedsLayout()
    }

    func resetVideoAspect() {
        guard aspect != 0 else { return }
        aspect = 0
        setNeedsLayout()
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        guard mode != aspectMode else { return }
        aspectMode = mode
        setNeedsLayout()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshDisplayHDRCapability()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        refreshDisplayHDRCapability()
    }

    private func refreshDisplayHDRCapability() {
        guard let driver = attachedBackend?.driver as? DynamicLibMPVDriver else { return }
        #if os(iOS)
        let supportsHDR: Bool
        if let screen = window?.screen {
            supportsHDR = screen.potentialEDRHeadroom > 1.01
        } else {
            supportsHDR = traitCollection.displayGamut == .P3
        }
        driver.updateDisplayHDR(supportsHDR)
        #elseif os(tvOS)
        driver.updateDisplayHDR(traitCollection.displayGamut == .P3)
        #endif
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
        pipContainerView.frame = bounds
        metalContainerView.frame = bounds
        // PiP 活跃期间绝不将 pipDisplayLayer 从 AVKit 托管树强行抢回，避免旋转/布局中断小窗渲染。
        if !isPiPActiveOnLayer {
            if pipDisplayLayer.superlayer !== pipContainerView.layer {
                pipContainerView.layer.addSublayer(pipDisplayLayer)
            }
            pipDisplayLayer.frame = pipContainerView.bounds
        } else if pipDisplayLayer.superlayer == nil {
            pipContainerView.layer.addSublayer(pipDisplayLayer)
            pipDisplayLayer.frame = pipContainerView.bounds
        }
        if metalLayer.superlayer !== metalContainerView.layer {
            metalContainerView.layer.addSublayer(metalLayer)
        }
        if !metalContainerView.isHidden {
            bringSubviewToFront(metalContainerView)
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
        let baseRatio = aspect > 0 ? aspect : canvas.width / canvas.height
        let ratio = aspectMode.forcedAspectRatio.map { CGFloat($0) } ?? baseRatio
        let contentHeight = min(canvas.width / ratio, canvas.height)
        let contentWidth = contentHeight * ratio
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        switch aspectMode {
        case .fill:
            let scale = max(bounds.width / contentWidth, bounds.height / contentHeight)
            metalLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        case .stretch:
            metalLayer.setAffineTransform(
                CGAffineTransform(scaleX: bounds.width / canvas.width, y: bounds.height / canvas.height)
            )
        case .fit, .ratio16x9, .ratio235, .ratio4x3:
            let scale = min(bounds.width / contentWidth, bounds.height / contentHeight)
            metalLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        }
    }
}

public struct MPVMetalSurfaceView: UIViewRepresentable {
    public let backend: MPVBackend
    public let aspectMode: VideoAspectMode

    public init(backend: MPVBackend, aspectMode: VideoAspectMode = .fit) {
        self.backend = backend
        self.aspectMode = aspectMode
    }

    public final class Coordinator {
        weak var attachedBackend: MPVBackend?
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeUIView(context: Context) -> MetalHostUIView {
        let view = MetalHostUIView(frame: .zero)
        view.backgroundColor = .black
        view.setAspectMode(aspectMode)
        view.attachedBackend = backend
        context.coordinator.attachedBackend = backend
        backend.attachMetalLayer(view.metalLayer)
        backend.attachPiPDisplayLayer(view.pipDisplayLayer)
        return view
    }

    public func updateUIView(_ uiView: MetalHostUIView, context: Context) {
        if context.coordinator.attachedBackend !== backend {
            context.coordinator.attachedBackend = backend
            uiView.attachedBackend = backend
            backend.attachMetalLayer(uiView.metalLayer)
            backend.attachPiPDisplayLayer(uiView.pipDisplayLayer)
        }
        uiView.setAspectMode(aspectMode)
    }

    public static func dismantleUIView(_ uiView: MetalHostUIView, coordinator: Coordinator) {
        if uiView.attachedBackend?.pipDisplayLayer === uiView.pipDisplayLayer {
            uiView.attachedBackend?.attachPiPDisplayLayer(nil)
        }
        uiView.attachedBackend?.detachMetalLayer(uiView.metalLayer)
        uiView.attachedBackend = nil
    }
}

public final class AVPlayerLayerHostUIView: UIView {
    public let playerLayer = AVPlayerLayer()
    weak var backend: AVBackend?
    private var aspectMode: VideoAspectMode = .fit

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        playerLayer.backgroundColor = UIColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        guard mode != aspectMode else { return }
        aspectMode = mode
        setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        applyAVAspectLayout(layer: playerLayer, bounds: bounds, mode: aspectMode)
    }
}

public struct AVPlayerSurfaceView: UIViewRepresentable {
    public let player: AVPlayer
    let backend: AVBackend?
    public let aspectMode: VideoAspectMode

    public init(player: AVPlayer, backend: AVBackend? = nil, aspectMode: VideoAspectMode = .fit) {
        self.backend = backend
        self.player = player
        self.aspectMode = aspectMode
    }

    public func makeUIView(context: Context) -> AVPlayerLayerHostUIView {
        let view = AVPlayerLayerHostUIView(frame: .zero)
        view.playerLayer.player = player
        view.setAspectMode(aspectMode)
        view.backend = backend
        backend?.displayLayer = view.playerLayer
        return view
    }

    public func updateUIView(_ uiView: AVPlayerLayerHostUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        uiView.backend = backend
        backend?.displayLayer = uiView.playerLayer
        uiView.setAspectMode(aspectMode)
    }

    public static func dismantleUIView(_ uiView: AVPlayerLayerHostUIView, coordinator: ()) {
        if uiView.backend?.displayLayer === uiView.playerLayer {
            uiView.backend?.displayLayer = nil
        }
        uiView.backend = nil
        uiView.playerLayer.player = nil
    }
}
#endif

private func applyAVAspectLayout(layer: AVPlayerLayer, bounds: CGRect, mode: VideoAspectMode) {
    guard !bounds.isEmpty else {
        layer.frame = bounds
        return
    }
    switch mode {
    case .fit:
        layer.videoGravity = .resizeAspect
        layer.frame = bounds
    case .fill:
        layer.videoGravity = .resizeAspectFill
        layer.frame = bounds
    case .stretch:
        layer.videoGravity = .resize
        layer.frame = bounds
    case .ratio16x9, .ratio235, .ratio4x3:
        let ratio = CGFloat(mode.forcedAspectRatio ?? (16.0 / 9.0))
        let fittedWidth = min(bounds.width, bounds.height * ratio)
        let fittedHeight = fittedWidth / ratio
        layer.videoGravity = .resize
        layer.frame = CGRect(
            x: (bounds.width - fittedWidth) * 0.5,
            y: (bounds.height - fittedHeight) * 0.5,
            width: fittedWidth,
            height: fittedHeight
        )
    }
}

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
                AVPlayerSurfaceView(
                    player: controller.avBackend.avPlayer,
                    backend: controller.avBackend,
                    aspectMode: controller.videoAspectMode
                )
            case .mpv:
                MPVMetalSurfaceView(
                    backend: controller.mpvBackend,
                    aspectMode: controller.videoAspectMode
                )
            }
        }
    }
}
