import Foundation
import AVFoundation

public struct PlaybackSignal: Equatable, Sendable {
    public var source = "读取中"
    public var target = "读取中"
    public var decoding = "读取中"
    public var audio = "未检测到音轨"
    public var output = "未检测到输出"
    public var subtitle = "关闭"
    public var resolution = ""
    public var videoCodec = ""
    public var fps = ""
    public var droppedFrames = 0
    public var cacheSeconds: Double? = nil
    public var engine = ""

    public init() {}

    static func range(gamma: String?, primaries: String?, dolby: String?) -> String {
        if let dolby, !dolby.isEmpty { return "Dolby Vision · " + dolby }
        switch gamma {
        case "pq": return primaries == "bt.2020" ? "HDR PQ · BT.2020" : "HDR PQ"
        case "hlg": return "HDR HLG"
        case "bt.1886", "srgb", "gamma2.2", "gamma2.4": return "SDR · " + (primaries ?? gamma ?? "").uppercased()
        default: return gamma ?? "未知"
        }
    }

    static func codec(_ name: String, profile: String? = nil) -> String {
        if let profile, ["atmos", "dts-hd", "dts:x"].contains(where: { profile.lowercased().contains($0) }) {
            return profile
        }
        switch name.lowercased() {
        case "truehd": return "Dolby TrueHD"
        case "eac3", "ec-3": return "Dolby Digital Plus"
        case "ac3", "ac-3": return "Dolby Digital"
        case "hdmv_pgs_subtitle": return "PGS"
        case "subrip": return "SRT"
        default: return name.uppercased()
        }
    }

    @MainActor
    public static func read(_ controller: PlayerSessionController) async -> Self {
        var signal = Self()
        if controller.activeBackendType == .mpv,
           let driver = controller.mpvBackend.driver as? DynamicLibMPVDriver {
            func get(_ key: String) -> String? { driver.queryStringProperty(key) }
            signal.engine = "libmpv"
            if let size = driver.queryPresentationSize() {
                signal.resolution = "\(Int(size.width)) × \(Int(size.height))"
            } else if driver.lastLoadedWidth > 0 && driver.lastLoadedHeight > 0 {
                signal.resolution = "\(driver.lastLoadedWidth) × \(driver.lastLoadedHeight)"
            }
            if let vCodec = get("video-format") ?? driver.lastLoadedVideoCodec, !vCodec.isEmpty {
                signal.videoCodec = vCodec.uppercased()
            }
            if let fpsVal = get("container-fps").flatMap(Double.init), fpsVal.isFinite, fpsVal > 0 {
                signal.fps = String(format: "%.2f fps", fpsVal)
            }
            signal.droppedFrames = ["decoder-frame-drop-count", "frame-drop-count"].reduce(0) {
                $0 + (get($1).flatMap(Int.init) ?? 0)
            }
            if let cacheDur = get("demuxer-cache-duration").flatMap(Double.init), cacheDur.isFinite, cacheDur >= 0 {
                signal.cacheSeconds = cacheDur
            }
            let profile = get("current-tracks/video/dolby-vision-profile").flatMap(Int.init)
            signal.source = range(gamma: get("video-params/gamma"), primaries: get("video-params/primaries"),
                                  dolby: profile.flatMap { $0 > 0 ? "Profile " + String($0) : nil })
            if signal.source == "HDR PQ · BT.2020",
               (get("video-params/max-cll").flatMap(Double.init) ?? 0) > 0 {
                signal.source = "HDR10 · PQ · BT.2020"
            }
            if (profile ?? 0) == 0, get("video-params/gamma") == "pq",
               ["scene-max-r", "scene-max-g", "scene-max-b", "scene-avg"].allSatisfy({ get("video-params/" + $0) != nil }) {
                signal.source = "HDR10+ · 检测到场景亮度元数据"
            }
            if (profile ?? 0) == 0, get("video-params/gamma") == "pq",
               let count = get("track-list/count").flatMap(Int.init) {
                for index in 0..<max(0, min(count, 256)) {
                    let path = "track-list/\(index)"
                    guard get(path + "/type") == "video",
                          get(path + "/dolby-vision-profile") == "7" else { continue }
                    signal.source = "Dolby Vision · Profile 7（当前为 PQ 基础层）"
                    break
                }
            }
            signal.target = range(gamma: get("video-target-params/gamma"),
                                  primaries: get("video-target-params/primaries"), dolby: nil)
            if let hw = get("hwdec-current") {
                signal.decoding = hw == "no" ? "软件解码" : "硬件 · " + hw
            }
            if let audio = get("audio-codec-name") {
                signal.audio = codec(audio, profile: get("current-tracks/audio/codec-profile")) + " · " + (get("audio-params/hr-channels") ?? "未知声道")
            }
            if let channels = get("audio-out-params/hr-channels") {
                signal.output = (get("current-ao") ?? "MPV") + " · " + channels
            }
            if let sub = get("current-tracks/sub/codec") { signal.subtitle = codec(sub) }
            return signal
        }
        signal.engine = "AVFoundation"
        signal.decoding = "AVPlayer · 系统管理"
        signal.target = AVPlayer.eligibleForHDRPlayback ? "系统允许 HDR" : "系统 SDR"
        signal.output = "系统管理，实际声道未知"
        signal.subtitle = controller.subtitleTracks.first(where: \.isSelected)?.title ?? "关闭"
        guard let item = controller.avBackend.avPlayer.currentItem else { return signal }
        // Dual-layer Profile 7 stores dvcC on a separate enhancement track.
        // Identify the file without claiming AVPlayer used the enhancement layer.
        var dolbySource: String?
        let videoTracks = (try? await item.asset.loadTracks(withMediaType: .video)) ?? []
        for video in videoTracks {
            guard let descriptions = try? await video.load(.formatDescriptions) else { continue }
            for description in descriptions {
                let dict = CMFormatDescriptionGetExtensions(description) as NSDictionary?
                let atoms = dict?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any]
                let config = ["dvcC","dvvC","dvwC"].compactMap { atoms?[$0] as? Data }.first
                if let config, config.count > 2 {
                    dolbySource = "Dolby Vision · Profile " + String(config[2] >> 1)
                }
            }
        }
        for track in item.tracks where track.isEnabled {
            guard let asset = track.assetTrack,
                  let desc = try? await asset.load(.formatDescriptions).first else { continue }
            var code = CMFormatDescriptionGetMediaSubType(desc).bigEndian
            let fourCC = withUnsafeBytes(of: &code) { String(decoding: $0, as: UTF8.self) }
            if asset.mediaType == .audio {
                let count = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee.mChannelsPerFrame
                signal.audio = codec(fourCC) + (count.map { " · \($0) 声道" } ?? "")
            } else if asset.mediaType == .video {
                if let size = try? await asset.load(.naturalSize), size.width > 0, size.height > 0 {
                    signal.resolution = "\(Int(abs(size.width))) × \(Int(abs(size.height)))"
                }
                if let rate = try? await asset.load(.nominalFrameRate), rate.isFinite, rate > 0 {
                    signal.fps = String(format: "%.2f fps", rate)
                }
                signal.videoCodec = fourCC.uppercased()
                guard let ext = CMFormatDescriptionGetExtensions(desc) as NSDictionary? else { continue }
                if ["dvh1","dvhe","dva1","dvav"].contains(fourCC) {
                    signal.source = "Dolby Vision"
                } else {
                    let transfer = ext[kCMFormatDescriptionExtension_TransferFunction] as? String
                    let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries] as? String
                    if transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String {
                        signal.source = primaries == kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String ? "HDR PQ · BT.2020" : "HDR PQ"
                    } else if transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String {
                        signal.source = "HDR HLG"
                    } else { signal.source = transfer ?? "未知" }
                }
            }
        }
        if let dolbySource { signal.source = dolbySource }
        return signal
    }
}
