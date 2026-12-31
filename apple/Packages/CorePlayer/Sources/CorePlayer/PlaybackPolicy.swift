import CoreGraphics
import Foundation
import QuartzCore
import MetalPerformanceShaders
import VideoToolbox

enum PlaybackPolicy {
    static var hardwareCodecs: String {
        let candidates: [(String, CMVideoCodecType)] = [
            ("h264", kCMVideoCodecType_H264), ("hevc", kCMVideoCodecType_HEVC),
            ("vp9", kCMVideoCodecType_VP9), ("av1", kCMVideoCodecType_AV1),
            ("mpeg2video", kCMVideoCodecType_MPEG2Video)
        ]
        return candidates.filter { VTIsHardwareDecodeSupported($0.1) }.map(\.0).joined(separator: ",")
    }

    static func needsSoftware(codec: String, format: String) -> Bool {
        if ["vc1", "wmv3", "vvc"].contains(codec) { return true }
        if format.contains("12") && format != "nv12" || format.contains("16le") { return true }
        return codec == "h264" && (format.contains("p10") || format.contains("p010") ||
                                    format.contains("444") || format.contains("422"))
    }

    static func disc(_ url: URL) throws -> String? {
        guard url.isFileURL else { return nil }
        let parent = url.deletingLastPathComponent()
        switch url.pathExtension.lowercased() {
        case "iso": return "bd://longest/" + url.path
        case "mpls":
            let name = url.deletingPathExtension().lastPathComponent
            guard name.count == 5, name.allSatisfy({ $0.isASCII && $0.isNumber }),
                  parent.lastPathComponent.uppercased() == "PLAYLIST",
                  parent.deletingLastPathComponent().lastPathComponent.uppercased() == "BDMV"
            else { throw PlayerError.loadFailed("请选择 BDMV/PLAYLIST 下的五位数字播放列表") }
            return "bd://mpls/" + name + "/" + parent.deletingLastPathComponent().deletingLastPathComponent().path
        case "bdmv":
            guard parent.lastPathComponent.uppercased() == "BDMV" else { return nil }
            return "bd://longest/" + parent.deletingLastPathComponent().path
        default:
            if url.lastPathComponent.uppercased() == "BDMV" { return "bd://longest/" + parent.path }
            if url.hasDirectoryPath {
                guard FileManager.default.fileExists(atPath: url.appendingPathComponent("BDMV/index.bdmv").path)
                else { throw PlayerError.loadFailed("请选择蓝光原盘根目录或 BDMV 目录") }
                return "bd://longest/" + url.path
            }
            return nil
        }
    }
}

// Count presented drawables independently of the source timestamps and display refresh rate.
final class PlaybackMetalLayer: CAMetalLayer, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var lastSample: Double = 0
    private var observed: (time: Double, black: Bool)?
    private var queue: MTLCommandQueue?
    private var isBackgroundSuspended = false
    var observation: (time: Double, black: Bool)? { lock.withLock { observed } }

    func setBackgroundSuspended(_ suspended: Bool) {
        lock.withLock { isBackgroundSuspended = suspended }
    }

    override var framebufferOnly: Bool {
        get { super.framebufferOnly }
        set { super.framebufferOnly = false }
    }

    private func sample(_ texture: MTLTexture, at time: Double) {
        guard !texture.isFramebufferOnly, MPSSupportsMTLDevice(texture.device) else { return }
        let activeQueue: MTLCommandQueue? = lock.withLock {
            guard !isBackgroundSuspended else { return nil }
            if queue == nil || queue?.device !== texture.device {
                queue = texture.device.makeCommandQueue()
            }
            return queue
        }
        guard let activeQueue else { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 32, height: 18, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderWrite, .shaderRead]
        guard let output = texture.device.makeTexture(descriptor: desc),
              let command = activeQueue.makeCommandBuffer() else { return }
        MPSImageBilinearScale(device: texture.device).encode(commandBuffer: command, sourceTexture: texture, destinationTexture: output)
        command.addCompletedHandler { [weak self] completed in
            guard completed.status == .completed, let self else { return }
            var bytes = [UInt8](repeating: 0, count: 32 * 18 * 4)
            output.getBytes(&bytes, bytesPerRow: 128, from: MTLRegionMake2D(0,0,32,18), mipmapLevel: 0)
            let black = stride(from: 0, to: bytes.count, by: 4).allSatisfy {
                bytes[$0] <= 5 && bytes[$0+1] <= 5 && bytes[$0+2] <= 5
            }
            self.lock.withLock { self.observed = (time, black) }
        }
        let committed: Bool = lock.withLock {
            guard !isBackgroundSuspended else { return false }
            command.commit()
            return true
        }
        _ = committed
    }

    var presented: Int { lock.withLock { count } }
    override func nextDrawable() -> CAMetalDrawable? {
        if super.framebufferOnly { super.framebufferOnly = false }
        let drawable = super.nextDrawable()
        #if !targetEnvironment(simulator)
        drawable?.addPresentedHandler { [weak self] frame in
            guard frame.presentedTime > 0, let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let due = self.lock.withLock {
                self.count += 1
                guard now - self.lastSample >= 1 else { return false }
                self.lastSample = now
                return true
            }
            if due, let surface = frame as? CAMetalDrawable { self.sample(surface.texture, at: now) }
        }
        #endif
        return drawable
    }
}

struct DecoderHealth {
    private var badWindows = 0
    mutating func sample(eligible: Bool, rendered: Int?, dropped: Int, expected: Double) -> Bool {
        let stalled = rendered == 0 && expected >= 5
        let overloaded = dropped >= 5 && Double(dropped) >= expected * 0.25
        badWindows = eligible && (stalled || overloaded) ? badWindows + 1 : 0
        return badWindows >= 3
    }
}

// Borrowed mpv_event_command result. Never retain pixels past the next wait_event.
enum FrameProbe {
    private struct Node { let value: UInt; let format: Int32 }
    private struct List { let count: Int32; let values: UnsafePointer<Node>?; let keys: UnsafePointer<UnsafePointer<CChar>?>? }
    private struct Bytes { let data: UnsafePointer<UInt8>?; let size: Int }

    static func black(_ result: UnsafeRawPointer) -> Bool? {
        let root = result.load(as: Node.self)
        guard root.format == 8, let list = UnsafePointer<List>(bitPattern: root.value)?.pointee,
              (1...32).contains(list.count),
              let values = list.values, let keys = list.keys else { return nil }
        var w = 0, h = 0, row = 0
        var bytes: Bytes?
        var format = ""
        for i in 0..<Int(list.count) {
            guard let keyPtr = keys[i] else { continue }
            let n = values[i]
            switch (String(cString: keyPtr), n.format) {
            case ("w", 4): w = Int(bitPattern: n.value)
            case ("h", 4): h = Int(bitPattern: n.value)
            case ("stride", 4): row = Int(bitPattern: n.value)
            case ("format", 1):
                if let p = UnsafePointer<CChar>(bitPattern: n.value) { format = String(cString: p) }
            case ("data", 9): bytes = UnsafePointer<Bytes>(bitPattern: n.value)?.pointee
            default: break
            }
        }
        let lower = format.lowercased()
        let is16Bit = ["rgba64", "rgba64le", "rgba64be", "bgra64", "bgra64le", "bgra64be"].contains(lower)
        let is8Bit = ["bgr0", "bgra", "rgb0", "rgba"].contains(lower)
        guard is8Bit || is16Bit, let bytes, let dataPtr = bytes.data,
              (32...65536).contains(w), (32...65536).contains(h) else { return nil }
        let bpp = is16Bit ? 8 : 4
        guard row >= w * bpp, row <= bytes.size / h else { return nil }
        if is16Bit {
            let isBE = lower.hasSuffix("be")
            for y in 1..<18 {
                for x in 1..<32 {
                    let i = y * h / 18 * row + x * w / 32 * 8
                    let c0 = isBE ? dataPtr[i] : dataPtr[i + 1]
                    let c1 = isBE ? dataPtr[i + 2] : dataPtr[i + 3]
                    let c2 = isBE ? dataPtr[i + 4] : dataPtr[i + 5]
                    if c0 > 5 || c1 > 5 || c2 > 5 { return false }
                }
            }
            return true
        }
        for y in 1..<18 {
            for x in 1..<32 {
                let i = y * h / 18 * row + x * w / 32 * 4
                if dataPtr[i] > 5 || dataPtr[i + 1] > 5 || dataPtr[i + 2] > 5 { return false }
            }
        }
        return true
    }

    /// 将 libmpv `screenshot-raw` 返回的 `mpv_node` 像素缓冲安全拷贝为独立拥有的 `CGImage`
    /// （支持 8-bit `bgr0`/`bgra`/`rgb0`/`rgba` 与 10-bit/12-bit/HDR 常用的 16-bit `rgba64`/`rgba64le`/`rgba64be`/`bgra64*`），
    /// 并保留显式色彩空间标签、无损子区域裁剪及无插值像素置换旋转（90/180/270°）。
    static func makeCGImage(
        from result: UnsafeRawPointer,
        colorSpace: CGColorSpace? = nil,
        rotateDegrees: Int = 0,
        cropRect: (x: Int, y: Int, w: Int, h: Int)? = nil
    ) -> (image: CGImage?, format: String, width: Int, height: Int) {
        let root = result.load(as: Node.self)
        guard root.format == 8, let list = UnsafePointer<List>(bitPattern: root.value)?.pointee,
              (1...32).contains(list.count),
              let values = list.values, let keys = list.keys else { return (nil, "invalid-node(\(root.format))", 0, 0) }
        var w = 0, h = 0, row = 0
        var bytes: Bytes?
        var format = ""
        for i in 0..<Int(list.count) {
            guard let keyPtr = keys[i] else { continue }
            let n = values[i]
            switch (String(cString: keyPtr), n.format) {
            case ("w", 4): w = Int(bitPattern: n.value)
            case ("h", 4): h = Int(bitPattern: n.value)
            case ("stride", 4): row = Int(bitPattern: n.value)
            case ("format", 1):
                if let p = UnsafePointer<CChar>(bitPattern: n.value) { format = String(cString: p) }
            case ("data", 9): bytes = UnsafePointer<Bytes>(bitPattern: n.value)?.pointee
            default: break
            }
        }
        guard let bytes, let dataPtr = bytes.data, (1...65536).contains(w), (1...65536).contains(h) else {
            return (nil, format, w, h)
        }

        let lower = format.lowercased()
        let is16Bit = ["rgba64", "rgba64le", "rgba64be", "bgra64", "bgra64le", "bgra64be"].contains(lower)
        let is8Bit = ["bgr0", "bgra", "rgb0", "rgba"].contains(lower)
        guard is8Bit || is16Bit else {
            return (nil, format, w, h)
        }
        let bytesPerPixel = is16Bit ? 8 : 4
        guard row >= w * bytesPerPixel, row <= bytes.size / h else {
            return (nil, format, w, h)
        }

        let byteCount = row * h
        var ownedData = Data(bytes: dataPtr, count: byteCount)
        if lower.hasPrefix("bgra64") {
            ownedData.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<h {
                    let rowStart = y * row
                    for x in 0..<w {
                        let px = rowStart + x * 8
                        let b0 = base[px]
                        let b1 = base[px + 1]
                        base[px] = base[px + 4]
                        base[px + 1] = base[px + 5]
                        base[px + 4] = b0
                        base[px + 5] = b1
                    }
                }
            }
        }

        // 先按源坐标系做无损子区域裁剪，再做无插值 90/180/270° 像素置换旋转
        var srcX = 0
        var srcY = 0
        var activeW = w
        var activeH = h
        if let crop = cropRect, crop.w > 0, crop.h > 0 {
            let clampedX = min(max(0, crop.x), w - 1)
            let clampedY = min(max(0, crop.y), h - 1)
            let clampedW = min(crop.w, w - clampedX)
            let clampedH = min(crop.h, h - clampedY)
            if clampedW > 0, clampedH > 0, (clampedX != 0 || clampedY != 0 || clampedW != w || clampedH != h) {
                srcX = clampedX
                srcY = clampedY
                activeW = clampedW
                activeH = clampedH
            }
        }

        let normalizedRotate = ((rotateDegrees % 360) + 360) % 360
        let needsRotate = normalizedRotate == 90 || normalizedRotate == 180 || normalizedRotate == 270
        let needsCrop = srcX != 0 || srcY != 0 || activeW != w || activeH != h
        var outWidth = activeW
        var outHeight = activeH
        var outBytesPerRow = row
        if needsRotate || needsCrop {
            outWidth = (normalizedRotate == 90 || normalizedRotate == 270) ? activeH : activeW
            outHeight = (normalizedRotate == 90 || normalizedRotate == 270) ? activeW : activeH
            outBytesPerRow = outWidth * bytesPerPixel
            var transformed = Data(count: outBytesPerRow * outHeight)
            ownedData.withUnsafeBytes { srcRaw in
                transformed.withUnsafeMutableBytes { dstRaw in
                    guard let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for y in 0..<activeH {
                        let srcRow = (srcY + y) * row
                        for x in 0..<activeW {
                            let dx: Int
                            let dy: Int
                            switch normalizedRotate {
                            case 90:
                                dx = activeH - 1 - y
                                dy = x
                            case 180:
                                dx = activeW - 1 - x
                                dy = activeH - 1 - y
                            case 270:
                                dx = y
                                dy = activeW - 1 - x
                            default:
                                dx = x
                                dy = y
                            }
                            let srcOffset = srcRow + (srcX + x) * bytesPerPixel
                            let dstOffset = dy * outBytesPerRow + dx * bytesPerPixel
                            memcpy(dstBase + dstOffset, srcBase + srcOffset, bytesPerPixel)
                        }
                    }
                }
            }
            ownedData = transformed
        }

        guard let provider = CGDataProvider(data: ownedData as CFData) else {
            return (nil, format, outWidth, outHeight)
        }

        let bitsPerComponent: Int
        let bitsPerPixel: Int
        let bitmapInfo: CGBitmapInfo
        if is16Bit {
            bitsPerComponent = 16
            bitsPerPixel = 64
            let endian: CGBitmapInfo = lower.hasSuffix("be") ? .byteOrder16Big : .byteOrder16Little
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | endian.rawValue)
        } else if lower == "bgr0" || lower == "bgra" {
            bitsPerComponent = 8
            bitsPerPixel = 32
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        } else {
            bitsPerComponent = 8
            bitsPerPixel = 32
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        }

        let resolvedSpace = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let image = CGImage(
            width: outWidth,
            height: outHeight,
            bitsPerComponent: bitsPerComponent,
            bitsPerPixel: bitsPerPixel,
            bytesPerRow: outBytesPerRow,
            space: resolvedSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
        return (image, format, outWidth, outHeight)
    }
}

struct BlackFrameCheck {
    enum Action { case none, trySoftware, restoreHardware, keepSoftware }
    private var blackCount = 0
    private var verifying = false
    private var suppressed = false

    mutating func sample(black: Bool) -> Action {
        if verifying {
            verifying = false
            suppressed = black
            blackCount = 0
            return black ? .restoreHardware : .keepSoftware
        }
        if !black { suppressed = false; blackCount = 0; return .none }
        guard !suppressed else { return .none }
        blackCount += 1
        guard blackCount >= 3 else { return .none }
        verifying = true
        return .trySoftware
    }
    var awaitingSoftware: Bool { verifying }
    mutating func interrupt() { blackCount = 0 }
}
