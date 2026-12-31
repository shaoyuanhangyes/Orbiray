import Darwin
import Foundation
import Network

// MARK: - Native Dolby Vision (Profile 5/8 & Profile 7 -> 8.1 RPU) & E-AC3 JOC Atmos MKV Remuxer

/// 对 MKV / M2TS / TS 媒体的快速容器探测结果（基于 `LibmpvDynamic.framework` 内置 `Lavf63`）。
public struct NativeDolbyMediaProbe: Equatable, Sendable {
    public let videoCodec: String
    public let audioCodecs: [String]
    public let dolbyVisionProfile: Int?
    public let hasDolbyAtmosOrEAC3: Bool
    public let durationSeconds: Double
    public let isAppleNativeRemuxCompatible: Bool
    public let requiresProfile7To81Conversion: Bool

    public init(
        videoCodec: String,
        audioCodecs: [String],
        dolbyVisionProfile: Int?,
        hasDolbyAtmosOrEAC3: Bool,
        durationSeconds: Double,
        isAppleNativeRemuxCompatible: Bool,
        requiresProfile7To81Conversion: Bool
    ) {
        self.videoCodec = videoCodec
        self.audioCodecs = audioCodecs
        self.dolbyVisionProfile = dolbyVisionProfile
        self.hasDolbyAtmosOrEAC3 = hasDolbyAtmosOrEAC3
        self.durationSeconds = durationSeconds
        self.isAppleNativeRemuxCompatible = isAppleNativeRemuxCompatible
        self.requiresProfile7To81Conversion = requiresProfile7To81Conversion
    }

    /// 是否值得启用原生 `AVPlayer` CMAF-HLS 封装管线：
    /// 仅当媒体包含杜比视界（Profile 5/7/8）或 E-AC-3 / 杜比全景声，且视频与至少一条音轨可被 Apple 原生解码时启用。
    public var shouldPreferNativeDolbyPipeline: Bool {
        guard isAppleNativeRemuxCompatible else { return false }
        return dolbyVisionProfile != nil || hasDolbyAtmosOrEAC3
    }
}

/// 经 `clang` 针对 `apple/.build/mpv-dynamic-build/ffmpeg-9.1`（`Lavf63.16.100`）实测验证的 arm64 ABI 偏移量。
/// 运行时强制校验 `avformat_version() >> 16 == 63`，避免跨版本 ABI 错位。
private enum Lavf63ABI {
    static let requiredMajorVersion: UInt32 = 63
    static let avNoPTSValue: Int64 = Int64(bitPattern: 0x8000_0000_0000_0000)
    static let avTimeBase: Double = 1_000_000.0
    static let avSeekFlagBackward: Int32 = 1

    // AVFormatContext
    static let fmtPB = 32
    static let fmtNbStreams = 44
    static let fmtStreams = 48
    static let fmtDuration = 104

    // AVStream
    static let streamIndex = 8
    static let streamID = 12
    static let streamCodecPar = 16
    static let streamTimeBase = 32
    static let streamMetadata = 80

    // AVCodecParameters
    static let parCodecType = 0
    static let parCodecID = 4
    static let parCodecTag = 8
    static let parCodedSideData = 32
    static let parNbCodedSideData = 40
    static let parProfile = 64

    // AVPacket
    static let pktPTS = 8
    static let pktDTS = 16
    static let pktStreamIndex = 36
    static let pktFlags = 40
    static let pktDuration = 64
    static let pktPos = 72
    static let avPktFlagKey: Int32 = 1

    // AVPacketSideData
    static let sideDataSize = 24
    static let sideDataData = 0
    static let sideDataBytes = 8
    static let sideDataType = 16
    static let avPktDataDoviConf: Int32 = 29

    // AVDOVIDecoderConfigurationRecord
    static let doviProfileOffset = 2

    // AVBSFContext
    static let bsfParIn = 24
    static let bsfParOut = 32
    static let bsfTimeBaseIn = 40
    static let bsfTimeBaseOut = 48

    // AVMediaType
    static let mediaTypeVideo: Int32 = 0
    static let mediaTypeAudio: Int32 = 1

    // AVCodecID
    static let codecIDH264: Int32 = 27
    static let codecIDHEVC: Int32 = 172
    static let codecIDAV1: Int32 = 222
    static let codecIDAAC: Int32 = 86018
    static let codecIDAC3: Int32 = 86019
    static let codecIDFLAC: Int32 = 86028
    static let codecIDALAC: Int32 = 86032
    static let codecIDEAC3: Int32 = 86056

    // AV_PROFILE_EAC3_DDP_ATMOS = 30
    static let eac3AtmosProfile: Int32 = 30
}

private struct AVRationalRaw {
    var num: Int32
    var den: Int32

    var secondsFactor: Double {
        den != 0 ? Double(num) / Double(den) : 0
    }
}

private final class LavfDynamicSymbols: @unchecked Sendable {
    typealias FnAvformatVersion = @convention(c) () -> UInt32
    typealias FnOpenInput = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UnsafePointer<CChar>, OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    typealias FnFindStreamInfo = @convention(c) (OpaquePointer, UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    typealias FnCloseInput = @convention(c) (UnsafeMutablePointer<OpaquePointer?>) -> Void
    typealias FnAllocOutputContext2 = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias FnFreeContext = @convention(c) (OpaquePointer) -> Void
    typealias FnNewStream = @convention(c) (OpaquePointer, OpaquePointer?) -> UnsafeMutableRawPointer?
    typealias FnCodecParCopy = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer) -> Int32
    typealias FnWriteHeader = @convention(c) (OpaquePointer, UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    typealias FnReadFrame = @convention(c) (OpaquePointer, UnsafeMutableRawPointer) -> Int32
    typealias FnInterleavedWriteFrame = @convention(c) (OpaquePointer, UnsafeMutableRawPointer?) -> Int32
    typealias FnWriteFrame = @convention(c) (OpaquePointer, UnsafeMutableRawPointer?) -> Int32
    typealias FnWriteTrailer = @convention(c) (OpaquePointer) -> Int32
    typealias FnSeekFrame = @convention(c) (OpaquePointer, Int32, Int64, Int32) -> Int32
    typealias FnPacketAlloc = @convention(c) () -> UnsafeMutableRawPointer?
    typealias FnPacketUnref = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias FnPacketFree = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Void
    typealias FnOpenDynBuf = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int32
    typealias FnCloseDynBuf = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>) -> Int32
    typealias FnAvFree = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias FnDictSet = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UnsafePointer<CChar>, UnsafePointer<CChar>?, Int32) -> Int32
    typealias FnDictGet = @convention(c) (OpaquePointer?, UnsafePointer<CChar>, UnsafeRawPointer?, Int32) -> UnsafeRawPointer?
    typealias FnDictFree = @convention(c) (UnsafeMutablePointer<OpaquePointer?>) -> Void
    typealias FnBSFListParseStr = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int32
    typealias FnBSFInit = @convention(c) (UnsafeMutableRawPointer) -> Int32
    typealias FnBSFSendPacket = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?) -> Int32
    typealias FnBSFReceivePacket = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    typealias FnBSFFree = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Void

    static let shared: LavfDynamicSymbols? = LavfDynamicSymbols(candidatePaths: LibMPVDynamicSymbols.defaultCandidatePaths())

    private let handle: UnsafeMutableRawPointer
    let avformatVersion: FnAvformatVersion
    let openInput: FnOpenInput
    let findStreamInfo: FnFindStreamInfo
    let closeInput: FnCloseInput
    let allocOutputContext2: FnAllocOutputContext2
    let freeContext: FnFreeContext
    let newStream: FnNewStream
    let codecParCopy: FnCodecParCopy
    let writeHeader: FnWriteHeader
    let readFrame: FnReadFrame
    let interleavedWriteFrame: FnInterleavedWriteFrame
    let writeFrame: FnWriteFrame
    let writeTrailer: FnWriteTrailer
    let seekFrame: FnSeekFrame
    let packetAlloc: FnPacketAlloc
    let packetUnref: FnPacketUnref
    let packetFree: FnPacketFree
    let openDynBuf: FnOpenDynBuf
    let closeDynBuf: FnCloseDynBuf
    let avFree: FnAvFree
    let dictSet: FnDictSet
    let dictGet: FnDictGet
    let dictFree: FnDictFree
    let bsfListParseStr: FnBSFListParseStr
    let bsfInit: FnBSFInit
    let bsfSendPacket: FnBSFSendPacket
    let bsfReceivePacket: FnBSFReceivePacket
    let bsfFree: FnBSFFree

    init?(candidatePaths: [String]) {
        var openedHandle: UnsafeMutableRawPointer?
        for path in candidatePaths {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                openedHandle = h
                break
            }
        }
        guard let h = openedHandle else { return nil }
        func load<T>(_ name: String) -> T? {
            guard let raw = dlsym(h, name) else { return nil }
            return unsafeBitCast(raw, to: T.self)
        }
        guard let fnVer: FnAvformatVersion = load("avformat_version"),
              (fnVer() >> 16) == Lavf63ABI.requiredMajorVersion,
              let fnOpen: FnOpenInput = load("avformat_open_input"),
              let fnFind: FnFindStreamInfo = load("avformat_find_stream_info"),
              let fnClose: FnCloseInput = load("avformat_close_input"),
              let fnAllocOut: FnAllocOutputContext2 = load("avformat_alloc_output_context2"),
              let fnFreeCtx: FnFreeContext = load("avformat_free_context"),
              let fnNewStream: FnNewStream = load("avformat_new_stream"),
              let fnParCopy: FnCodecParCopy = load("avcodec_parameters_copy"),
              let fnWriteHeader: FnWriteHeader = load("avformat_write_header"),
              let fnRead: FnReadFrame = load("av_read_frame"),
              let fnInterleavedWrite: FnInterleavedWriteFrame = load("av_interleaved_write_frame"),
              let fnWriteFrame: FnWriteFrame = load("av_write_frame"),
              let fnTrailer: FnWriteTrailer = load("av_write_trailer"),
              let fnSeek: FnSeekFrame = load("av_seek_frame"),
              let fnPktAlloc: FnPacketAlloc = load("av_packet_alloc"),
              let fnPktUnref: FnPacketUnref = load("av_packet_unref"),
              let fnPktFree: FnPacketFree = load("av_packet_free"),
              let fnOpenDyn: FnOpenDynBuf = load("avio_open_dyn_buf"),
              let fnCloseDyn: FnCloseDynBuf = load("avio_close_dyn_buf"),
              let fnFree: FnAvFree = load("av_free"),
              let fnDictSet: FnDictSet = load("av_dict_set"),
              let fnDictGet: FnDictGet = load("av_dict_get"),
              let fnDictFree: FnDictFree = load("av_dict_free"),
              let fnBSFParse: FnBSFListParseStr = load("av_bsf_list_parse_str"),
              let fnBSFInit: FnBSFInit = load("av_bsf_init"),
              let fnBSFSend: FnBSFSendPacket = load("av_bsf_send_packet"),
              let fnBSFRecv: FnBSFReceivePacket = load("av_bsf_receive_packet"),
              let fnBSFFree: FnBSFFree = load("av_bsf_free")
        else {
            dlclose(h)
            return nil
        }

        self.handle = h
        self.avformatVersion = fnVer
        self.openInput = fnOpen
        self.findStreamInfo = fnFind
        self.closeInput = fnClose
        self.allocOutputContext2 = fnAllocOut
        self.freeContext = fnFreeCtx
        self.newStream = fnNewStream
        self.codecParCopy = fnParCopy
        self.writeHeader = fnWriteHeader
        self.readFrame = fnRead
        self.interleavedWriteFrame = fnInterleavedWrite
        self.writeFrame = fnWriteFrame
        self.writeTrailer = fnTrailer
        self.seekFrame = fnSeek
        self.packetAlloc = fnPktAlloc
        self.packetUnref = fnPktUnref
        self.packetFree = fnPktFree
        self.openDynBuf = fnOpenDyn
        self.closeDynBuf = fnCloseDyn
        self.avFree = fnFree
        self.dictSet = fnDictSet
        self.dictGet = fnDictGet
        self.dictFree = fnDictFree
        self.bsfListParseStr = fnBSFParse
        self.bsfInit = fnBSFInit
        self.bsfSendPacket = fnBSFSend
        self.bsfReceivePacket = fnBSFRecv
        self.bsfFree = fnBSFFree
    }

    deinit {
        dlclose(handle)
    }
}

private extension UnsafeRawPointer {
    func loadInt32(offset: Int) -> Int32 {
        advanced(by: offset).assumingMemoryBound(to: Int32.self).pointee
    }
    func loadUInt32(offset: Int) -> UInt32 {
        advanced(by: offset).assumingMemoryBound(to: UInt32.self).pointee
    }
    func loadInt64(offset: Int) -> Int64 {
        advanced(by: offset).assumingMemoryBound(to: Int64.self).pointee
    }
    func loadRawPtr(offset: Int) -> UnsafeMutableRawPointer? {
        advanced(by: offset).assumingMemoryBound(to: UnsafeMutableRawPointer?.self).pointee
    }
    func loadRational(offset: Int) -> AVRationalRaw {
        advanced(by: offset).assumingMemoryBound(to: AVRationalRaw.self).pointee
    }
}

private extension UnsafeMutableRawPointer {
    func storeInt32(_ value: Int32, offset: Int) {
        advanced(by: offset).assumingMemoryBound(to: Int32.self).pointee = value
    }
    func storeUInt32(_ value: UInt32, offset: Int) {
        advanced(by: offset).assumingMemoryBound(to: UInt32.self).pointee = value
    }
    func storeInt64(_ value: Int64, offset: Int) {
        advanced(by: offset).assumingMemoryBound(to: Int64.self).pointee = value
    }
    func storeRawPtr(_ value: UnsafeMutableRawPointer?, offset: Int) {
        advanced(by: offset).assumingMemoryBound(to: UnsafeMutableRawPointer?.self).pointee = value
    }
    func storeRational(_ value: AVRationalRaw, offset: Int) {
        advanced(by: offset).assumingMemoryBound(to: AVRationalRaw.self).pointee = value
    }
}

/// 实时 MKV / M2TS → CMAF-HLS（fMP4）零转码封装会话：
/// - 针对 Apple 原生兼容的视频（HEVC/H.264/AV1，含杜比视界 Profile 5/8 与 Profile 7 → 8.1 `dovi_rpu=mode=2` 实时 RPU 转换）
///   与音频（E-AC-3 JOC 杜比全景声 / AC-3 / AAC / FLAC / ALAC），按 6 秒分片实时封装为 fMP4 并通过本机回环 HLS 喂给 `AVPlayer`；
/// - 零磁盘缓存膨胀、秒开起播、任意拖动即时重定位，同时解锁原生杜比视界、杜比全景声、AirPods 空间音频/头部追踪与 AirPlay 2 视频投屏。
public final class NativeDolbyRemuxSession: @unchecked Sendable {
    public let probe: NativeDolbyMediaProbe
    public private(set) var playlistURL: URL
    public let sourceURL: URL

    private let symbols: LavfDynamicSymbols
    private let inspection: StreamInspection
    private let segmentDuration: Double = 6.0
    private let segmentCount: Int
    private let workQueue = DispatchQueue(label: "com.orbiray.native-dolby-remux", qos: .userInitiated)
    private let httpQueue = DispatchQueue(label: "com.orbiray.native-dolby-remux.http", qos: .userInitiated)
    private var listener: NWListener?
    private var stopped = false

    private var inCtx: OpaquePointer?
    private var outCtx: OpaquePointer?
    private var bsfCtx: UnsafeMutableRawPointer?
    private var videoInputIndex: Int32 = -1
    private var inputToOutputStream: [Int32: Int32] = [:]
    private var inputTimeBases: [Int32: AVRationalRaw] = [:]
    private var initSegmentData: Data = Data()
    private var nextSequentialSegment: Int = 0
    private var bufferedPacket: UnsafeMutableRawPointer?
    private var segmentCache: [Int: Data] = [:]
    private var segmentCacheOrder: [Int] = []

    /// 探测指定媒体文件是否包含杜比视界 / 杜比全景声（或满足原生封装条件）。
    public static func probeMedia(url: URL, headers: [String: String]? = nil) -> NativeDolbyMediaProbe? {
        guard let sym = LavfDynamicSymbols.shared else { return nil }
        guard let inCtx = openFFmpegInput(url: url, headers: headers, sym: sym) else { return nil }
        var mutableCtx: OpaquePointer? = inCtx
        defer { sym.closeInput(&mutableCtx) }
        return inspectOpenInput(inCtx, sym: sym).probe
    }

    /// 若 `requireDolbyOrAtmos == true`（默认原生杜比路由），仅当检测到杜比视界（Profile 5/7/8）或 E-AC-3 / 杜比全景声时启动；
    /// 若 `requireDolbyOrAtmos == false`（如 AirPlay 2 视频投屏切换），只要 MKV/M2TS 轨道兼容 Apple 原生解码即可启动封装。
    public static func start(
        url: URL,
        headers: [String: String]? = nil,
        requireDolbyOrAtmos: Bool = true
    ) async -> NativeDolbyRemuxSession? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let session = Self.startSync(url: url, headers: headers, requireDolbyOrAtmos: requireDolbyOrAtmos)
                continuation.resume(returning: session)
            }
        }
    }

    private struct StreamInspection {
        let probe: NativeDolbyMediaProbe
        let videoStreamIndex: Int32
        let audioStreamIndices: [Int32]
    }

    private static func openFFmpegInput(url: URL, headers: [String: String]?, sym: LavfDynamicSymbols) -> OpaquePointer? {
        var opts: OpaquePointer?
        defer { if opts != nil { sym.dictFree(&opts) } }
        if let headers, !headers.isEmpty {
            let formatted = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
            "headers".withCString { k in
                formatted.withCString { v in _ = sym.dictSet(&opts, k, v, 0) }
            }
        }
        "rw_timeout".withCString { k in
            "15000000".withCString { v in _ = sym.dictSet(&opts, k, v, 0) }
        }
        let pathStr = url.isFileURL ? url.path : url.absoluteString
        var ctx: OpaquePointer?
        let openRC = pathStr.withCString { p in sym.openInput(&ctx, p, nil, &opts) }
        guard openRC >= 0, let opened = ctx else { return nil }
        guard sym.findStreamInfo(opened, nil) >= 0 else {
            var tmp: OpaquePointer? = opened
            sym.closeInput(&tmp)
            return nil
        }
        return opened
    }

    private static func codecName(for codecID: Int32) -> String {
        switch codecID {
        case Lavf63ABI.codecIDH264: return "h264"
        case Lavf63ABI.codecIDHEVC: return "hevc"
        case Lavf63ABI.codecIDAV1: return "av1"
        case Lavf63ABI.codecIDAAC: return "aac"
        case Lavf63ABI.codecIDAC3: return "ac3"
        case Lavf63ABI.codecIDEAC3: return "eac3"
        case Lavf63ABI.codecIDFLAC: return "flac"
        case Lavf63ABI.codecIDALAC: return "alac"
        default: return "codec_\(codecID)"
        }
    }

    private static func isAppleNativeVideoCodec(_ codecID: Int32) -> Bool {
        codecID == Lavf63ABI.codecIDHEVC || codecID == Lavf63ABI.codecIDH264 || codecID == Lavf63ABI.codecIDAV1
    }

    private static func isAppleNativeAudioCodec(_ codecID: Int32) -> Bool {
        codecID == Lavf63ABI.codecIDEAC3
            || codecID == Lavf63ABI.codecIDAC3
            || codecID == Lavf63ABI.codecIDAAC
            || codecID == Lavf63ABI.codecIDFLAC
            || codecID == Lavf63ABI.codecIDALAC
    }

    private static func inspectOpenInput(_ inCtx: OpaquePointer, sym: LavfDynamicSymbols) -> StreamInspection {
        let rawFmt = UnsafeRawPointer(inCtx)
        let nbStreams = Int(rawFmt.loadUInt32(offset: Lavf63ABI.fmtNbStreams))
        let streamsPtr = rawFmt.loadRawPtr(offset: Lavf63ABI.fmtStreams)?
            .assumingMemoryBound(to: UnsafeRawPointer?.self)
        let rawDuration = rawFmt.loadInt64(offset: Lavf63ABI.fmtDuration)
        let durationSec = (rawDuration > 0 && rawDuration != Lavf63ABI.avNoPTSValue)
            ? Double(rawDuration) / Lavf63ABI.avTimeBase
            : 0

        var videoIndex: Int32 = -1
        var videoCodecName = ""
        var videoCompatible = false
        var dvProfile: Int?
        var compatibleAudioIndices: [Int32] = []
        var audioNames: [String] = []
        var hasEAC3OrAtmos = false

        if let streamsPtr {
            for idx in 0..<min(nbStreams, 64) {
                guard let stPtr = streamsPtr[idx],
                      let parPtr = stPtr.loadRawPtr(offset: Lavf63ABI.streamCodecPar) else { continue }
                let rawPar = UnsafeRawPointer(parPtr)
                let mediaType = rawPar.loadInt32(offset: Lavf63ABI.parCodecType)
                let codecID = rawPar.loadInt32(offset: Lavf63ABI.parCodecID)
                let profile = rawPar.loadInt32(offset: Lavf63ABI.parProfile)

                if mediaType == Lavf63ABI.mediaTypeVideo && videoIndex < 0 {
                    videoIndex = Int32(idx)
                    videoCodecName = codecName(for: codecID)
                    // 排除 H.264 Hi10P（profile 110）与 4:2:2/4:4:4，避免 Apple VideoToolbox 硬解拒绝。
                    let isUnsupportedH264 = (codecID == Lavf63ABI.codecIDH264 && profile >= 110)
                    videoCompatible = isAppleNativeVideoCodec(codecID) && !isUnsupportedH264

                    let nbSide = Int(rawPar.loadInt32(offset: Lavf63ABI.parNbCodedSideData))
                    if nbSide > 0, let sideBase = rawPar.loadRawPtr(offset: Lavf63ABI.parCodedSideData) {
                        for s in 0..<min(nbSide, 16) {
                            let entryPtr = UnsafeRawPointer(sideBase).advanced(by: s * Lavf63ABI.sideDataSize)
                            let sdType = entryPtr.loadInt32(offset: Lavf63ABI.sideDataType)
                            if sdType == Lavf63ABI.avPktDataDoviConf,
                               let doviData = entryPtr.loadRawPtr(offset: Lavf63ABI.sideDataData) {
                                let p = Int(UnsafeRawPointer(doviData).advanced(by: Lavf63ABI.doviProfileOffset).load(as: UInt8.self))
                                if p > 0 { dvProfile = p }
                            }
                        }
                    }
                } else if mediaType == Lavf63ABI.mediaTypeAudio {
                    audioNames.append(codecName(for: codecID))
                    if codecID == Lavf63ABI.codecIDEAC3 {
                        hasEAC3OrAtmos = true
                    }
                    if isAppleNativeAudioCodec(codecID) {
                        compatibleAudioIndices.append(Int32(idx))
                    }
                }
            }
        }

        // 若完全没有兼容音轨（例如仅有 TrueHD / DTS-HD 音轨且无任何兼容音轨），不走原生路径，留给 libmpv 无损解码。
        let audioOK = audioNames.isEmpty || !compatibleAudioIndices.isEmpty
        // 仅当已知时长且 > 0 时启用分段 VOD HLS（直播流保留原路径）。
        let compatible = videoIndex >= 0 && videoCompatible && audioOK && durationSec > 0
        let requiresP7Conversion = (dvProfile == 7)

        let probe = NativeDolbyMediaProbe(
            videoCodec: videoCodecName,
            audioCodecs: audioNames,
            dolbyVisionProfile: dvProfile,
            hasDolbyAtmosOrEAC3: hasEAC3OrAtmos,
            durationSeconds: durationSec,
            isAppleNativeRemuxCompatible: compatible,
            requiresProfile7To81Conversion: requiresP7Conversion
        )
        return StreamInspection(
            probe: probe,
            videoStreamIndex: videoIndex,
            audioStreamIndices: Array(compatibleAudioIndices.prefix(4))
        )
    }

    private static func startSync(
        url: URL,
        headers: [String: String]?,
        requireDolbyOrAtmos: Bool
    ) -> NativeDolbyRemuxSession? {
        guard let sym = LavfDynamicSymbols.shared else { return nil }
        guard let opened = openFFmpegInput(url: url, headers: headers, sym: sym) else { return nil }
        let inspected = inspectOpenInput(opened, sym: sym)

        let eligible = requireDolbyOrAtmos
            ? inspected.probe.shouldPreferNativeDolbyPipeline
            : inspected.probe.isAppleNativeRemuxCompatible
        guard eligible else {
            var tmp: OpaquePointer? = opened
            sym.closeInput(&tmp)
            return nil
        }

        return NativeDolbyRemuxSession(
            sourceURL: url,
            symbols: sym,
            inCtx: opened,
            inspection: inspected
        )
    }

    private init?(
        sourceURL: URL,
        symbols: LavfDynamicSymbols,
        inCtx: OpaquePointer,
        inspection: StreamInspection
    ) {
        self.sourceURL = sourceURL
        self.symbols = symbols
        self.inspection = inspection
        self.probe = inspection.probe
        self.inCtx = inCtx
        self.videoInputIndex = inspection.videoStreamIndex
        self.segmentCount = max(1, Int(ceil(inspection.probe.durationSeconds / segmentDuration)))

        // 创建 loopback TCP 监听（仅绑定 127.0.0.1，防止局域网未授权访问）
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else {
            var tmp: OpaquePointer? = inCtx
            symbols.closeInput(&tmp)
            return nil
        }
        self.listener = listener

        let readySem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                boundPort = listener.port?.rawValue ?? 0
                readySem.signal()
            case .failed, .cancelled:
                readySem.signal()
            default:
                break
            }
        }
        self.playlistURL = URL(string: "http://127.0.0.1:1/master.m3u8")! // placeholder overwritten below
        // 初始化 fMP4 muxer 与 init.mp4 头
        guard buildOutputMuxerAndInitSegment(inspection: inspection) else {
            stop()
            return nil
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: httpQueue)
        _ = readySem.wait(timeout: .now() + .seconds(2))
        guard boundPort > 0,
              let resolved = URL(string: "http://127.0.0.1:\(boundPort)/master.m3u8") else {
            stop()
            return nil
        }
        self.playlistURL = resolved
    }

    deinit {
        stop()
    }

    public func stop() {
        workQueue.sync {
            guard !stopped else { return }
            stopped = true
            listener?.cancel()
            listener = nil
            if bufferedPacket != nil {
                symbols.packetFree(&bufferedPacket)
            }
            if bsfCtx != nil {
                symbols.bsfFree(&bsfCtx)
            }
            if let out = outCtx {
                let rawOut = UnsafeMutableRawPointer(out)
                if let pb = UnsafeRawPointer(out).loadRawPtr(offset: Lavf63ABI.fmtPB) {
                    var dumpPtr: UnsafeMutablePointer<UInt8>?
                    _ = symbols.closeDynBuf(pb, &dumpPtr)
                    if let dumpPtr { symbols.avFree(UnsafeMutableRawPointer(dumpPtr)) }
                    rawOut.storeRawPtr(nil, offset: Lavf63ABI.fmtPB)
                }
                symbols.freeContext(out)
                outCtx = nil
            }
            if inCtx != nil {
                symbols.closeInput(&inCtx)
            }
            segmentCache.removeAll()
            segmentCacheOrder.removeAll()
        }
    }

    private func tearDownOutputMuxer() {
        if bsfCtx != nil {
            symbols.bsfFree(&bsfCtx)
        }
        if let out = outCtx {
            let rawOut = UnsafeMutableRawPointer(out)
            if let pb = UnsafeRawPointer(out).loadRawPtr(offset: Lavf63ABI.fmtPB) {
                var dumpPtr: UnsafeMutablePointer<UInt8>?
                _ = symbols.closeDynBuf(pb, &dumpPtr)
                if let dumpPtr { symbols.avFree(UnsafeMutableRawPointer(dumpPtr)) }
                rawOut.storeRawPtr(nil, offset: Lavf63ABI.fmtPB)
            }
            symbols.freeContext(out)
            outCtx = nil
        }
        inputToOutputStream.removeAll()
        inputTimeBases.removeAll()
    }

    private func buildOutputMuxerAndInitSegment(inspection: StreamInspection, updateInitSegment: Bool = true) -> Bool {
        guard let inCtx else { return false }
        tearDownOutputMuxer()
        var allocatedOut: OpaquePointer?
        let rc = "mp4".withCString { fmtName in
            symbols.allocOutputContext2(&allocatedOut, nil, fmtName, nil)
        }
        guard rc >= 0, let out = allocatedOut else { return false }
        self.outCtx = out

        let rawIn = UnsafeRawPointer(inCtx)
        guard let inStreams = rawIn.loadRawPtr(offset: Lavf63ABI.fmtStreams)?
            .assumingMemoryBound(to: UnsafeRawPointer?.self) else { return false }

        let selectedInputs = [inspection.videoStreamIndex] + inspection.audioStreamIndices
        var nextOutIdx: Int32 = 0
        for inIdx in selectedInputs {
            guard let inStPtr = inStreams[Int(inIdx)],
                  let inParPtr = inStPtr.loadRawPtr(offset: Lavf63ABI.streamCodecPar),
                  let outStPtr = symbols.newStream(out, nil),
                  let outParPtr = UnsafeRawPointer(outStPtr).loadRawPtr(offset: Lavf63ABI.streamCodecPar) else {
                continue
            }
            let inTB = inStPtr.loadRational(offset: Lavf63ABI.streamTimeBase)
            inputTimeBases[inIdx] = inTB

            // 若为杜比视界 Profile 7 视频轨，挂载 dovi_rpu=mode=2 BSF 实时转换 Profile 7 -> 8.1
            if inIdx == inspection.videoStreamIndex && inspection.probe.requiresProfile7To81Conversion {
                var bsf: UnsafeMutableRawPointer?
                let parseRC = "dovi_rpu=mode=2".withCString { spec in
                    symbols.bsfListParseStr(spec, &bsf)
                }
                if parseRC >= 0, let bsf,
                   let parIn = UnsafeRawPointer(bsf).loadRawPtr(offset: Lavf63ABI.bsfParIn),
                   symbols.codecParCopy(parIn, inParPtr) >= 0 {
                    bsf.storeRational(inTB, offset: Lavf63ABI.bsfTimeBaseIn)
                    if symbols.bsfInit(bsf) >= 0,
                       let parOut = UnsafeRawPointer(bsf).loadRawPtr(offset: Lavf63ABI.bsfParOut) {
                        _ = symbols.codecParCopy(outParPtr, parOut)
                        self.bsfCtx = bsf
                    } else {
                        var tmp: UnsafeMutableRawPointer? = bsf
                        symbols.bsfFree(&tmp)
                        _ = symbols.codecParCopy(outParPtr, inParPtr)
                    }
                } else {
                    _ = symbols.codecParCopy(outParPtr, inParPtr)
                }
            } else {
                _ = symbols.codecParCopy(outParPtr, inParPtr)
            }

            // HEVC 在 Apple AVFoundation / CMAF 中必须标记为 hvc1（非 hev1），确保硬件杜比视界与解码器正确识别。
            let codecID = UnsafeRawPointer(outParPtr).loadInt32(offset: Lavf63ABI.parCodecID)
            if codecID == Lavf63ABI.codecIDHEVC {
                outParPtr.storeUInt32(0x3163_7668, offset: Lavf63ABI.parCodecTag) // 'hvc1' little-endian
            } else {
                outParPtr.storeUInt32(0, offset: Lavf63ABI.parCodecTag)
            }
            outStPtr.storeRational(inTB, offset: Lavf63ABI.streamTimeBase)

            // 复制语言元数据，确保 AVPlayer 音轨菜单显示正确语种
            if let inMeta = inStPtr.loadRawPtr(offset: Lavf63ABI.streamMetadata).map(OpaquePointer.init) {
                var outMetaPtr = UnsafeRawPointer(outStPtr).loadRawPtr(offset: Lavf63ABI.streamMetadata).map(OpaquePointer.init)
                for key in ["language", "title"] {
                    key.withCString { k in
                        if let entry = symbols.dictGet(inMeta, k, nil, 0) {
                            // AVDictionaryEntry { char *key; char *value; }
                            if let valPtr = entry.loadRawPtr(offset: 8) {
                                _ = symbols.dictSet(&outMetaPtr, k, valPtr.assumingMemoryBound(to: CChar.self), 0)
                            }
                        }
                    }
                }
                if let outMetaPtr {
                    outStPtr.storeRawPtr(UnsafeMutableRawPointer(outMetaPtr), offset: Lavf63ABI.streamMetadata)
                }
            }

            inputToOutputStream[inIdx] = nextOutIdx
            nextOutIdx += 1
        }
        guard nextOutIdx > 0 else { return false }

        var dynPB: UnsafeMutableRawPointer?
        guard symbols.openDynBuf(&dynPB) >= 0, let pb = dynPB else { return false }
        UnsafeMutableRawPointer(out).storeRawPtr(pb, offset: Lavf63ABI.fmtPB)

        var muxOpts: OpaquePointer?
        defer { if muxOpts != nil { symbols.dictFree(&muxOpts) } }
        "movflags".withCString { k in
            "frag_custom+empty_moov+default_base_moof+omit_tfhd_offset".withCString { v in
                _ = symbols.dictSet(&muxOpts, k, v, 0)
            }
        }
        "strict".withCString { k in
            "unofficial".withCString { v in
                _ = symbols.dictSet(&muxOpts, k, v, 0)
            }
        }

        let headerRC = symbols.writeHeader(out, &muxOpts)
        var rawBytes: UnsafeMutablePointer<UInt8>?
        let byteLen = symbols.closeDynBuf(pb, &rawBytes)
        UnsafeMutableRawPointer(out).storeRawPtr(nil, offset: Lavf63ABI.fmtPB)
        defer { if let rawBytes { symbols.avFree(UnsafeMutableRawPointer(rawBytes)) } }
        guard headerRC >= 0, byteLen > 0, let rawBytes else { return false }

        if updateInitSegment {
            self.initSegmentData = Data(bytes: rawBytes, count: Int(byteLen))
        }
        return true
    }

    private func renderPlaylistText() -> String {
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(Int(ceil(segmentDuration)))",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"init.mp4\""
        ]
        let total = probe.durationSeconds
        for idx in 0..<segmentCount {
            let start = Double(idx) * segmentDuration
            let dur = max(0.1, min(segmentDuration, total - start))
            lines.append(String(format: "#EXTINF:%.3f,", dur))
            lines.append("seg_\(idx).m4s")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    private func renderSegment(index: Int) -> Data? {
        guard index >= 0 && index < segmentCount else { return nil }
        return workQueue.sync { () -> Data? in
            guard !stopped, let inCtx, self.outCtx != nil else { return nil }
            if let cached = segmentCache[index] {
                return cached
            }

            let segStart = Double(index) * segmentDuration
            let segEnd = Double(index + 1) * segmentDuration

            // 若非紧邻顺序读取，重置 fMP4 muxer 与 BSF（避免向回寻址时触发 non-monotonic DTS 报错）再定位关键帧
            if index != nextSequentialSegment {
                if bufferedPacket != nil {
                    symbols.packetFree(&bufferedPacket)
                }
                guard buildOutputMuxerAndInitSegment(inspection: inspection, updateInitSegment: false),
                      self.outCtx != nil else {
                    return nil
                }
                let targetTS = Int64((segStart * Lavf63ABI.avTimeBase).rounded())
                _ = symbols.seekFrame(inCtx, -1, targetTS, Lavf63ABI.avSeekFlagBackward)
            }
            guard let activeOutCtx = self.outCtx else { return nil }

            var dynPB: UnsafeMutableRawPointer?
            guard symbols.openDynBuf(&dynPB) >= 0, let pb = dynPB else { return nil }
            UnsafeMutableRawPointer(activeOutCtx).storeRawPtr(pb, offset: Lavf63ABI.fmtPB)

            let rawOut = UnsafeRawPointer(activeOutCtx)
            guard let outStreams = rawOut.loadRawPtr(offset: Lavf63ABI.fmtStreams)?
                .assumingMemoryBound(to: UnsafeRawPointer?.self),
                  let pkt = symbols.packetAlloc() else {
                var dump: UnsafeMutablePointer<UInt8>?
                _ = symbols.closeDynBuf(pb, &dump)
                if let dump { symbols.avFree(UnsafeMutableRawPointer(dump)) }
                UnsafeMutableRawPointer(activeOutCtx).storeRawPtr(nil, offset: Lavf63ABI.fmtPB)
                return nil
            }
            var pktVar: UnsafeMutableRawPointer? = pkt
            defer { symbols.packetFree(&pktVar) }

            var wrotePackets = 0
            var reachedEndOfSegment = false

            func rescaleTS(_ value: Int64, from src: AVRationalRaw, to dst: AVRationalRaw) -> Int64 {
                guard value != Lavf63ABI.avNoPTSValue,
                      src.num > 0, src.den > 0, dst.num > 0, dst.den > 0 else { return value }
                if src.num == dst.num && src.den == dst.den { return value }
                let scaled = (Double(value) * Double(src.num) * Double(dst.den)) / (Double(src.den) * Double(dst.num))
                return scaled.isFinite ? Int64(scaled.rounded()) : value
            }

            func rescalePacket(_ packet: UnsafeMutableRawPointer, from src: AVRationalRaw, to dst: AVRationalRaw) {
                let pts = UnsafeRawPointer(packet).loadInt64(offset: Lavf63ABI.pktPTS)
                let dts = UnsafeRawPointer(packet).loadInt64(offset: Lavf63ABI.pktDTS)
                let dur = UnsafeRawPointer(packet).loadInt64(offset: Lavf63ABI.pktDuration)
                if pts != Lavf63ABI.avNoPTSValue {
                    packet.storeInt64(rescaleTS(pts, from: src, to: dst), offset: Lavf63ABI.pktPTS)
                }
                if dts != Lavf63ABI.avNoPTSValue {
                    packet.storeInt64(rescaleTS(dts, from: src, to: dst), offset: Lavf63ABI.pktDTS)
                }
                if dur > 0 {
                    packet.storeInt64(max(1, rescaleTS(dur, from: src, to: dst)), offset: Lavf63ABI.pktDuration)
                }
            }

            func writePacketToOutput(_ packet: UnsafeMutableRawPointer, inIdx: Int32, outIdx: Int32) {
                guard let inTB = inputTimeBases[inIdx],
                      let outStPtr = outStreams[Int(outIdx)] else { return }
                let outTB = outStPtr.loadRational(offset: Lavf63ABI.streamTimeBase)
                if inIdx == videoInputIndex, let bsf = bsfCtx {
                    let bsfTBOut = UnsafeRawPointer(bsf).loadRational(offset: Lavf63ABI.bsfTimeBaseOut)
                    if symbols.bsfSendPacket(bsf, packet) >= 0 {
                        while symbols.bsfReceivePacket(bsf, packet) >= 0 {
                            rescalePacket(packet, from: bsfTBOut, to: outTB)
                            packet.storeInt32(outIdx, offset: Lavf63ABI.pktStreamIndex)
                            packet.storeInt64(-1, offset: Lavf63ABI.pktPos)
                            if symbols.interleavedWriteFrame(activeOutCtx, packet) >= 0 {
                                wrotePackets += 1
                            }
                            symbols.packetUnref(packet)
                        }
                    }
                } else {
                    rescalePacket(packet, from: inTB, to: outTB)
                    packet.storeInt32(outIdx, offset: Lavf63ABI.pktStreamIndex)
                    packet.storeInt64(-1, offset: Lavf63ABI.pktPos)
                    if symbols.interleavedWriteFrame(activeOutCtx, packet) >= 0 {
                        wrotePackets += 1
                    }
                }
            }

            // 消费上一分片边界暂存的包
            if let carried = bufferedPacket {
                bufferedPacket = nil
                let inIdx = UnsafeRawPointer(carried).loadInt32(offset: Lavf63ABI.pktStreamIndex)
                if let outIdx = inputToOutputStream[inIdx] {
                    writePacketToOutput(carried, inIdx: inIdx, outIdx: outIdx)
                }
                var carriedVar: UnsafeMutableRawPointer? = carried
                symbols.packetFree(&carriedVar)
            }

            while !reachedEndOfSegment {
                let rc = symbols.readFrame(inCtx, pkt)
                if rc < 0 { break }
                let inIdx = UnsafeRawPointer(pkt).loadInt32(offset: Lavf63ABI.pktStreamIndex)
                guard let outIdx = inputToOutputStream[inIdx],
                      let inTB = inputTimeBases[inIdx] else {
                    symbols.packetUnref(pkt)
                    continue
                }
                let rawPTS = UnsafeRawPointer(pkt).loadInt64(offset: Lavf63ABI.pktPTS)
                let rawDTS = UnsafeRawPointer(pkt).loadInt64(offset: Lavf63ABI.pktDTS)
                let refTS = rawPTS != Lavf63ABI.avNoPTSValue ? rawPTS : rawDTS
                if refTS != Lavf63ABI.avNoPTSValue {
                    let pktSeconds = Double(refTS) * inTB.secondsFactor
                    let pktFlags = UnsafeRawPointer(pkt).loadInt32(offset: Lavf63ABI.pktFlags)
                    let isKeyframe = (pktFlags & Lavf63ABI.avPktFlagKey) != 0
                    // 在视频轨到达分片上限后的首个关键帧（或最多宽容 4s 覆盖超长 GOP）切分，确保每个分片可独立解码。
                    if inIdx == videoInputIndex && wrotePackets > 0 && ((pktSeconds >= segEnd && isKeyframe) || pktSeconds >= segEnd + 4.0) {
                        if let carry = symbols.packetAlloc() {
                            bufferedPacket = pkt
                            pktVar = carry
                        }
                        reachedEndOfSegment = true
                        break
                    }
                }
                writePacketToOutput(pkt, inIdx: inIdx, outIdx: outIdx)
                symbols.packetUnref(pkt)
            }

            // 先刷新交错缓存队列，再显式输出当前自定义 fMP4 分片（moof + mdat）
            _ = symbols.interleavedWriteFrame(activeOutCtx, nil)
            _ = symbols.writeFrame(activeOutCtx, nil)
            var rawBytes: UnsafeMutablePointer<UInt8>?
            let byteLen = symbols.closeDynBuf(pb, &rawBytes)
            UnsafeMutableRawPointer(activeOutCtx).storeRawPtr(nil, offset: Lavf63ABI.fmtPB)
            defer { if let rawBytes { symbols.avFree(UnsafeMutableRawPointer(rawBytes)) } }

            nextSequentialSegment = index + 1
            guard byteLen > 0, let rawBytes else { return Data() }
            let data = Data(bytes: rawBytes, count: Int(byteLen))

            // 轻量 LRU 缓存最近 4 个分片，吸收 AVPlayer 重复探测请求
            segmentCache[index] = data
            segmentCacheOrder.append(index)
            while segmentCacheOrder.count > 4 {
                let oldest = segmentCacheOrder.removeFirst()
                segmentCache.removeValue(forKey: oldest)
            }
            return data
        }
    }

    // MARK: - Loopback HTTP/1.1 Server

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: httpQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, !data.isEmpty,
                  let requestText = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else {
                self.sendHTTPResponse(connection, status: "400 Bad Request", contentType: "text/plain", body: Data())
                return
            }
            let method = String(parts[0]).uppercased()
            let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"

            if path == "/master.m3u8" {
                let payload = Data(self.renderPlaylistText().utf8)
                self.sendHTTPResponse(
                    connection,
                    status: "200 OK",
                    contentType: "application/vnd.apple.mpegurl",
                    body: method == "HEAD" ? Data() : payload,
                    declaredLength: payload.count
                )
            } else if path == "/init.mp4" {
                let payload = self.initSegmentData
                self.sendHTTPResponse(
                    connection,
                    status: "200 OK",
                    contentType: "video/mp4",
                    body: method == "HEAD" ? Data() : payload,
                    declaredLength: payload.count
                )
            } else if path.hasPrefix("/seg_"), path.hasSuffix(".m4s") {
                let idxStr = path.dropFirst(5).dropLast(4)
                if let idx = Int(idxStr), let payload = self.renderSegment(index: idx) {
                    self.sendHTTPResponse(
                        connection,
                        status: "200 OK",
                        contentType: "video/iso.segment",
                        body: method == "HEAD" ? Data() : payload,
                        declaredLength: payload.count
                    )
                } else {
                    self.sendHTTPResponse(connection, status: "404 Not Found", contentType: "text/plain", body: Data())
                }
            } else {
                self.sendHTTPResponse(connection, status: "404 Not Found", contentType: "text/plain", body: Data())
            }
        }
    }

    private func sendHTTPResponse(
        _ connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        declaredLength: Int? = nil
    ) {
        let len = declaredLength ?? body.count
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(len)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
