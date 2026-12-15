import AVFoundation
import QuartzCore
import SwiftUI

#if os(macOS)
import AppKit

public final class MetalHostNSView: NSView {
    public let metalLayer = CAMetalLayer()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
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
        backend.attachMetalLayer(view.metalLayer)
        return view
    }

    public func updateNSView(_ nsView: MetalHostNSView, context: Context) {
        nsView.metalLayer.contentsScale = nsView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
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
    public override class var layerClass: AnyClass { CAMetalLayer.self }
    public var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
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

    public init(player: AVPlayer) {
        self.player = player
    }

    public func makeUIView(context: Context) -> AVPlayerLayerHostUIView {
        let view = AVPlayerLayerHostUIView(frame: .zero)
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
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
                AVPlayerSurfaceView(player: controller.avBackend.avPlayer)
            case .mpv:
                MPVMetalSurfaceView(backend: controller.mpvBackend)
            }
        }
    }
}
