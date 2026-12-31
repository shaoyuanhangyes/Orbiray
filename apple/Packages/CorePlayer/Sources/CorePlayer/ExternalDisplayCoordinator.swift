import Combine
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// iOS USB-C / HDMI 外接显示器独立全屏视频输出协调器：
/// - 实时监听外接显示器场景（`.windowExternalDisplayNonInteractive`），
/// - 接入 HDMI / USB-C 显示器或电视时，自动将纯视频渲染层路由到外接大屏，手机/iPad 仅保留触控播控 HUD；
/// - 断开显示器或退出播放器时无缝将渲染表面还原回主屏，零黑屏、零资源泄漏。
@MainActor
public final class ExternalDisplayCoordinator: ObservableObject {
    public static let shared = ExternalDisplayCoordinator()

    public static let enabledKey = "Orbiray.ios.externalDisplayOutput"

    @Published public private(set) var isExternalDisplayConnected: Bool = false
    @Published public private(set) var externalDisplayResolution: String = ""
    @Published public private(set) var isPresentingOnExternalDisplay: Bool = false
    @Published public var isEnabled: Bool = {
        if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: enabledKey)
    }() {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            syncActivePresentation()
        }
    }

    private weak var activeController: PlayerSessionController?
    private var pipStateCancellable: AnyCancellable?
    #if os(iOS)
    private var externalWindow: UIWindow?
    private nonisolated(unsafe) var sceneConnectObserver: NSObjectProtocol?
    private nonisolated(unsafe) var sceneDisconnectObserver: NSObjectProtocol?
    #endif

    private init() {
        refreshConnectedExternalDisplays()
        installObservers()
    }

    deinit {
        #if os(iOS)
        if let obs = sceneConnectObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = sceneDisconnectObserver { NotificationCenter.default.removeObserver(obs) }
        #endif
    }

    public func attach(controller: PlayerSessionController) {
        activeController = controller
        pipStateCancellable = controller.$isPictureInPictureActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncActivePresentation()
            }
        refreshConnectedExternalDisplays()
        syncActivePresentation()
    }

    public func detach(controller: PlayerSessionController) {
        guard activeController === controller || activeController == nil else { return }
        pipStateCancellable = nil
        activeController = nil
        tearDownExternalWindow()
    }

    private func installObservers() {
        #if os(iOS)
        let nc = NotificationCenter.default
        sceneConnectObserver = nc.addObserver(
            forName: UIScene.willConnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshConnectedExternalDisplays()
                self?.syncActivePresentation()
            }
        }
        sceneDisconnectObserver = nc.addObserver(
            forName: UIScene.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshConnectedExternalDisplays()
                self?.syncActivePresentation()
            }
        }
        #endif
    }

    #if os(iOS)
    private var externalWindowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowExternalDisplayNonInteractive }
    }
    #endif

    public func refreshConnectedExternalDisplays() {
        #if os(iOS)
        if let extScene = externalWindowScene {
            isExternalDisplayConnected = true
            let bounds = extScene.coordinateSpace.bounds.size
            let scale = extScene.screen.scale
            let pxW = Int((bounds.width * scale).rounded())
            let pxH = Int((bounds.height * scale).rounded())
            externalDisplayResolution = "\(pxW)×\(pxH)"
        } else {
            isExternalDisplayConnected = false
            externalDisplayResolution = ""
        }
        #else
        isExternalDisplayConnected = false
        externalDisplayResolution = ""
        #endif
    }

    private func syncActivePresentation() {
        #if os(iOS)
        guard isEnabled,
              let controller = activeController,
              !controller.isPictureInPictureActive,
              let extScene = externalWindowScene else {
            tearDownExternalWindow()
            return
        }
        if externalWindow?.windowScene === extScene {
            isPresentingOnExternalDisplay = true
            return
        }
        tearDownExternalWindow()
        let window = UIWindow(windowScene: extScene)
        window.backgroundColor = .black
        let root = UIHostingController(rootView: VideoPlayerSurfaceView(controller: controller).ignoresSafeArea())
        root.view.backgroundColor = .black
        window.rootViewController = root
        window.isHidden = false
        self.externalWindow = window
        self.isPresentingOnExternalDisplay = true
        #else
        isPresentingOnExternalDisplay = false
        #endif
    }

    private func tearDownExternalWindow() {
        #if os(iOS)
        externalWindow?.isHidden = true
        externalWindow?.rootViewController = nil
        externalWindow = nil
        #endif
        isPresentingOnExternalDisplay = false
    }
}
