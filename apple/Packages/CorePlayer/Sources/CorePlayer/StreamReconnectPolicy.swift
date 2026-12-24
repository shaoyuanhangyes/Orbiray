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

/// 进度条缩略图预览生成器（基于 AVAssetImageGenerator，带 LRU 数量上限与本地文件安全降级）。
/// 对远端/SMB 代理流默认返回 `nil`，避免拖动进度条时抢占交互式连接带宽。
public actor VideoThumbnailGenerator {
    private var cache: [String: CGImage] = [:]
    private var order: [String] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 24) {
        self.maxEntries = max(1, maxEntries)
    }

    public func thumbnail(for url: URL, at seconds: Double, maxSize: CGSize = CGSize(width: 240, height: 135)) async -> CGImage? {
        guard url.isFileURL, seconds.isFinite, seconds >= 0, !Task.isCancelled else { return nil }
        let bucket = Int((seconds / 5.0).rounded()) * 5
        let key = "\(url.path)#\(bucket)"
        if let hit = cache[key] {
            return hit
        }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maxSize
        let time = CMTime(seconds: Double(bucket), preferredTimescale: 600)
        guard !Task.isCancelled else { return nil }
        let image: CGImage? = await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { cgImage, _, _ in
                continuation.resume(returning: cgImage)
            }
        }
        guard let image, !Task.isCancelled else { return nil }
        cache[key] = image
        order.append(key)
        if order.count > maxEntries, let evicted = order.first {
            order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        return image
    }

    public func clear() {
        cache.removeAll()
        order.removeAll()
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
