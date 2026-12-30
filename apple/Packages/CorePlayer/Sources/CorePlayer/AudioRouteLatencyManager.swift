import Combine
import Foundation
#if os(iOS) || os(tvOS)
import AVFAudio
#elseif os(macOS)
import CoreAudio
#endif

/// 跨平台多声道 LPCM 输出布局（macOS / iOS / tvOS 统一支持 5.1 / 7.1）。
public enum AudioOutputChannelLayout: String, CaseIterable, Identifiable, Sendable, Codable {
    case auto
    case stereo
    case surround51 = "5.1"
    case surround71 = "7.1"

    public static let storageKey = "Orbiray.audio.channelLayout"

    public var id: String { rawValue }

    public var mpvValue: String { rawValue }

    public var preferredChannelCount: Int? {
        switch self {
        case .auto: return nil
        case .stereo: return 2
        case .surround51: return 6
        case .surround71: return 8
        }
    }

    public var displayName: String {
        switch self {
        case .auto: return uiText("自动", "Auto")
        case .stereo: return uiText("立体声 (2.0)", "Stereo (2.0)")
        case .surround51: return "5.1 LPCM"
        case .surround71: return "7.1 LPCM"
        }
    }

    public static var saved: AudioOutputChannelLayout {
        get {
            guard let raw = UserDefaults.standard.string(forKey: storageKey),
                  let parsed = AudioOutputChannelLayout(rawValue: raw) else {
                return .auto
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
        }
    }
}

/// 蓝牙耳机 A/V 延迟自动补偿配置（持久化，仅在检测到蓝牙音频路由时自动叠加）。
public enum BluetoothAudioDelaySettings {
    public static let offsetKey = "Orbiray.audio.bluetoothDelayOffset"

    public static var offsetSeconds: Double {
        get {
            let val = UserDefaults.standard.double(forKey: offsetKey)
            return val.isFinite ? min(max(val, -0.5), 0.5) : 0.0
        }
        set {
            let clamped = newValue.isFinite ? min(max(newValue, -0.5), 0.5) : 0.0
            UserDefaults.standard.set(clamped, forKey: offsetKey)
        }
    }

    public static func effectiveAudioDelay(baseDelay: Double, isBluetoothActive: Bool, bluetoothOffset: Double) -> Double {
        let safeBase = baseDelay.isFinite ? baseDelay : 0
        guard isBluetoothActive else { return safeBase }
        let safeBT = bluetoothOffset.isFinite ? min(max(bluetoothOffset, -0.5), 0.5) : 0
        return safeBase + safeBT
    }
}

/// 实时音频输出路由监听器：
/// - iOS / tvOS：监听 `AVAudioSession.routeChangeNotification`，识别蓝牙 A2DP/HFP/LE Audio、AirPlay 路由及多声道能力；
/// - macOS：通过 CoreAudio 检测当前默认输出设备的传输类型（蓝牙 / AirPlay / HDMI / 内置扬声器）。
@MainActor
public final class AudioRouteLatencyManager: ObservableObject {
    public static let shared = AudioRouteLatencyManager()

    @Published public private(set) var isBluetoothOutputActive: Bool = false
    @Published public private(set) var isAirPlayOutputActive: Bool = false
    @Published public private(set) var currentOutputName: String = ""
    @Published public private(set) var maxOutputChannels: Int = 2
    @Published public var bluetoothDelayOffset: Double = BluetoothAudioDelaySettings.offsetSeconds {
        didSet {
            let clamped = bluetoothDelayOffset.isFinite ? min(max(bluetoothDelayOffset, -0.5), 0.5) : 0.0
            if abs(clamped - bluetoothDelayOffset) > 0.0001 {
                bluetoothDelayOffset = clamped
                return
            }
            BluetoothAudioDelaySettings.offsetSeconds = clamped
            onRouteOrOffsetChanged?(activeBluetoothDelayOffset)
        }
    }

    public var activeBluetoothDelayOffset: Double {
        isBluetoothOutputActive ? bluetoothDelayOffset : 0.0
    }

    public var onRouteOrOffsetChanged: ((Double) -> Void)?

    #if os(iOS) || os(tvOS)
    private nonisolated(unsafe) var routeObserver: NSObjectProtocol?
    #endif

    private init() {
        refreshCurrentRoute()
        installObservers()
    }

    deinit {
        #if os(iOS) || os(tvOS)
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
        #endif
    }

    private func installObservers() {
        #if os(iOS) || os(tvOS)
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCurrentRoute()
            }
        }
        #elseif os(macOS)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshCurrentRoute()
            }
        }
        #endif
    }

    public func refreshCurrentRoute() {
        let prevEffective = activeBluetoothDelayOffset
        #if os(iOS) || os(tvOS)
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        isBluetoothOutputActive = outputs.contains { out in
            out.portType == .bluetoothA2DP || out.portType == .bluetoothHFP || out.portType == .bluetoothLE
        }
        isAirPlayOutputActive = outputs.contains { $0.portType == .airPlay }
        currentOutputName = outputs.first?.portName ?? ""
        maxOutputChannels = max(2, session.maximumOutputNumberOfChannels)
        #elseif os(macOS)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
           deviceID != kAudioObjectUnknown {
            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            var tAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(deviceID, &tAddr, 0, nil, &tSize, &transport) == noErr {
                isBluetoothOutputActive = (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
                isAirPlayOutputActive = (transport == kAudioDeviceTransportTypeAirPlay)
            } else {
                isBluetoothOutputActive = false
                isAirPlayOutputActive = false
            }
            var cfName: Unmanaged<CFString>?
            var nSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(deviceID, &nAddr, 0, nil, &nSize, &cfName) == noErr,
               let name = cfName?.takeRetainedValue() as String? {
                currentOutputName = name
            }
        }
        #endif
        if abs(activeBluetoothDelayOffset - prevEffective) > 0.0001 {
            onRouteOrOffsetChanged?(activeBluetoothDelayOffset)
        }
    }
}
