import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation
#if os(iOS) || os(tvOS)
import AVKit
import UIKit
#endif

public extension Notification.Name {
    /// 系统画中画启动完成时发出（`object` 为会话 `UUID`）：iOS / tvOS 端据此收起全屏播放页、恢复竖屏并露出影片详情页。
    static let orbirayPiPDidStart = Notification.Name("Orbiray.pip.didStart")
    /// 系统画中画请求恢复全屏播放器界面时发出（`object` 为会话 `UUID`）：iOS / tvOS 端立即恢复全屏播放层与横屏锁定。
    static let orbirayPiPRestoreUserInterface = Notification.Name("Orbiray.pip.restoreUserInterface")
    /// 用户直接关闭画中画小窗（未点放大恢复全屏）时发出（`object` 为会话 `UUID`）：彻底结束播放会话并停留在当前页面。
    static let orbirayPiPDidStopWithoutRestore = Notification.Name("Orbiray.pip.didStopWithoutRestore")
}

/// 画中画与后台小窗播放用户偏好。
public enum MPVPiPPreferences {
    public static let autoBackgroundPiPKey = "Orbiray.playback.autoBackgroundPiP"

    public static var isAutoBackgroundPiPEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoBackgroundPiPKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoBackgroundPiPKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoBackgroundPiPKey)
        }
    }
}

/// PiP 后台挂起判定策略（纯函数，便于三端与单元测试复验）。
public enum MPVPiPBackgroundPolicy {
    /// 仅在 MPV 内核处于非画中画普通切后台时才执行 `vid=no` 挂起；
    /// 若 MPV 已进入 CPU 软件渲染的 PiP 模式或系统 PiP 活跃，必须保持视频帧流向 `AVSampleBufferDisplayLayer`（零 Metal GPU 调用）。
    public static func shouldSuspendMPVVideoOnBackground(
        activeBackend: PlayerBackendType,
        isPiPActive: Bool,
        isPiPRenderModeActive: Bool
    ) -> Bool {
        activeBackend == .mpv && !isPiPActive && !isPiPRenderModeActive
    }
}

/// 源视频色彩空间描述：用于精确标注 `CVPixelBuffer` 的色域与传递函数，
/// 使 `AVSampleBufferDisplayLayer` 硬件管线准确还原 HDR10（PQ）、HLG、BT.2020 SDR、Display P3 与 SDR（BT.709 / BT.601）色彩。
public enum MPVPiPColorSpace: Equatable, Sendable {
    case sdr709
    case sdr601NTSC
    case sdr601PAL
    case sdr2020
    case displayP3
    case hdr10PQ
    case hdrHLG

    public static func from(primaries: String?, gamma: String?) -> MPVPiPColorSpace {
        let p = (primaries ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let g = (gamma ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if g == "pq" || g == "st2084" || g == "smpte2084" {
            return .hdr10PQ
        }
        if g == "hlg" || g == "arib-std-b67" {
            return .hdrHLG
        }
        if p == "bt.2020" {
            return .sdr2020
        }
        if p == "display-p3" || p == "dci-p3" || p == "p3-d65" {
            return .displayP3
        }
        if p == "bt.601-525" || p == "smpte-c" {
            return .sdr601NTSC
        }
        if p == "bt.601-625" || p == "ebu" {
            return .sdr601PAL
        }
        return .sdr709
    }

    var colorPrimariesAttachment: CFString {
        switch self {
        case .hdr10PQ, .hdrHLG, .sdr2020:
            return kCVImageBufferColorPrimaries_ITU_R_2020
        case .displayP3:
            return kCVImageBufferColorPrimaries_P3_D65
        case .sdr601NTSC:
            return kCVImageBufferColorPrimaries_SMPTE_C
        case .sdr601PAL:
            return kCVImageBufferColorPrimaries_EBU_3213
        case .sdr709:
            return kCVImageBufferColorPrimaries_ITU_R_709_2
        }
    }

    var transferFunctionAttachment: CFString {
        switch self {
        case .hdr10PQ:
            return kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case .hdrHLG:
            return kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case .displayP3:
            return kCVImageBufferTransferFunction_sRGB
        case .sdr709, .sdr601NTSC, .sdr601PAL, .sdr2020:
            return kCVImageBufferTransferFunction_ITU_R_709_2
        }
    }
}

/// 计算画中画软件渲染的安全偶数像素尺寸，匹配 iPhone 3× Retina 小窗分辨率以保证中英文字幕与视频画面锐利清晰。
public enum MPVPiPFrameGeometry {
    public static let minLongEdge: CGFloat = 320
    public static let maxLongEdge: CGFloat = 1280
    /// 1152px 长边（16:9 精确为 1152×648）：与 iPhone 3× Retina 放大态小窗（~384pt × 3）像素 1:1 匹配，
    /// 配合 `sws-fast=yes` + `fast-bilinear` 兼顾流畅度与极清 libass 中英文字幕锐度，会话期内锁定尺寸杜绝微抖动。
    public static let defaultLongEdge: CGFloat = 1152
    /// 预热占位帧仅用于向 AVKit 声明准确画幅比例，使用极轻量 160px 长边（~57KB）避免常驻占内存与主线程阻塞。
    public static let armingPlaceholderLongEdge: CGFloat = 160

    public static func targetRenderSize(
        aspectRatio: CGFloat,
        requestedMaxLongEdge: CGFloat = defaultLongEdge
    ) -> (width: Int, height: Int) {
        let safeAspect: CGFloat
        if aspectRatio.isFinite, aspectRatio > 0 {
            safeAspect = min(max(aspectRatio, 0.25), 4.0)
        } else {
            safeAspect = 16.0 / 9.0
        }
        let longEdge = min(max(requestedMaxLongEdge.isFinite ? requestedMaxLongEdge : defaultLongEdge, minLongEdge), maxLongEdge)

        let rawW: CGFloat
        let rawH: CGFloat
        if safeAspect >= 1.0 {
            rawW = longEdge
            rawH = longEdge / safeAspect
        } else {
            rawH = longEdge
            rawW = longEdge * safeAspect
        }

        let evenW = max(64, Int((rawW / 2.0).rounded()) * 2)
        let evenH = max(64, Int((rawH / 2.0).rounded()) * 2)
        return (evenW, evenH)
    }

    public static func armingPlaceholderSize(aspectRatio: CGFloat) -> (width: Int, height: Int) {
        let safeAspect: CGFloat = (aspectRatio.isFinite && aspectRatio > 0)
            ? min(max(aspectRatio, 0.25), 4.0)
            : (16.0 / 9.0)
        let edge = armingPlaceholderLongEdge
        let rawW = safeAspect >= 1.0 ? edge : edge * safeAspect
        let rawH = safeAspect >= 1.0 ? edge / safeAspect : edge
        return (max(32, Int((rawW / 2.0).rounded()) * 2), max(32, Int((rawH / 2.0).rounded()) * 2))
    }

    public static func targetRenderSize(
        aspectRatio: CGFloat,
        renderDimensions: CMVideoDimensions
    ) -> (width: Int, height: Int) {
        let requested = max(CGFloat(renderDimensions.width), CGFloat(renderDimensions.height))
        let edge = requested > 0 ? requested : defaultLongEdge
        return targetRenderSize(aspectRatio: aspectRatio, requestedMaxLongEdge: edge)
    }
}

/// 基于 IOSurface-backed `CVPixelBufferPool` 的零拷贝 BGRA → `CMSampleBuffer` 封装器：
/// - 缓存 `CMVideoFormatDescription` 避免每帧重建导致渲染层抖动；
/// - 精确传递源视频色彩空间（HDR10 PQ / HLG / BT.2020 SDR / Display P3 / SDR BT.709 / BT.601），不附加错误的 YCbCrMatrix；
/// - 预热占位帧使用单次极小 `CVPixelBufferCreate`（不常驻任何缓冲池，主线程耗时 <0.02ms）。
public final class MPVPiPPixelBufferRenderer: @unchecked Sendable {
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var cachedFormatDesc: CMVideoFormatDescription?
    private var cachedFormatWidth: Int = 0
    private var cachedFormatHeight: Int = 0
    private var cachedFormatColorSpace: MPVPiPColorSpace = .sdr709

    public init() {}

    public func resetPool() {
        lock.withLock {
            pool = nil
            poolWidth = 0
            poolHeight = 0
            cachedFormatDesc = nil
            cachedFormatWidth = 0
            cachedFormatHeight = 0
        }
    }

    public func dequeuePixelBuffer(
        width: Int,
        height: Int,
        colorSpace: MPVPiPColorSpace = .sdr709
    ) -> CVPixelBuffer? {
        let evenW = max(64, (width / 2) * 2)
        let evenH = max(64, (height / 2) * 2)
        let activePool: CVPixelBufferPool? = lock.withLock {
            if pool == nil || poolWidth != evenW || poolHeight != evenH {
                var newPool: CVPixelBufferPool?
                let poolAttrs: [CFString: Any] = [
                    kCVPixelBufferPoolMinimumBufferCountKey: 3
                ]
                let pixelAttrs: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey: evenW,
                    kCVPixelBufferHeightKey: evenH,
                    kCVPixelBufferBytesPerRowAlignmentKey: 64,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]
                ]
                let status = CVPixelBufferPoolCreate(
                    kCFAllocatorDefault,
                    poolAttrs as CFDictionary,
                    pixelAttrs as CFDictionary,
                    &newPool
                )
                guard status == kCVReturnSuccess, let newPool else {
                    return nil
                }
                pool = newPool
                poolWidth = evenW
                poolHeight = evenH
                cachedFormatDesc = nil
            }
            return pool
        }
        guard let activePool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let rc = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, activePool, &pixelBuffer)
        guard rc == kCVReturnSuccess, let pixelBuffer else { return nil }
        attachColorMetadata(colorSpace, to: pixelBuffer)
        return pixelBuffer
    }

    public func makeSampleBuffer(
        from pixelBuffer: CVPixelBuffer,
        colorSpace: MPVPiPColorSpace = .sdr709,
        presentationTime: CMTime,
        displayImmediately: Bool = true
    ) -> CMSampleBuffer? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        let formatDesc: CMVideoFormatDescription? = lock.withLock {
            if let existing = cachedFormatDesc,
               cachedFormatWidth == width,
               cachedFormatHeight == height,
               cachedFormatColorSpace == colorSpace {
                return existing
            }
            var created: CMVideoFormatDescription?
            let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            )
            guard fmtStatus == noErr, let created else { return nil }
            cachedFormatDesc = created
            cachedFormatWidth = width
            cachedFormatHeight = height
            cachedFormatColorSpace = colorSpace
            return created
        }
        guard let formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: presentationTime.isValid ? presentationTime : .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return nil }

        if displayImmediately,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    /// 生成单帧与视频画幅严格匹配的轻量黑色 IOSurface 预热帧（不创建常驻 BufferPool，仅约 ~57KB，主线程零卡顿），
    /// 使系统 `AVPictureInPictureController` 在切后台或首击画中画前即具备 `isPictureInPicturePossible == true` 与正确小窗宽高比。
    public func makeArmingSampleBuffer(
        aspectRatio: CGFloat,
        colorSpace: MPVPiPColorSpace = .sdr709,
        presentationTime: CMTime = .zero
    ) -> CMSampleBuffer? {
        let dims = MPVPiPFrameGeometry.armingPlaceholderSize(aspectRatio: aspectRatio)
        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferBytesPerRowAlignmentKey: 64
        ]
        var pixelBuffer: CVPixelBuffer?
        let rc = CVPixelBufferCreate(
            kCFAllocatorDefault,
            dims.width,
            dims.height,
            kCVPixelFormatType_32BGRA,
            pixelAttrs as CFDictionary,
            &pixelBuffer
        )
        guard rc == kCVReturnSuccess, let pb = pixelBuffer else { return nil }
        attachColorMetadata(colorSpace, to: pb)

        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let height = CVPixelBufferGetHeight(pb)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let opaqueBlackBGRA: UInt32 = 0xFF00_0000 // Little-endian BGRA = (0, 0, 0, 255)
            for row in 0..<height {
                let rowPtr = base.advanced(by: row * bytesPerRow).assumingMemoryBound(to: UInt32.self)
                for col in 0..<dims.width {
                    rowPtr[col] = opaqueBlackBGRA
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return makeSampleBuffer(from: pb, colorSpace: colorSpace, presentationTime: presentationTime, displayImmediately: true)
    }

    private func attachColorMetadata(_ colorSpace: MPVPiPColorSpace, to pixelBuffer: CVPixelBuffer) {
        // BGRA 为 RGB 像素格式，仅标注色域与传递函数（不附加 YCbCrMatrix，避免色彩矩阵被二次误用）。
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            colorSpace.colorPrimariesAttachment,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            colorSpace.transferFunctionAttachment,
            .shouldPropagate
        )
    }
}

#if os(iOS) || os(tvOS)

/// 专用于 iOS / tvOS 画中画的 libmpv CPU 软件渲染会话（`vo=libmpv` + `MPV_RENDER_API_TYPE_SW`）：
/// - 全程在后台串行队列以 `fast-bilinear` 渲染到锁定 3× Retina 匹配分辨率的 IOSurface-backed `bgr0` 帧（完整包含 ASS/SRT/PGS 字幕）；
/// - 零 Metal GPU 命令提交（100% iOS 后台安全），严格遵守 libmpv `render.h` 的 `SKIP_RENDERING` 与 `report_swap` 契约；
/// - 通过 `DispatchSpecificKey` 彻底杜绝 `deinit` 在 `renderQueue` 上触发重入 `dispatch_sync` 崩溃。
internal final class MPVPiPRenderSession: @unchecked Sendable {
    private static let renderQueueKey = DispatchSpecificKey<UInt8>()

    private let symbols: LibMPVDynamicSymbols
    private var renderContext: OpaquePointer?
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private let controlTimebase: CMTimebase?
    private let pixelRenderer = MPVPiPPixelBufferRenderer()
    private let renderQueue: DispatchQueue
    private let lock = NSLock()

    private var isInvalidated = false
    private var renderPending = false
    private var didDeliverFirstFrame = false
    private var lastRenderUptime: TimeInterval = 0
    private let targetWidth: Int
    private let targetHeight: Int
    private var colorSpace: MPVPiPColorSpace
    private let onFirstFrameRendered: (@Sendable () -> Void)?
    /// 仅针对 50/60fps 高帧率视频限制上限在 ~30fps 以保护后台能效核；23.976/24/25/30fps 视频零人为延迟，完全跟随音画同步节拍。
    private let minFrameInterval: TimeInterval

    init?(
        mpvHandle: OpaquePointer,
        symbols: LibMPVDynamicSymbols,
        displayLayer: AVSampleBufferDisplayLayer,
        controlTimebase: CMTimebase?,
        aspectRatio: CGFloat,
        colorSpace: MPVPiPColorSpace,
        sourceFPS: Double,
        onFirstFrameRendered: (@Sendable () -> Void)? = nil
    ) {
        guard let fnCreate = symbols.renderContextCreate,
              symbols.renderContextRender != nil,
              symbols.renderContextUpdate != nil,
              symbols.renderContextFree != nil,
              let fnSetCallback = symbols.renderContextSetUpdateCallback else {
            return nil
        }

        let dims = MPVPiPFrameGeometry.targetRenderSize(
            aspectRatio: aspectRatio,
            requestedMaxLongEdge: MPVPiPFrameGeometry.defaultLongEdge
        )
        let queue = DispatchQueue(label: "com.orbiray.mpv-pip-render", qos: .userInteractive)
        queue.setSpecific(key: Self.renderQueueKey, value: 1)

        self.symbols = symbols
        self.displayLayer = displayLayer
        self.controlTimebase = controlTimebase
        self.renderQueue = queue
        self.targetWidth = dims.width
        self.targetHeight = dims.height
        self.colorSpace = colorSpace
        self.onFirstFrameRendered = onFirstFrameRendered
        self.minFrameInterval = sourceFPS > 34.0 ? (1.0 / 30.0) : 0.0

        var created: OpaquePointer?
        var apiType = Array("sw".utf8CString)
        let rc: Int32 = apiType.withUnsafeMutableBufferPointer { apiBuf in
            var params = [
                MPVRenderParamRaw(type: 1, data: UnsafeMutableRawPointer(apiBuf.baseAddress)), // MPV_RENDER_PARAM_API_TYPE
                MPVRenderParamRaw(type: 0, data: nil)
            ]
            return params.withUnsafeMutableBytes { buf in
                fnCreate(&created, mpvHandle, buf.baseAddress)
            }
        }
        guard rc >= 0, let created else {
            return nil
        }
        self.renderContext = created

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        fnSetCallback(created, { ctxPtr in
            guard let ctxPtr else { return }
            let session = Unmanaged<MPVPiPRenderSession>.fromOpaque(ctxPtr).takeUnretainedValue()
            session.signalFrameUpdate(force: false)
        }, selfPtr)
    }

    deinit {
        invalidateAndFreeSync()
    }

    func updateColorSpace(_ next: MPVPiPColorSpace) {
        let changed: Bool = lock.withLock {
            guard !isInvalidated, colorSpace != next else { return false }
            colorSpace = next
            return true
        }
        if changed {
            signalFrameUpdate(force: true)
        }
    }

    func signalFrameUpdate(force: Bool) {
        let shouldDispatch: Bool = lock.withLock {
            guard !isInvalidated else { return false }
            if renderPending && !force { return false }
            renderPending = true
            return true
        }
        guard shouldDispatch else { return }
        renderQueue.async { [weak self] in
            self?.drainRender(force: force)
        }
    }

    /// 同步安全销毁渲染上下文：先注销 libmpv 更新回调，再在串行渲染队列内调用 `mpv_render_context_free`；
    /// 若已在 `renderQueue` 内部（例如 `deinit` 在最后一个异步块释放时触发）则原地释放，绝不发生 `dispatch_sync` 重入死锁。
    func invalidateAndFreeSync() {
        let state: (shouldFree: Bool, contextToDetach: OpaquePointer?) = lock.withLock {
            let wasAlreadyInvalidated = isInvalidated
            isInvalidated = true
            let ctx = renderContext
            return (!wasAlreadyInvalidated || ctx != nil, wasAlreadyInvalidated ? nil : ctx)
        }
        guard state.shouldFree else { return }
        if let contextToDetach = state.contextToDetach,
           let fnSetCallback = symbols.renderContextSetUpdateCallback {
            fnSetCallback(contextToDetach, nil, nil)
        }
        let freeBlock = {
            let rctx: OpaquePointer? = self.lock.withLock {
                let current = self.renderContext
                self.renderContext = nil
                return current
            }
            if let rctx {
                self.symbols.renderContextFree?(rctx)
            }
            self.pixelRenderer.resetPool()
        }
        if DispatchQueue.getSpecific(key: Self.renderQueueKey) != nil {
            freeBlock()
        } else {
            renderQueue.sync(execute: freeBlock)
        }
    }

    private func skipFrame(_ rctx: OpaquePointer, fnRender: LibMPVDynamicSymbols.FnRenderContextRender) {
        var blockForTargetTime: Int32 = 0
        var skip: Int32 = 1
        withUnsafeMutablePointer(to: &blockForTargetTime) { blockPtr in
            withUnsafeMutablePointer(to: &skip) { skipPtr in
                var params = [
                    MPVRenderParamRaw(type: 12, data: UnsafeMutableRawPointer(blockPtr)), // MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME
                    MPVRenderParamRaw(type: 13, data: UnsafeMutableRawPointer(skipPtr)),  // MPV_RENDER_PARAM_SKIP_RENDERING
                    MPVRenderParamRaw(type: 0, data: nil)
                ]
                _ = params.withUnsafeMutableBytes { buf in
                    fnRender(rctx, buf.baseAddress)
                }
            }
        }
        symbols.renderContextReportSwap?(rctx)
    }

    private func drainRender(force: Bool) {
        let state: (invalid: Bool, skipForRateCap: Bool, activeColor: MPVPiPColorSpace, rctx: OpaquePointer?) = lock.withLock {
            renderPending = false
            guard !isInvalidated, let ctx = renderContext else { return (true, false, colorSpace, nil) }
            if !force && minFrameInterval > 0 {
                let elapsed = ProcessInfo.processInfo.systemUptime - lastRenderUptime
                if elapsed < minFrameInterval * 0.85 {
                    return (false, true, colorSpace, ctx)
                }
            }
            return (false, false, colorSpace, ctx)
        }
        if state.invalid { return }

        guard let rctx = state.rctx,
              let layer = displayLayer,
              let fnUpdate = symbols.renderContextUpdate,
              let fnRender = symbols.renderContextRender else {
            return
        }

        let flags = fnUpdate(rctx)
        // MPV_RENDER_UPDATE_FRAME == 1
        if !force && (flags & 1) == 0 {
            return
        }
        if state.skipForRateCap {
            skipFrame(rctx, fnRender: fnRender)
            return
        }

        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        guard renderer.isReadyForMoreMediaData else {
            if (flags & 1) != 0 {
                skipFrame(rctx, fnRender: fnRender)
            }
            return
        }

        guard let pixelBuffer = pixelRenderer.dequeuePixelBuffer(
            width: targetWidth,
            height: targetHeight,
            colorSpace: state.activeColor
        ) else {
            if (flags & 1) != 0 {
                skipFrame(rctx, fnRender: fnRender)
            }
            return
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let renderOK: Bool
        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
            var blockForTargetTime: Int32 = 0 // MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME = 0
            var sizeParam: [Int32] = [Int32(targetWidth), Int32(targetHeight)]
            // libmpv 软件字幕合成（mp_draw_sub_bitmaps）仅在无 alpha 通道的 bgr0/rgb0 上绘制字幕，
            // bgr0 字节序与 kCVPixelFormatType_32BGRA 完全一致，配合 isOpaque=true 零损耗渲染全部 ASS/SRT/PGS 字幕。
            var formatParam = Array("bgr0".utf8CString)
            var strideParam: Int = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let rc: Int32 = withUnsafeMutablePointer(to: &blockForTargetTime) { blockPtr in
                sizeParam.withUnsafeMutableBufferPointer { szBuf in
                    formatParam.withUnsafeMutableBufferPointer { fmtBuf in
                        withUnsafeMutablePointer(to: &strideParam) { stridePtr in
                            var params = [
                                MPVRenderParamRaw(type: 12, data: UnsafeMutableRawPointer(blockPtr)), // MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME
                                MPVRenderParamRaw(type: 17, data: UnsafeMutableRawPointer(szBuf.baseAddress)), // MPV_RENDER_PARAM_SW_SIZE
                                MPVRenderParamRaw(type: 18, data: UnsafeMutableRawPointer(fmtBuf.baseAddress)), // MPV_RENDER_PARAM_SW_FORMAT
                                MPVRenderParamRaw(type: 19, data: UnsafeMutableRawPointer(stridePtr)), // MPV_RENDER_PARAM_SW_STRIDE
                                MPVRenderParamRaw(type: 20, data: baseAddress), // MPV_RENDER_PARAM_SW_POINTER
                                MPVRenderParamRaw(type: 0, data: nil)
                            ]
                            return params.withUnsafeMutableBytes { buf in
                                fnRender(rctx, buf.baseAddress)
                            }
                        }
                    }
                }
            }
            symbols.renderContextReportSwap?(rctx)
            renderOK = rc >= 0
        } else {
            renderOK = false
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        guard renderOK else { return }
        lock.withLock {
            lastRenderUptime = ProcessInfo.processInfo.systemUptime
        }

        let pts: CMTime
        if let tb = controlTimebase {
            pts = CMTimebaseGetTime(tb)
        } else {
            pts = CMClockGetTime(CMClockGetHostTimeClock())
        }

        guard let sampleBuffer = pixelRenderer.makeSampleBuffer(
            from: pixelBuffer,
            colorSpace: state.activeColor,
            presentationTime: pts,
            displayImmediately: true
        ) else {
            return
        }

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        renderer.enqueue(sampleBuffer)
        let shouldFireFirstFrame: Bool = lock.withLock {
            guard !didDeliverFirstFrame else { return false }
            didDeliverFirstFrame = true
            return true
        }
        if shouldFireFirstFrame {
            onFirstFrameRendered?()
        }
    }
}

/// 统一 iOS / tvOS 画中画协调器：
/// - 同时支持 `AVPlayer`（`AVPlayerLayer`）与 `MPV`（`AVSampleBufferDisplayLayer` + CPU 软渲染零 Metal 管线）；
/// - 直接通过 Combine 订阅控制器状态，即使 App 处于后台（SwiftUI `.onChange` 挂起）仍实时同步锁屏/耳机播控到 PiP 进度条与按钮；
/// - 所有 PiP 生命周期通知均附带 `sessionID`，彻底杜绝多窗口串扰与切集/换片时的过期通知误杀。
@MainActor
public final class ApplePictureInPictureCoordinator: NSObject,
    AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate
{
    private enum SourceKind: Equatable {
        case avPlayer(ObjectIdentifier)
        case mpv(ObjectIdentifier)
    }

    private struct PlaybackSnapshot {
        var currentTime: Double = 0
        var duration: Double = 0
        var rate: Float = 1.0
        var isPlaying: Bool = false
    }

    private final class LockedPlaybackSnapshot: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = PlaybackSnapshot()

        func set(_ next: PlaybackSnapshot) {
            lock.withLock { storage = next }
        }

        func get() -> PlaybackSnapshot {
            lock.withLock { storage }
        }
    }

    public let sessionID: UUID?
    private weak var controller: PlayerSessionController?
    private var pipController: AVPictureInPictureController?
    private var activeSource: SourceKind?
    private weak var boundMPVLayer: AVSampleBufferDisplayLayer?
    private var controlTimebase: CMTimebase?
    private let armingRenderer = MPVPiPPixelBufferRenderer()
    private var cancellables = Set<AnyCancellable>()

    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipActiveObservation: NSKeyValueObservation?
    private var pipDelayedStartTask: Task<Void, Never>?
    private var pipPendingTimeoutTask: Task<Void, Never>?
    private var pipRestoreArmingTask: Task<Void, Never>?
    private var pipPendingStart = false
    private var isRestoringUI = false
    private var isInvalidating = false
    private var isInRestoreCrossfade = false
    private var lastAutoStartEnabled = false
    private var lastArmedAspect: CGFloat = 0
    private var lastSyncedPlayingState: Bool?
    private var lastSyncedRate: Float = -1
    private var lastSyncedDuration: Double = -1

    private nonisolated let playbackSnapshotBox = LockedPlaybackSnapshot()

    public init(controller: PlayerSessionController, sessionID: UUID? = nil) {
        self.controller = controller
        self.sessionID = sessionID
        super.init()
        bindBackgroundSafeSubscriptions(to: controller)
    }

    private func bindBackgroundSafeSubscriptions(to controller: PlayerSessionController) {
        // Combine 订阅在 iOS 后台依旧活跃；经主队列投递以确保读取到 @Published didSet 后的最新状态。
        Publishers.Merge3(
            controller.$state.map { _ in () },
            controller.$duration.map { _ in () },
            controller.$playbackRate.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            guard let self, !self.isInvalidating else { return }
            self.sync(autoStartEnabled: self.lastAutoStartEnabled)
        }
        .store(in: &cancellables)

        controller.$currentTime
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.isInvalidating else { return }
                self.syncTimeIfDrifted()
            }
            .store(in: &cancellables)
    }

    /// 根据当前活跃内核、渲染层、播放状态与自动后台画中画开关，预热并同步系统 `AVPictureInPictureController`。
    public func sync(autoStartEnabled: Bool) {
        lastAutoStartEnabled = autoStartEnabled
        guard !isInvalidating, let controller else {
            return
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            invalidate()
            return
        }

        updatePlaybackSnapshot(from: controller)

        let desiredSource: SourceKind?
        switch controller.activeBackendType {
        case .avPlayer:
            if let layer = controller.avBackend.displayLayer {
                desiredSource = .avPlayer(ObjectIdentifier(layer))
            } else {
                desiredSource = nil
            }
        case .mpv:
            if let layer = controller.mpvBackend.pipDisplayLayer {
                desiredSource = .mpv(ObjectIdentifier(layer))
            } else {
                desiredSource = nil
            }
        }

        guard let desiredSource else {
            if !controller.isPictureInPictureActive {
                teardownControllerOnly()
            }
            return
        }

        if activeSource != desiredSource || pipController == nil {
            let wasActivePiP = (pipController?.isPictureInPictureActive == true) || controller.isPictureInPictureActive
            teardownControllerOnly()
            if wasActivePiP {
                // 内核在 PiP 期间发生切换（如 AVPlayer -> MPV 加载外挂字幕）：安全恢复全屏前台展示新内核，避免被困在隐藏层。
                controller.isPictureInPictureActive = false
                NotificationCenter.default.post(name: .orbirayPiPRestoreUserInterface, object: sessionID)
            }
            switch controller.activeBackendType {
            case .avPlayer:
                if let layer = controller.avBackend.displayLayer {
                    configureForAVPlayer(layer: layer)
                }
            case .mpv:
                if let layer = controller.mpvBackend.pipDisplayLayer {
                    configureForMPV(layer: layer, controller: controller)
                }
            }
        }

        if controller.activeBackendType == .mpv {
            if let layer = controller.mpvBackend.pipDisplayLayer {
                let aspect = controller.mpvBackend.sourceAspectRatio ?? (16.0 / 9.0)
                if !controller.mpvBackend.isPiPRenderModeActive && !isInRestoreCrossfade {
                    let renderer = layer.sampleBufferRenderer
                    if abs(aspect - lastArmedAspect) > 0.01
                        || renderer.status == .failed
                        || renderer.requiresFlushToResumeDecoding {
                        enqueueArmingFrame(on: layer, aspectRatio: aspect, colorSpace: controller.mpvBackend.sourceColorSpace)
                    }
                }
                if pipController?.isPictureInPictureActive == true,
                   controller.isPictureInPictureActive,
                   !controller.mpvBackend.isPiPRenderModeActive,
                   (controller.state == .playing || controller.state == .ready || controller.state == .paused) {
                    _ = controller.mpvBackend.enterPiPSoftwareRenderMode()
                }
            }
            syncMPVTimebaseIfChanged(from: controller, forceInvalidate: false)
        }

        #if os(iOS)
        if let pip = pipController {
            let shouldAutoStart = autoStartEnabled
                && (controller.state.isPlaying || controller.state == .buffering)
            if pip.canStartPictureInPictureAutomaticallyFromInline != shouldAutoStart {
                pip.canStartPictureInPictureAutomaticallyFromInline = shouldAutoStart
            }
        }
        #endif
    }

    /// 播放过程中仅在进度出现明显偏差（外部拖动/跳转 > 1.5s）时同步 `CMTimebase`，避免稳态播放中触发无效刷新引起小窗抖动。
    public func syncTimeIfDrifted() {
        guard !isInvalidating, let controller else { return }
        updatePlaybackSnapshot(from: controller)
        guard case .mpv = activeSource, let tb = controlTimebase else { return }
        let current = max(0, controller.currentTime.isFinite ? controller.currentTime : 0)
        let tbTime = CMTimebaseGetTime(tb)
        if !tbTime.isValid || abs(tbTime.seconds - current) > 1.5 {
            CMTimebaseSetTime(tb, time: CMTime(seconds: current, preferredTimescale: 600))
            pipController?.invalidatePlaybackState()
        }
    }

    /// 手动开启或关闭画中画（支持 AVPlayer 与 MPV 全内核）。返回提示文案时表示当前不可用。
    @discardableResult
    public func togglePiP(autoStartEnabled: Bool) -> String? {
        guard !isInvalidating, let controller else { return nil }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            return "当前设备不支持画中画"
        }

        PlaybackAudioSession.activateForMoviePlayback()
        sync(autoStartEnabled: autoStartEnabled)

        guard let pip = pipController else {
            return "画中画表面尚未就绪，请稍后重试"
        }

        if pip.isPictureInPictureActive {
            cancelPendingStart()
            isRestoringUI = true
            NotificationCenter.default.post(name: .orbirayPiPRestoreUserInterface, object: sessionID)
            pip.stopPictureInPicture()
            return nil
        }

        if controller.activeBackendType == .mpv, let layer = controller.mpvBackend.pipDisplayLayer {
            let aspect = controller.mpvBackend.sourceAspectRatio ?? (16.0 / 9.0)
            if !controller.mpvBackend.isPiPRenderModeActive && !isInRestoreCrossfade {
                enqueueArmingFrame(on: layer, aspectRatio: aspect, colorSpace: controller.mpvBackend.sourceColorSpace)
            }
            syncMPVTimebaseIfChanged(from: controller, forceInvalidate: true)

            if pip.isPictureInPicturePossible {
                cancelPendingStart()
                startMPVPiPWithSmoothPrewarm(pip: pip, controller: controller)
                return nil
            }
        }

        if pip.isPictureInPicturePossible {
            cancelPendingStart()
            pip.startPictureInPicture()
            return nil
        }

        // 未就绪时绝不提前切入 MPV 软渲染；仅等待系统就绪并在 2.5s 超时后自动取消，防止卡死。
        cancelPendingStart()
        pipPendingStart = true
        pipPossibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      !self.isInvalidating,
                      self.pipPendingStart,
                      self.pipController === ctrl,
                      ctrl.isPictureInPicturePossible,
                      let controller = self.controller else {
                    return
                }
                self.cancelPendingStart()
                if controller.activeBackendType == .mpv {
                    self.startMPVPiPWithSmoothPrewarm(pip: ctrl, controller: controller)
                } else {
                    ctrl.startPictureInPicture()
                }
            }
        }
        pipPendingTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, self.pipPendingStart else { return }
            self.cancelPendingStart()
        }
        return nil
    }

    private func startMPVPiPWithSmoothPrewarm(pip: AVPictureInPictureController, controller: PlayerSessionController) {
        if !controller.mpvBackend.isPiPRenderModeActive {
            _ = controller.mpvBackend.enterPiPSoftwareRenderMode()
        }
        pipDelayedStartTask?.cancel()
        pipDelayedStartTask = Task { @MainActor [weak self, weak pip] in
            // 提前 65ms 在后台队列产出带字幕的首帧真画面，再发起缩窗动画实现零闪黑过渡。
            try? await Task.sleep(for: .milliseconds(65))
            guard let self,
                  !Task.isCancelled,
                  !self.isInvalidating,
                  let pip,
                  self.pipController === pip,
                  let controller = self.controller else {
                return
            }
            if !pip.isPictureInPictureActive {
                if pip.isPictureInPicturePossible {
                    pip.startPictureInPicture()
                    // 兜底：若 600ms 后系统仍未实际进入 PiP（且未触发错误回调），回滚恢复前台 gpu-next，绝不卡在软渲染态。
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled,
                          !self.isInvalidating,
                          self.pipController === pip,
                          !pip.isPictureInPictureActive,
                          !controller.isPictureInPictureActive,
                          controller.mpvBackend.isPiPRenderModeActive else { return }
                    #if os(iOS)
                    let isBg = UIApplication.shared.applicationState == .background
                    #else
                    let isBg = false
                    #endif
                    controller.mpvBackend.exitPiPSoftwareRenderMode(isAppInBackground: isBg)
                } else if controller.mpvBackend.isPiPRenderModeActive {
                    #if os(iOS)
                    let isBg = UIApplication.shared.applicationState == .background
                    #else
                    let isBg = false
                    #endif
                    controller.mpvBackend.exitPiPSoftwareRenderMode(isAppInBackground: isBg)
                }
            }
        }
    }

    /// 退出播放页时彻底清理画中画与 MPV 软渲染会话。
    public func invalidate() {
        isInvalidating = true
        cancellables.removeAll()
        cancelPendingStart()
        pipRestoreArmingTask?.cancel()
        pipRestoreArmingTask = nil
        isInRestoreCrossfade = false
        if let controller, controller.mpvBackend.isPiPRenderModeActive {
            // 会话正在销毁，跳过前台 MoltenVK 重建，防止向正在释放的 CAMetalLayer 绑定 wid。
            controller.mpvBackend.exitPiPSoftwareRenderMode(isAppInBackground: true)
        }
        teardownControllerOnly()
        armingRenderer.resetPool()
        controller?.isPictureInPictureActive = false
    }

    // MARK: - Setup Helpers

    private func configureForAVPlayer(layer: AVPlayerLayer) {
        guard let created = AVPictureInPictureController(playerLayer: layer) else { return }
        created.delegate = self
        pipController = created
        activeSource = .avPlayer(ObjectIdentifier(layer))
        boundMPVLayer = nil
        installActiveObserver(on: created)
    }

    private func configureForMPV(layer: AVSampleBufferDisplayLayer, controller: PlayerSessionController) {
        ensureControlTimebase(on: layer, controller: controller)
        let aspect = controller.mpvBackend.sourceAspectRatio ?? (16.0 / 9.0)
        enqueueArmingFrame(on: layer, aspectRatio: aspect, colorSpace: controller.mpvBackend.sourceColorSpace)

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let created = AVPictureInPictureController(contentSource: source)
        created.delegate = self
        pipController = created
        activeSource = .mpv(ObjectIdentifier(layer))
        boundMPVLayer = layer
        installActiveObserver(on: created)
        created.invalidatePlaybackState()
    }

    private func installActiveObserver(on pip: AVPictureInPictureController) {
        pipActiveObservation?.invalidate()
        pipActiveObservation = pip.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak self] ctrl, _ in
            let active = ctrl.isPictureInPictureActive
            Task { @MainActor [weak self] in
                guard let self, !self.isInvalidating, self.pipController === ctrl else { return }
                self.controller?.isPictureInPictureActive = active
            }
        }
    }

    private func ensureControlTimebase(on layer: AVSampleBufferDisplayLayer, controller: PlayerSessionController) {
        if let existing = layer.controlTimebase {
            controlTimebase = existing
        } else {
            var tb: CMTimebase?
            if CMTimebaseCreateWithSourceClock(
                allocator: kCFAllocatorDefault,
                sourceClock: CMClockGetHostTimeClock(),
                timebaseOut: &tb
            ) == noErr, let tb {
                layer.controlTimebase = tb
                controlTimebase = tb
            }
        }
        syncMPVTimebaseIfChanged(from: controller, forceInvalidate: true)
    }

    private func enqueueArmingFrame(
        on layer: AVSampleBufferDisplayLayer,
        aspectRatio: CGFloat,
        colorSpace: MPVPiPColorSpace
    ) {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        let pts = controlTimebase.map { CMTimebaseGetTime($0) } ?? .zero
        if let sb = armingRenderer.makeArmingSampleBuffer(
            aspectRatio: aspectRatio,
            colorSpace: colorSpace,
            presentationTime: pts
        ) {
            renderer.enqueue(sb)
            lastArmedAspect = aspectRatio
        }
    }

    private func syncMPVTimebaseIfChanged(from controller: PlayerSessionController, forceInvalidate: Bool) {
        let playing = controller.state.isPlaying
        let rate = controller.playbackRate
        let duration = controller.duration
        let stateChanged = forceInvalidate
            || lastSyncedPlayingState != playing
            || abs(lastSyncedRate - rate) > 0.01
            || abs(lastSyncedDuration - duration) > 0.5

        if let tb = controlTimebase {
            let current = max(0, controller.currentTime.isFinite ? controller.currentTime : 0)
            let currentTBTime = CMTimebaseGetTime(tb)
            if forceInvalidate || !currentTBTime.isValid || abs(currentTBTime.seconds - current) > 1.5 {
                CMTimebaseSetTime(tb, time: CMTime(seconds: current, preferredTimescale: 600))
            }
            let targetRate = playing ? Double(rate) : 0.0
            if abs(CMTimebaseGetRate(tb) - targetRate) > 0.01 {
                CMTimebaseSetRate(tb, rate: targetRate)
            }
        }

        if stateChanged {
            lastSyncedPlayingState = playing
            lastSyncedRate = rate
            lastSyncedDuration = duration
            if case .mpv = activeSource {
                pipController?.invalidatePlaybackState()
            }
        }
    }

    private func updatePlaybackSnapshot(from controller: PlayerSessionController) {
        playbackSnapshotBox.set(
            PlaybackSnapshot(
                currentTime: max(0, controller.currentTime.isFinite ? controller.currentTime : 0),
                duration: max(0, controller.duration.isFinite ? controller.duration : 0),
                rate: controller.playbackRate,
                isPlaying: controller.state.isPlaying
            )
        )
    }

    private func cancelPendingStart() {
        pipPendingStart = false
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipDelayedStartTask?.cancel()
        pipDelayedStartTask = nil
        pipPendingTimeoutTask?.cancel()
        pipPendingTimeoutTask = nil
    }

    private func teardownControllerOnly() {
        cancelPendingStart()
        pipRestoreArmingTask?.cancel()
        pipRestoreArmingTask = nil
        isInRestoreCrossfade = false
        pipActiveObservation?.invalidate()
        pipActiveObservation = nil
        if let pip = pipController {
            pip.delegate = nil
            if pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            }
        }
        pipController = nil
        activeSource = nil
        boundMPVLayer = nil
        lastArmedAspect = 0
        lastSyncedPlayingState = nil
        lastSyncedRate = -1
        lastSyncedDuration = -1
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated public func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let perform = { @MainActor [weak self] in
            guard let self, !self.isInvalidating, let controller = self.controller else { return }
            self.isRestoringUI = false
            self.isInRestoreCrossfade = false
            self.pipRestoreArmingTask?.cancel()
            self.pipRestoreArmingTask = nil
            PlaybackAudioSession.activateForMoviePlayback()
            if controller.activeBackendType == .mpv {
                self.syncMPVTimebaseIfChanged(from: controller, forceInvalidate: true)
                _ = controller.mpvBackend.enterPiPSoftwareRenderMode()
            }
            controller.isPictureInPictureActive = true
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { perform() }
        } else {
            Task { @MainActor in perform() }
        }
    }

    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidating, let controller = self.controller else { return }
            controller.isPictureInPictureActive = true
            if controller.activeBackendType == .mpv {
                self.syncMPVTimebaseIfChanged(from: controller, forceInvalidate: true)
            }
            NotificationCenter.default.post(name: .orbirayPiPDidStart, object: self.sessionID)
        }
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidating, let controller = self.controller else { return }
            controller.isPictureInPictureActive = false
            if controller.mpvBackend.isPiPRenderModeActive {
                #if os(iOS)
                let isBg = UIApplication.shared.applicationState == .background && !self.isRestoringUI
                #else
                let isBg = false
                #endif
                controller.mpvBackend.exitPiPSoftwareRenderMode(isAppInBackground: isBg)
            }
        }
    }

    nonisolated public func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        // 延后到 didStopPictureInPicture 再统一切回 gpu-next，避免退场动画闪黑
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidating, let controller = self.controller else { return }
            controller.isPictureInPictureActive = false
            let restoring = self.isRestoringUI
            self.isRestoringUI = false
            let willCloseSession = !restoring
            if controller.mpvBackend.isPiPRenderModeActive {
                #if os(iOS)
                let isBg = (UIApplication.shared.applicationState == .background && !restoring) || willCloseSession
                #else
                let isBg = willCloseSession
                #endif
                // 直接点 X 关闭小窗时（willCloseSession == true）跳过前台 MoltenVK 重建，避免向即将释放的 CAMetalLayer 绑定 wid。
                controller.mpvBackend.exitPiPSoftwareRenderMode(isAppInBackground: isBg)
            }
            if willCloseSession {
                controller.pause()
                NotificationCenter.default.post(name: .orbirayPiPDidStopWithoutRestore, object: self.sessionID)
            } else {
                // 等待前台 gpu-next 首帧稳定淡入覆盖后再悄悄刷新底层占位帧，期间禁止 sync() 覆盖 pipDisplayLayer。
                self.isInRestoreCrossfade = true
                self.pipRestoreArmingTask?.cancel()
                self.pipRestoreArmingTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(550))
                    guard let self, !Task.isCancelled, !self.isInvalidating else { return }
                    self.isInRestoreCrossfade = false
                    guard let controller = self.controller,
                          !controller.isPictureInPictureActive,
                          !controller.mpvBackend.isPiPRenderModeActive,
                          controller.activeBackendType == .mpv,
                          let layer = controller.mpvBackend.pipDisplayLayer else { return }
                    let aspect = controller.mpvBackend.sourceAspectRatio ?? (16.0 / 9.0)
                    self.enqueueArmingFrame(on: layer, aspectRatio: aspect, colorSpace: controller.mpvBackend.sourceColorSpace)
                }
            }
        }
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidating else {
                completionHandler(false)
                return
            }
            self.isRestoringUI = true
            NotificationCenter.default.post(name: .orbirayPiPRestoreUserInterface, object: self.sessionID)
            // 留出 1 帧让 SwiftUI 将全屏播放层恢复至前景可见，再由 AVKit 执行 120Hz 放大归位动画。
            try? await Task.sleep(for: .milliseconds(20))
            completionHandler(true)
        }
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidating, let controller = self.controller else { return }
            if playing {
                controller.play()
            } else {
                controller.pause()
            }
            self.updatePlaybackSnapshot(from: controller)
            self.syncMPVTimebaseIfChanged(from: controller, forceInvalidate: true)
        }
    }

    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        let snap = playbackSnapshotBox.get()
        guard snap.duration > 0, snap.duration.isFinite else {
            return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
        return CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: snap.duration, preferredTimescale: 600)
        )
    }

    nonisolated public func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        !playbackSnapshotBox.get().isPlaying
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        // 保持 3× Retina 匹配软渲染尺寸锁定不变，由 CoreAnimation 硬件缩放，彻底杜绝微抖动。
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        let delta = skipInterval.seconds
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidating, let controller = self.controller else {
                completionHandler()
                return
            }
            if delta.isFinite && abs(delta) > 0.01 {
                controller.seekBy(delta: delta, exact: false)
            }
            self.updatePlaybackSnapshot(from: controller)
            self.syncMPVTimebaseIfChanged(from: controller, forceInvalidate: true)
            controller.mpvBackend.kickPiPRenderFrame()
            completionHandler()
        }
    }
}
#endif
