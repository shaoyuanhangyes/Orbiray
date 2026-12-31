#if !os(tvOS)
import AVKit
import CorePlayer
import SwiftUI

/// 跨平台投屏与外接显示面板（iOS / macOS）：
/// - AirPlay 2（同时支持 AVPlayer 与 MPV：MPV 模式下支持音频直投，并提供一键切换原生 CMAF 封装流解锁 AirPlay 2 视频投屏）
/// - DLNA / UPnP 局域网电视与盒子自动发现、投屏与遥控
/// - iOS USB-C / HDMI 外接显示器独立全屏视频路由开关
public struct CastAndAirPlaySheet: View {
    @ObservedObject public var controller: PlayerSessionController
    public let title: String
    public let onClose: () -> Void

    @ObservedObject private var dlna = DLNACastManager.shared
    @ObservedObject private var externalDisplay = ExternalDisplayCoordinator.shared
    @ObservedObject private var audioRoute = AudioRouteLatencyManager.shared
    @State private var isSwitchingAirPlay = false
    @State private var airPlayFeedback: String?

    public init(controller: PlayerSessionController, title: String, onClose: @escaping () -> Void) {
        self.controller = controller
        self.title = title
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(uiText("AirPlay 2 隔空播放", "AirPlay 2")) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(uiText("选择 AirPlay 接收设备", "Select AirPlay Receiver"))
                            Text(
                                audioRoute.isAirPlayOutputActive
                                    ? uiText("已连接：\(audioRoute.currentOutputName)", "Connected: \(audioRoute.currentOutputName)")
                                    : uiText("支持 HomePod、Apple TV 与支持 AirPlay 2 的智能电视", "Supports HomePod, Apple TV & AirPlay 2 TVs")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        UniversalAirPlayPicker(
                            player: controller.activeBackendType == .avPlayer
                                ? (controller.avBackend.displayLayer?.player ?? controller.avBackend.avPlayer)
                                : nil
                        )
                        .frame(width: 36, height: 36)
                    }

                    if controller.activeBackendType == .mpv {
                        Button {
                            guard !isSwitchingAirPlay else { return }
                            isSwitchingAirPlay = true
                            airPlayFeedback = nil
                            Task {
                                let ok = await controller.switchToNativeAirPlayRemuxIfPossible()
                                isSwitchingAirPlay = false
                                airPlayFeedback = ok
                                    ? uiText("已切换至原生封装流，现在可点击上方 AirPlay 图标投射视频画面。", "Switched to native AirPlay video stream. Tap the AirPlay icon above to cast video.")
                                    : uiText("当前编码（如 DTS/TrueHD/VVC）暂不支持原生 AirPlay 视频流，可继续使用下方 DLNA 投屏或 AirPlay 音频。", "Current codecs are incompatible with native AirPlay video; use DLNA below or AirPlay audio.")
                            }
                        } label: {
                            HStack {
                                if isSwitchingAirPlay {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "airplayvideo")
                                }
                                Text(uiText("启用 AirPlay 2 视频投屏（切换原生封装流）", "Enable AirPlay 2 Video (Native Remux)"))
                            }
                        }
                        .disabled(isSwitchingAirPlay || controller.currentMediaURL == nil)
                    }

                    if let airPlayFeedback {
                        Text(airPlayFeedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                #if os(iOS)
                Section(uiText("USB-C / HDMI 外接显示器", "USB-C / HDMI External Display")) {
                    HStack {
                        Text(uiText("外接屏状态", "External Display"))
                        Spacer()
                        Text(
                            externalDisplay.isExternalDisplayConnected
                                ? uiText("已连接（\(externalDisplay.externalDisplayResolution)）", "Connected (\(externalDisplay.externalDisplayResolution))")
                                : uiText("未连接", "Not Connected")
                        )
                        .font(.caption)
                        .foregroundStyle(externalDisplay.isExternalDisplayConnected ? .green : .secondary)
                    }
                    Toggle(uiText("外接显示器独立全屏输出视频", "Dedicated Full-Screen Video on External Display"), isOn: $externalDisplay.isEnabled)
                }
                #endif

                Section {
                    HStack {
                        Text(dlna.statusMessage ?? uiText("点击扫描搜索同一 Wi-Fi 下的 DLNA 电视", "Scan for DLNA TVs on the same Wi-Fi"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(dlna.isScanning ? uiText("扫描中…", "Scanning…") : uiText("重新扫描", "Scan")) {
                            dlna.startDiscovery()
                        }
                        .disabled(dlna.isScanning)
                    }

                    if let err = dlna.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    ForEach(dlna.devices) { device in
                        let isActive = dlna.activeDevice?.id == device.id
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                if !device.manufacturer.isEmpty {
                                    Text(device.manufacturer)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if isActive {
                                Button(uiText("停止投屏", "Stop"), role: .destructive) {
                                    Task { await dlna.stopCasting() }
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button(uiText("投屏", "Cast")) {
                                    guard let url = controller.currentMediaURL else { return }
                                    let pos = controller.currentTime
                                    Task {
                                        if await dlna.cast(url: url, title: title, to: device, startPosition: pos) {
                                            controller.pause()
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(controller.currentMediaURL == nil)
                            }
                        }
                    }

                    if dlna.activeDevice != nil {
                        HStack(spacing: 14) {
                            Button { Task { await dlna.seekBy(delta: -15) } } label: {
                                Label("-15s", systemImage: "gobackward.15")
                            }
                            Button { Task { await dlna.play() } } label: {
                                Label(uiText("播放", "Play"), systemImage: "play.fill")
                            }
                            Button { Task { await dlna.pause() } } label: {
                                Label(uiText("暂停", "Pause"), systemImage: "pause.fill")
                            }
                            Button { Task { await dlna.seekBy(delta: 15) } } label: {
                                Label("+15s", systemImage: "goforward.15")
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                } header: {
                    Text(uiText("DLNA / UPnP 局域网投屏", "DLNA / UPnP Casting"))
                } footer: {
                    Text(uiText("注：Google Cast (Chromecast) 依赖闭源私有 SDK，暂未集成；主流安卓电视、索尼/三星/LG/小米电视及投影仪均可直接通过上方 DLNA 或 AirPlay 2 投屏。", "Note: Google Cast requires Google's proprietary binary SDK and is not bundled; most smart TVs support DLNA/UPnP or AirPlay 2 above."))
                        .font(.caption)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(uiText("投屏与外接显示", "Cast & Display"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(uiText("完成", "Done"), action: onClose)
                }
            }
        }
        .onAppear {
            externalDisplay.refreshConnectedExternalDisplays()
            if dlna.devices.isEmpty && !dlna.isScanning {
                dlna.startDiscovery()
            }
        }
        .onDisappear {
            dlna.stopDiscovery()
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }
}

#if os(iOS)
private struct UniversalAirPlayPicker: UIViewRepresentable {
    let player: AVPlayer?
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .label
        picker.activeTintColor = .systemOrange
        picker.prioritizesVideoDevices = true
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#elseif os(macOS)
private struct UniversalAirPlayPicker: NSViewRepresentable {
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
#endif
