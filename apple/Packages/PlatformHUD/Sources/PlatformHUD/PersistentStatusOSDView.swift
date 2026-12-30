import CorePlayer
import SwiftUI
#if os(macOS)
import IOKit.ps
#elseif os(iOS)
import UIKit
#endif

/// PotPlayer 风格可定制常驻状态 OSD（右上角轻量显示系统时间、剩余/结束时间、电量与实时解码规格）。
public struct PersistentStatusOSDView: View {
    @ObservedObject public var controller: PlayerSessionController
    public var prefs: StatusOSDOverlayPreferences

    public init(controller: PlayerSessionController, prefs: StatusOSDOverlayPreferences) {
        self.controller = controller
        self.prefs = prefs
    }

    public var body: some View {
        if prefs.enabled {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let parts = buildStatusParts(now: context.date)
                if !parts.isEmpty {
                    HStack(spacing: 10) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { idx, part in
                            if idx > 0 {
                                Text("·")
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            Text(part)
                        }
                    }
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.6))
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func buildStatusParts(now: Date) -> [String] {
        var out: [String] = []
        if prefs.showSystemClock {
            out.append(Self.clockFormatter.string(from: now))
        }
        if prefs.showRemainingAndEndTime, controller.duration > 0 {
            let rem = max(0, controller.duration - controller.currentTime)
            if let endText = PlaybackTimeFormatter.estimatedEndTimeText(remainingSeconds: rem, rate: controller.playbackRate) {
                out.append("-\(PlaybackTimeFormatter.format(rem)) → \(endText)")
            } else {
                out.append("-\(PlaybackTimeFormatter.format(rem))")
            }
        }
        if prefs.showBatteryLevel, let pct = Self.readBatteryPercentage() {
            out.append("\(pct)%")
        }
        if prefs.showPlaybackSpecs {
            if let codec = controller.queryMPVStringProperty("video-format")?.uppercased(), !codec.isEmpty {
                let fpsVal = Double(controller.queryMPVStringProperty("container-fps") ?? "") ?? 0
                let fpsStr = fpsVal > 0 ? String(format: " %.1ffps", fpsVal) : ""
                out.append("\(codec)\(fpsStr)")
            } else {
                out.append(controller.activeBackendType == .avPlayer ? "AVPlayer" : "MPV")
            }
        }
        return out
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static func readBatteryPercentage() -> Int? {
        #if os(macOS)
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for ps in list {
            if let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any],
               let current = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0 {
                return min(100, max(0, Int((Double(current) / Double(maxCap) * 100.0).rounded())))
            }
        }
        return nil
        #elseif os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        return level >= 0 ? Int((level * 100).rounded()) : nil
        #else
        return nil
        #endif
    }
}
