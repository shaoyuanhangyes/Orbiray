import Foundation

public struct PlaybackTuning: Equatable, Sendable {
    public var mapping = "auto"
    public var peak = 0
    public var scaler = "lanczos"
    public var sharpen = 0.0
    public var denoise = false
    public var deband = false
    public var normalize = false
    public var compression = false
    public var bass = 0
    public var mid = 0
    public var treble = 0
    public var subtitleSize = 100
    public var subtitleColor = "#FFFFFF"
    public var border = 3
    public var overrideASS = false
    public var secondary = -1
    public init() {}

    public var audioGraph: String {
        var filters = [String]()
        if normalize { filters.append("dynaudnorm=f=150:g=5") }
        if compression { filters.append("acompressor=threshold=0.125:ratio=3:attack=15:release=200:makeup=1.5") }
        for (frequency, gain) in [(120,bass), (1000,mid), (8000,treble)] where gain != 0 {
            filters.append("equalizer=f=\(frequency):width_type=o:width=1:g=\(gain)")
        }
        guard !filters.isEmpty else { return "" }
        filters.append("alimiter=limit=0.96:level=false:latency=true")
        return "lavfi=[" + filters.joined(separator: ",") + "]"
    }

    var properties: [(String, String)] {
        [("tone-mapping", mapping), ("target-peak", peak == 0 ? "auto" : String(peak)),
         ("scale", scaler), ("sharpen", String(sharpen)), ("deband", deband ? "yes" : "no"),
         ("vf", denoise ? "lavfi=[atadenoise=s=5]" : ""), ("af", audioGraph),
         ("sub-ass-override", overrideASS ? "force" : "no"),
         ("sub-scale", String(Double(subtitleSize)/100)), ("sub-color", subtitleColor),
         ("sub-border-size", String(border)), ("secondary-sid", secondary < 0 ? "no" : String(secondary))]
    }
}

enum RefreshPolicy {
    static func best(fps: Double, current: Double, choices: [Double]) -> Double? {
        guard fps.isFinite, (20...240).contains(fps), current > 0 else { return nil }
        func error(_ hz: Double) -> Double {
            let multiple = max(1, (hz / fps).rounded())
            return abs(hz / multiple - fps) / fps
        }
        let valid = choices.filter { $0 >= 48 && error($0) < 0.0015 }
        guard let best = valid.min(by: {
            abs(error($0) - error($1)) < 0.000001 ? $0 > $1 : error($0) < error($1)
        }), error(best) + 0.0001 < error(current) else { return nil }
        return best
    }
}

#if os(macOS)
import AppKit

final class PlaybackDisplay {
    private var saved: (id: CGDirectDisplayID, mode: CGDisplayMode, applied: Int32)?
    deinit { restore() }

    func restore() {
        guard let saved else { return }
        self.saved = nil
        if CGDisplayCopyDisplayMode(saved.id)?.ioDisplayModeID == saved.applied {
            CGDisplaySetDisplayMode(saved.id, saved.mode, nil)
        }
    }

    @MainActor func match(_ screen: NSScreen?, fps: Double) -> String {
        guard let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              let mode = CGDisplayCopyDisplayMode(id),
              let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode],
              mode.refreshRate > 0, fps > 0 else { return "未找到可切换的固定刷新率" }
        let options = modes.filter {
            $0.width == mode.width && $0.height == mode.height &&
            $0.pixelWidth == mode.pixelWidth && $0.pixelHeight == mode.pixelHeight &&
            $0.isUsableForDesktopGUI()
        }
        guard let hz = RefreshPolicy.best(fps: fps, current: mode.refreshRate, choices: options.map(\.refreshRate)),
              let next = options.first(where: { $0.refreshRate == hz }) else {
            return String(format: "保持 %.2f Hz", mode.refreshRate)
        }
        guard CGDisplaySetDisplayMode(id, next, nil) == .success else { return "系统拒绝切换，保持原模式" }
        saved = (id, mode, next.ioDisplayModeID)
        return String(format: "已匹配 %.2f Hz", hz)
    }
}
#endif

#if os(macOS)
import CoreAudio

/// Read advertised physical stream formats without opening a device or changing its mode.
public enum DigitalOutput {
    private static func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ initial: T, output: Bool = false) -> [T] {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &bytes) == noErr, bytes > 0,
              Int(bytes) % MemoryLayout<T>.stride == 0 else { return [] }
        var values = Array(repeating: initial, count: Int(bytes) / MemoryLayout<T>.stride)
        let status = values.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, $0.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(bytes) / MemoryLayout<T>.stride)) : []
    }

    public static func assessment(device: String) -> String { capabilities(device: device).text }
    public static func capabilities(device: String) -> (text: String, ac3: Bool) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let id: AudioObjectID?
        if device == "auto" {
            id = read(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)).first
        } else {
            let uid = String(device.dropFirst("coreaudio/".count))
            id = read(system, kAudioHardwarePropertyDevices, AudioObjectID(0)).first { candidate in
                var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                var ref: Unmanaged<CFString>?
                var size = UInt32(MemoryLayout.size(ofValue: ref))
                guard AudioObjectGetPropertyData(candidate, &address, 0, nil, &size, &ref) == noErr,
                      let ref else { return false }
                return ref.takeRetainedValue() as String == uid
            }
        }
        guard let id else { return ("无法确定设备的直通能力", false) }
        let formats = read(id, kAudioDevicePropertyStreams, AudioStreamID(0), output: true).flatMap {
            read($0, kAudioStreamPropertyAvailablePhysicalFormats, AudioStreamRangedDescription())
        }.map { $0.mFormat }
        guard !formats.isEmpty else { return ("设备未提供物理格式信息", false) }
        let channels = formats.filter { $0.mFormatID == kAudioFormatLinearPCM }.map(\.mChannelsPerFrame).max() ?? 0
        let ac3 = formats.contains { [kAudioFormatAC3, kAudioFormat60958AC3].contains($0.mFormatID) }
        let pcm = channels > 0 ? "单流 PCM 最多 \(channels) 声道" : "PCM 未知"
        let transport = read(id, kAudioDevicePropertyTransportType, UInt32(0)).first
        let name = transport == kAudioDeviceTransportTypeHDMI ? "HDMI · " : ""
        return (name + pcm + (ac3 ? " · 支持 AC-3" : " · 未声明 AC-3 直通"), ac3)
    }
}
#endif

#if os(macOS)
import IOKit

enum GPUActivity {
    static func read() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, nil, 0)?
            .takeRetainedValue() as? [String: Any],
              let percent = stats["Device Utilization %"] as? Int, (0...100).contains(percent) else { return nil }
        return percent
    }
}
#endif

struct FilterPressure {
    private var busy = 0
    mutating func reduce(_ current: PlaybackTuning, utilization: Int?, drops: Int) -> PlaybackTuning? {
        busy = (utilization ?? 0) >= 92 || drops >= 5 ? busy + 1 : 0
        guard busy >= 3 else { return nil }
        busy = 0
        var next = current
        if next.denoise { next.denoise = false }
        else if next.scaler != "bilinear" { next.scaler = "bilinear" }
        else if next.deband || next.sharpen != 0 { next.deband = false; next.sharpen = 0 }
        else { return nil }
        return next
    }
}
