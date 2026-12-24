import CorePlayer
import Foundation

/// 有界持久化状态镜像（专为 tvOS 可回收 `Caches` 目录提供可恢复兜底，绝不存储密码、API Key 等任何敏感凭据）。
/// - 严格限制编码后大小不超过 `maxBytes`（默认 256 KiB，远低于 tvOS `UserDefaults` ~500 KiB 限额）。
/// - 超限时按时间戳从旧到新裁剪 `trackPreferences` → `progress` → `titleFlags`，始终优先保全应用偏好与网络媒体源列表。
public struct BoundedPersistentStateMirror: Sendable {
    public struct Snapshot: Codable, Equatable, Sendable {
        public var preferencesData: Data?
        public var networkSourcesData: Data?
        public var progress: [String: EpisodeProgressSnapshot]
        public var titleFlags: [String: TitleUserFlags]
        public var trackPreferences: [String: PlaybackTrackPreference]
        public var updatedAt: Date

        public init(
            preferencesData: Data? = nil,
            networkSourcesData: Data? = nil,
            progress: [String: EpisodeProgressSnapshot] = [:],
            titleFlags: [String: TitleUserFlags] = [:],
            trackPreferences: [String: PlaybackTrackPreference] = [:],
            updatedAt: Date = Date()
        ) {
            self.preferencesData = preferencesData
            self.networkSourcesData = networkSourcesData
            self.progress = progress
            self.titleFlags = titleFlags
            self.trackPreferences = trackPreferences
            self.updatedAt = updatedAt
        }
    }

    public static let defaultStorageKey = "orbiray.tvos.boundedStateMirror.v1"
    public static let defaultMaxBytes = 256 * 1024

    private let suiteName: String?
    public let storageKey: String
    public let maxBytes: Int

    public init(
        suiteName: String? = nil,
        storageKey: String = BoundedPersistentStateMirror.defaultStorageKey,
        maxBytes: Int = BoundedPersistentStateMirror.defaultMaxBytes
    ) {
        self.suiteName = suiteName
        self.storageKey = storageKey
        self.maxBytes = max(4 * 1024, maxBytes)
    }

    private func resolveDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return UserDefaults.standard
    }

    public func load() -> Snapshot? {
        guard let data = resolveDefaults().data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    @discardableResult
    public func save(_ snapshot: Snapshot) -> Bool {
        guard let bounded = Self.boundedData(for: snapshot, maxBytes: maxBytes) else {
            return false
        }
        resolveDefaults().set(bounded, forKey: storageKey)
        return true
    }

    public func clear() {
        resolveDefaults().removeObject(forKey: storageKey)
    }

    /// 严格按 `maxBytes` 裁剪并编码，确保任何情况下写入体积都不会突破限额。
    public static func boundedData(for snapshot: Snapshot, maxBytes: Int) -> Data? {
        let encoder = JSONEncoder()
        var working = snapshot
        if let data = try? encoder.encode(working), data.count <= maxBytes {
            return data
        }

        // 1. 优先淘汰最旧的轨道偏好
        if !working.trackPreferences.isEmpty {
            let sorted = working.trackPreferences.sorted { $0.value.updated > $1.value.updated }
            var limit = sorted.count / 2
            while true {
                working.trackPreferences = Dictionary(uniqueKeysWithValues: sorted.prefix(limit).map { ($0.key, $0.value) })
                if let data = try? encoder.encode(working), data.count <= maxBytes { return data }
                if limit == 0 { break }
                limit /= 2
            }
        }

        // 2. 其次淘汰最旧的观看进度
        if !working.progress.isEmpty {
            let sorted = working.progress.sorted { $0.value.updated > $1.value.updated }
            var limit = sorted.count / 2
            while true {
                working.progress = Dictionary(uniqueKeysWithValues: sorted.prefix(limit).map { ($0.key, $0.value) })
                if let data = try? encoder.encode(working), data.count <= maxBytes { return data }
                if limit == 0 { break }
                limit /= 2
            }
        }

        // 3. 再次淘汰最旧的待看/收藏
        if !working.titleFlags.isEmpty {
            let sorted = working.titleFlags.sorted { $0.value.updated > $1.value.updated }
            var limit = sorted.count / 2
            while true {
                working.titleFlags = Dictionary(uniqueKeysWithValues: sorted.prefix(limit).map { ($0.key, $0.value) })
                if let data = try? encoder.encode(working), data.count <= maxBytes { return data }
                if limit == 0 { break }
                limit /= 2
            }
        }

        // 4. 极端兜底：检查仅保留 preferences + networkSources 是否满足有界限额
        if let data = try? encoder.encode(working), data.count <= maxBytes {
            return data
        }
        working.networkSourcesData = nil
        if let data = try? encoder.encode(working), data.count <= maxBytes {
            return data
        }
        return nil
    }
}
