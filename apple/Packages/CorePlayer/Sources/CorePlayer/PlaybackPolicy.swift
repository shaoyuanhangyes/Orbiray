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
    var observation: (time: Double, black: Bool)? { lock.withLock { observed } }

    override var framebufferOnly: Bool {
        get { super.framebufferOnly }
        set { super.framebufferOnly = false }
    }

    private func sample(_ texture: MTLTexture, at time: Double) {
        guard !texture.isFramebufferOnly, MPSSupportsMTLDevice(texture.device) else { return }
        if queue == nil { queue = texture.device.makeCommandQueue() }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 32, height: 18, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderWrite, .shaderRead]
        guard let output = texture.device.makeTexture(descriptor: desc),
              let command = queue?.makeCommandBuffer() else { return }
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
        command.commit()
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
    private struct List { let count: Int32; let values: UnsafePointer<Node>; let keys: UnsafePointer<UnsafePointer<CChar>> }
    private struct Bytes { let data: UnsafePointer<UInt8>; let size: Int }

    static func black(_ result: UnsafeRawPointer) -> Bool? {
        let root = result.load(as: Node.self)
        guard root.format == 8, let list = UnsafePointer<List>(bitPattern: root.value)?.pointee,
              (1...32).contains(list.count) else { return nil }
        var w = 0, h = 0, row = 0
        var bytes: Bytes?
        var format = ""
        for i in 0..<Int(list.count) {
            let n = list.values[i]
            switch (String(cString: list.keys[i]), n.format) {
            case ("w",4): w = Int(bitPattern: n.value)
            case ("h",4): h = Int(bitPattern: n.value)
            case ("stride",4): row = Int(bitPattern: n.value)
            case ("format",1):
                if let p = UnsafePointer<CChar>(bitPattern: n.value) { format = String(cString: p) }
            case ("data",9): bytes = UnsafePointer<Bytes>(bitPattern: n.value)?.pointee
            default: break
            }
        }
        guard ["bgr0","bgra","rgb0","rgba"].contains(format), let bytes,
              (32...65536).contains(w), (32...65536).contains(h),
              row >= w * 4, row <= bytes.size / h else { return nil }
        for y in 1..<18 {
            for x in 1..<32 {
                let i = y * h / 18 * row + x * w / 32 * 4
                if bytes.data[i] > 5 || bytes.data[i+1] > 5 || bytes.data[i+2] > 5 { return false }
            }
        }
        return true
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
