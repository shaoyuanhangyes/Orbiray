import Foundation
import AVFoundation
import CoreGraphics

/// NAS / 远端流断线重连策略：限次、指数退避、取消即停、鉴权错误不重试、按进度续播。
public struct StreamReconnectPolicy: Sendable, Equatable {
    public let maxAttempts: Int
    public let baseDelaySeconds: Double
    public let maxDelaySeconds: Double

    public init(maxAttempts: Int = 3, baseDelaySeconds: Double = 0.5, maxDelaySeconds: Double = 8.0) {
        self.maxAttempts = max(0, maxAttempts)
        self.baseDelaySeconds = max(0, baseDelaySeconds)
        self.maxDelaySeconds = max(self.baseDelaySeconds, maxDelaySeconds)
    }

    public enum ErrorKind: Sendable, Equatable {
        case transientNetwork
        case authenticationDenied // 401 / 403
        case cancelled
        case notFound
        case invalidMedia
    }

    public struct Decision: Sendable, Equatable {
        public let shouldRetry: Bool
        public let delaySeconds: Double
        public let resumePositionSeconds: Double

        public init(shouldRetry: Bool, delaySeconds: Double, resumePositionSeconds: Double) {
            self.shouldRetry = shouldRetry
            self.delaySeconds = delaySeconds
            self.resumePositionSeconds = resumePositionSeconds
        }
    }

    public func evaluate(attempt: Int, error: ErrorKind, lastPositionSeconds: Double) -> Decision {
        let safeResume = lastPositionSeconds.isFinite ? max(0, lastPositionSeconds) : 0
        guard error == .transientNetwork else {
            return Decision(shouldRetry: false, delaySeconds: 0, resumePositionSeconds: safeResume)
        }
        guard attempt >= 0, attempt < maxAttempts else {
            return Decision(shouldRetry: false, delaySeconds: 0, resumePositionSeconds: safeResume)
        }
        let rawDelay = baseDelaySeconds * pow(2.0, Double(attempt))
        return Decision(
            shouldRetry: true,
            delaySeconds: min(rawDelay, maxDelaySeconds),
            resumePositionSeconds: safeResume
        )
    }
}

/// 跨格式软件渲染缩略图提取器：基于已链接的 `LibmpvDynamic.framework`（`vo=libmpv` + `MPV_RENDER_API_TYPE_SW`），
/// 为 MKV / WebM / AVI / TS / FLV / WMV 等非 AVFoundation 容器在 macOS / iOS / tvOS 全端原生生成进度条缩略图，零外部依赖。
/// 所有 libmpv 句柄创建、seek、渲染与释放均串行化在专用队列 `workerQueue` 上，彻底消除多线程竞态与 UAF。
private final class MPVSoftwareThumbnailSession: @unchecked Sendable {
    private let sym: LibMPVDynamicSymbols
    private let workerQueue = DispatchQueue(label: "com.orbiray.mpv-thumbnail-sw", qos: .utility)
    private var ctx: OpaquePointer?
    private var renderCtx: OpaquePointer?
    private var loadedPath: String?
    private var isInvalidated = false

    init?() {
        guard let sym = LibMPVDynamicSymbols(candidatePaths: LibMPVDynamicSymbols.defaultCandidatePaths()),
              sym.renderContextCreate != nil,
              sym.renderContextRender != nil,
              sym.renderContextFree != nil else {
            return nil
        }
        self.sym = sym
    }

    deinit {
        teardownOnQueue()
    }

    func teardownAsync() {
        workerQueue.async { [self] in
            isInvalidated = true
            teardownOnQueue()
        }
    }

    private func teardownOnQueue() {
        if let r = renderCtx, let fnFree = sym.renderContextFree {
            fnFree(r)
            renderCtx = nil
        }
        if let c = ctx {
            sym.terminateDestroy(c)
            ctx = nil
        }
        loadedPath = nil
    }

    private func setOpt(_ c: OpaquePointer, _ k: String, _ v: String) {
        _ = k.withCString { kp in v.withCString { vp in sym.setOptionString(c, kp, vp) } }
    }

    private func runCmd(_ c: OpaquePointer, _ args: [String]) -> Int32 {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer { for p in cStrings where p != nil { Darwin.free(p) } }
        return cStrings.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: cStrings.count) {
                sym.command(c, $0)
            }
        }
    }

    private func drainEvents(_ c: OpaquePointer) {
        for _ in 0..<256 {
            guard let ptr = sym.waitEvent(c, 0) else { break }
            let eventId = ptr.load(as: Int32.self)
            if eventId == 0 { break }
        }
    }

    private func ensureLoadedOnQueue(path: String) -> Bool {
        guard !isInvalidated else { return false }
        if loadedPath == path, ctx != nil, renderCtx != nil {
            return true
        }
        teardownOnQueue()
        guard let c = sym.create(),
              let fnRenderCreate = sym.renderContextCreate else {
            return false
        }
        setOpt(c, "vo", "libmpv")
        setOpt(c, "ao", "null")
        setOpt(c, "aid", "no")
        setOpt(c, "sid", "no")
        setOpt(c, "hwdec", "no")
        setOpt(c, "pause", "yes")
        setOpt(c, "keep-open", "yes")
        setOpt(c, "terminal", "no")
        setOpt(c, "load-scripts", "no")
        setOpt(c, "osc", "no")
        setOpt(c, "ytdl", "no")
        setOpt(c, "hr-seek", "no")
        setOpt(c, "sws-scaler", "fast-bilinear")

        guard sym.initialize(c) >= 0 else {
            sym.terminateDestroy(c)
            return false
        }

        let apiTypeStr = strdup("sw")
        defer { Darwin.free(apiTypeStr) }
        var params: [MPVRenderParamRaw] = [
            MPVRenderParamRaw(type: 1, data: UnsafeMutableRawPointer(apiTypeStr)), // MPV_RENDER_PARAM_API_TYPE
            MPVRenderParamRaw(type: 0, data: nil) // MPV_RENDER_PARAM_INVALID
        ]
        var rCtx: OpaquePointer?
        let rc = params.withUnsafeMutableBufferPointer { buf in
            fnRenderCreate(&rCtx, c, UnsafeMutableRawPointer(buf.baseAddress))
        }
        guard rc >= 0, let validRenderCtx = rCtx else {
            sym.terminateDestroy(c)
            return false
        }
        ctx = c
        renderCtx = validRenderCtx

        guard runCmd(c, ["loadfile", path, "replace"]) >= 0 else {
            teardownOnQueue()
            return false
        }
        // 等待 FILE_LOADED（上限 2.5s）
        let deadline = Date().addingTimeInterval(2.5)
        var loaded = false
        while Date() < deadline {
            guard let ptr = sym.waitEvent(c, 0.02) else { continue }
            let eventId = ptr.load(as: Int32.self)
            if eventId == 8 { // MPV_EVENT_FILE_LOADED
                loaded = true
                break
            } else if eventId == 7 || eventId == 1 { // END_FILE / SHUTDOWN
                break
            }
        }
        guard loaded else {
            teardownOnQueue()
            return false
        }
        // 消费初次加载附带的 PLAYBACK_RESTART (21)，避免首次 seek 误命中旧事件返回第 0 帧
        let restartDeadline = Date().addingTimeInterval(0.35)
        while Date() < restartDeadline {
            guard let ptr = sym.waitEvent(c, 0.015) else { continue }
            let eventId = ptr.load(as: Int32.self)
            if eventId == 21 || eventId == 7 || eventId == 1 { break }
        }
        loadedPath = path
        return true
    }

    func extractFrameAsync(
        path: String,
        seconds: Double,
        maxSize: CGSize,
        exactSeek: Bool = false,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async -> CGImage? {
        await withCheckedContinuation { continuation in
            workerQueue.async { [self] in
                guard !isInvalidated, shouldContinue() else {
                    continuation.resume(returning: nil)
                    return
                }
                let result = self.extractFrameOnQueue(
                    path: path,
                    seconds: seconds,
                    maxSize: maxSize,
                    exactSeek: exactSeek,
                    shouldContinue: shouldContinue
                )
                continuation.resume(returning: result)
            }
        }
    }

    private func extractFrameOnQueue(
        path: String,
        seconds: Double,
        maxSize: CGSize,
        exactSeek: Bool,
        shouldContinue: @Sendable () -> Bool
    ) -> CGImage? {
        guard !isInvalidated, shouldContinue(),
              ensureLoadedOnQueue(path: path),
              let c = ctx,
              let r = renderCtx,
              let fnRender = sym.renderContextRender else {
            return nil
        }
        drainEvents(c)
        let seekMode = exactSeek ? "absolute+exact" : "absolute+keyframes"
        _ = "hr-seek".withCString { kp in
            (exactSeek ? "yes" : "no").withCString { vp in
                sym.setPropertyString(c, kp, vp)
            }
        }
        guard shouldContinue(),
              runCmd(c, ["seek", String(format: "%.3f", max(0, seconds)), seekMode]) >= 0 else {
            return nil
        }
        // 等待本次 seek 对应的 PLAYBACK_RESTART (21) 就绪，精确抽帧放宽至 1.8s，超时返回 nil。
        let deadline = Date().addingTimeInterval(exactSeek ? 1.8 : 0.9)
        var restarted = false
        while Date() < deadline {
            if !shouldContinue() || isInvalidated { return nil }
            guard let ptr = sym.waitEvent(c, 0.015) else { continue }
            let eventId = ptr.load(as: Int32.self)
            if eventId == 21 {
                restarted = true
                break
            }
            if eventId == 7 || eventId == 1 { return nil }
        }
        guard restarted, shouldContinue(), !isInvalidated else {
            return nil
        }

        let targetW = max(64, min(Int(maxSize.width.rounded()), 800))
        let targetH = max(36, min(Int(maxSize.height.rounded()), 800))
        // 64 字节对齐步幅，满足 libmpv SW render SIMD 对齐建议
        let stride = ((targetW * 4 + 63) / 64) * 64
        let byteCount = stride * targetH
        let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        var freedByCGImage = false
        defer { if !freedByCGImage { rawBuf.deallocate() } }

        var sizePair: [Int32] = [Int32(targetW), Int32(targetH)]
        var strideVal: Int = stride
        var blockForTarget: Int32 = 0
        let formatStr = strdup("rgb0")
        defer { Darwin.free(formatStr) }

        let renderRC: Int32 = sizePair.withUnsafeMutableBufferPointer { sizePtr in
            withUnsafeMutablePointer(to: &strideVal) { stridePtr in
                withUnsafeMutablePointer(to: &blockForTarget) { blockPtr in
                    var params: [MPVRenderParamRaw] = [
                        MPVRenderParamRaw(type: 17, data: UnsafeMutableRawPointer(sizePtr.baseAddress)), // SW_SIZE
                        MPVRenderParamRaw(type: 18, data: UnsafeMutableRawPointer(formatStr)),           // SW_FORMAT
                        MPVRenderParamRaw(type: 19, data: UnsafeMutableRawPointer(stridePtr)),           // SW_STRIDE
                        MPVRenderParamRaw(type: 20, data: rawBuf),                                       // SW_POINTER
                        MPVRenderParamRaw(type: 12, data: UnsafeMutableRawPointer(blockPtr)),            // BLOCK_FOR_TARGET_TIME = 0
                        MPVRenderParamRaw(type: 0, data: nil)
                    ]
                    return params.withUnsafeMutableBufferPointer { pBuf in
                        fnRender(r, UnsafeMutableRawPointer(pBuf.baseAddress))
                    }
                }
            }
        }
        guard renderRC >= 0 else { return nil }

        let releaseCallback: CGDataProviderReleaseDataCallback = { _, data, _ in
            UnsafeMutableRawPointer(mutating: data).deallocate()
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: rawBuf, size: byteCount, releaseData: releaseCallback) else {
            return nil
        }
        freedByCGImage = true
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// 线程安全原子代次槽，用于在队列排队期间快速丢弃被新悬停取代的旧缩略图请求。
private final class LatestRequestTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0

    func advance() -> UInt64 {
        lock.withLock {
            current &+= 1
            return current
        }
    }

    func matches(_ value: UInt64) -> Bool {
        lock.withLock { current == value }
    }
}

/// 进度条缩略图预览生成器：
/// - 原生容器（MP4/MOV/M4V）走极速 `AVAssetImageGenerator`；
/// - 非原生容器（MKV/WebM/AVI/TS/FLV 等）自动走内嵌 `LibmpvDynamic` 专用串行队列软件渲染提取帧，三端通用、零外部工具；
/// - 带 LRU 缓存上限，对远端流默认跳过以防抢占播放带宽。
public actor VideoThumbnailGenerator {
    private var cache: [String: CGImage] = [:]
    private var order: [String] = []
    private let maxEntries: Int
    private var mpvSession: MPVSoftwareThumbnailSession?
    private var mpvUnavailable = false
    private let tokenBox = LatestRequestTokenBox()
    private var remoteProvider: (any RemoteVideoThumbnailProvider)?

    private static let avNativeExtensions: Set<String> = ["mp4", "mov", "m4v"]

    public init(maxEntries: Int = 36) {
        self.maxEntries = max(1, maxEntries)
    }

    /// 绑定远程媒体服务器（Jellyfin/Emby Trickplay 或 Plex BIF）缩略图提供器，使远程流拖拽进度条也能预览画面。
    public func setRemoteProvider(_ provider: (any RemoteVideoThumbnailProvider)?) {
        self.remoteProvider = provider
    }

    public func thumbnail(for url: URL, at seconds: Double, maxSize: CGSize = CGSize(width: 240, height: 135)) async -> CGImage? {
        guard seconds.isFinite, seconds >= 0, !Task.isCancelled else { return nil }
        if !url.isFileURL {
            guard let provider = remoteProvider else { return nil }
            let clampedSeconds = min(seconds, Double(Int.max / 10))
            let bucket = Int((clampedSeconds / 5.0).rounded()) * 5
            let key = "\(url.absoluteString)#\(bucket)"
            if let hit = cache[key] { return hit }
            guard let img = await provider.thumbnail(at: Double(bucket)), !Task.isCancelled else { return nil }
            storeInCache(key: key, image: img)
            return img
        }
        let clampedSeconds = min(seconds, Double(Int.max / 10))
        let bucket = Int((clampedSeconds / 5.0).rounded()) * 5
        let key = "\(url.path)#\(bucket)"
        if let hit = cache[key] {
            return hit
        }

        let requestToken = tokenBox.advance()
        let box = tokenBox
        let image = await extractLocalFrame(
            url: url,
            seconds: Double(bucket),
            maxSize: maxSize,
            exactSeek: false,
            shouldContinue: { box.matches(requestToken) }
        )
        guard let image, !Task.isCancelled else { return nil }
        storeInCache(key: key, image: image)
        return image
    }

    /// 按精确时间戳抽帧（不合并 5s 桶，且不与进度条悬停共享取消代次，供故事板拼图、场景浏览器与 GIF 导出使用）。
    public func exactThumbnail(
        for url: URL,
        at seconds: Double,
        maxSize: CGSize = CGSize(width: 320, height: 180),
        exactSeek: Bool = false
    ) async -> CGImage? {
        guard seconds.isFinite, seconds >= 0, !Task.isCancelled else { return nil }
        if !url.isFileURL {
            return await remoteProvider?.thumbnail(at: seconds)
        }
        return await extractLocalFrame(
            url: url,
            seconds: seconds,
            maxSize: maxSize,
            exactSeek: exactSeek,
            shouldContinue: { true }
        )
    }

    private func extractLocalFrame(
        url: URL,
        seconds: Double,
        maxSize: CGSize,
        exactSeek: Bool,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async -> CGImage? {
        var image: CGImage?
        let ext = url.pathExtension.lowercased()
        if Self.avNativeExtensions.contains(ext) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = maxSize
            if exactSeek {
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
            } else {
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            }
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard !Task.isCancelled, shouldContinue() else { return nil }
            image = await withCheckedContinuation { continuation in
                generator.generateCGImageAsynchronously(for: time) { cgImage, _, _ in
                    continuation.resume(returning: cgImage)
                }
            }
        }

        if image == nil, !Task.isCancelled, shouldContinue(), !mpvUnavailable {
            if mpvSession == nil {
                mpvSession = MPVSoftwareThumbnailSession()
                if mpvSession == nil { mpvUnavailable = true }
            }
            if let session = mpvSession {
                let targetPath = url.path
                image = await session.extractFrameAsync(
                    path: targetPath,
                    seconds: seconds,
                    maxSize: maxSize,
                    exactSeek: exactSeek,
                    shouldContinue: shouldContinue
                )
            }
        }
        return image
    }

    private func storeInCache(key: String, image: CGImage) {
        cache[key] = image
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > maxEntries, let evicted = order.first {
            order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    public func clear() {
        _ = tokenBox.advance()
        cache.removeAll()
        order.removeAll()
        remoteProvider = nil
        mpvSession?.teardownAsync()
        mpvSession = nil
    }
}

/// 按网络缓存水位与卡顿自适应调整 libmpv 解复用缓冲大小（严格限定上下限）。
public struct AdaptiveBufferController: Sendable, Equatable {
    public let minMiB: Int
    public let maxMiB: Int
    public private(set) var currentMiB: Int

    public init(initialMiB: Int = 64, minMiB: Int = 32, maxMiB: Int = 256) {
        self.minMiB = max(8, minMiB)
        self.maxMiB = max(self.minMiB, maxMiB)
        self.currentMiB = min(max(initialMiB, self.minMiB), self.maxMiB)
    }

    @discardableResult
    public mutating func update(cachedSeconds: Double, stalled: Bool) -> Int {
        if stalled {
            currentMiB = min(currentMiB * 2, maxMiB)
        } else if cachedSeconds.isFinite && cachedSeconds >= 20.0 {
            currentMiB = max(currentMiB - 16, minMiB)
        }
        return currentMiB
    }

    public var backMiB: Int { max(8, currentMiB / 4) }
}
