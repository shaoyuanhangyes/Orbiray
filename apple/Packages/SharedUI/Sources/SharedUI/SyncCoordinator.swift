import CorePlayer
import CryptoKit
import Foundation
import VFSKit
#if os(macOS)
import Security
#endif

/// 为本地与 NAS（SMB / WebDAV / HTTP）生成不含本机随机 UUID 的跨设备稳定同步键，
/// 同时严格过滤媒体服务器（Emby / Jellyfin / Plex 走各自服务端用户同步，绝不上传 iCloud）。
public enum CrossDeviceSyncKey {
    public static func supportsICloudSync(for source: NetworkMediaSourceConfig) -> Bool {
        switch source.protocolKind {
        case .local, .smb, .webdav, .http:
            return true
        case .emby, .jellyfin, .plex:
            return false
        }
    }

    /// 跨设备稳定来源键（不含本机随机 `source.id` UUID、不含密码/Token）。
    public static func sourceKey(for source: NetworkMediaSourceConfig) -> String? {
        guard supportsICloudSync(for: source) else { return nil }
        switch source.protocolKind {
        case .smb:
            if let ep = try? source.resolvedSMBEndpoint() {
                let root = normalizedPath(ep.rootPath)
                return "smb://\(ep.host.lowercased()):\(ep.port)/\(ep.share.lowercased())/\(root)"
            }
            let host = source.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let share = source.shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
            let root = normalizedPath(source.rootPath)
            return "smb://\(host):\(source.port ?? 445)/\(share)/\(root)"
        case .webdav, .http:
            let proto = source.protocolKind.rawValue
            if let base = try? source.resolvedBaseURL(),
               let scheme = base.scheme?.lowercased(),
               let host = base.host?.lowercased() {
                let port = base.port ?? (scheme == "https" ? 443 : 80)
                let basePath = normalizedPath(base.path)
                let root = normalizedPath(source.rootPath)
                let combined = [basePath, root].filter { !$0.isEmpty }.joined(separator: "/")
                return "\(proto)://\(scheme):\(host):\(port)/\(combined)"
            }
            let host = source.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let root = normalizedPath(source.rootPath)
            return "\(proto)://\(host)/\(root)"
        case .local:
            let folderName = URL(fileURLWithPath: source.rootPath).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let fallback = source.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let anchor = folderName.isEmpty ? fallback : folderName
            guard !anchor.isEmpty else { return nil }
            return "local://\(anchor)"
        case .emby, .jellyfin, .plex:
            return nil
        }
    }

    /// 跨设备稳定单集/电影键（由稳定来源键 + 规范化相对路径生成）。
    public static func episodeKey(for source: NetworkMediaSourceConfig, relativePath: String) -> String? {
        guard let sk = sourceKey(for: source) else { return nil }
        let path = normalizedPath(relativePath)
        guard !path.isEmpty else { return nil }
        return sha256Hex("ep\0\(sk)\0\(path)")
    }

    /// 跨设备稳定影片键（用于按片待看清单与收藏，优先由稳定来源键 + 目录路径锚点生成，与两端是否完成刮削无关，不含 UUID）。
    public static func titleKey(for source: NetworkMediaSourceConfig, title: GalleryTitle) -> String? {
        guard let sk = sourceKey(for: source) else { return nil }
        let orderedPaths = title.seasonNumbers
            .flatMap { title.seasons[$0] ?? [] }
            .map { normalizedPath($0.relativePath) }
            .filter { !$0.isEmpty }
        let kind = title.isSeries ? "tv" : "movie"
        let canonicalTitle = (title.originalTitle ?? title.title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let anchor: String
        if title.isSeries, let seriesDir = stableSeriesDirectoryAnchor(from: orderedPaths) {
            anchor = seriesDir
        } else if let first = orderedPaths.first, !title.isSeries {
            anchor = first
        } else {
            anchor = "\(canonicalTitle)#\(title.year ?? "")"
        }
        guard !anchor.isEmpty else { return nil }
        return sha256Hex("title\0\(sk)\0\(kind)\0\(anchor)")
    }

    private static func stableSeriesDirectoryAnchor(from paths: [String]) -> String? {
        guard !paths.isEmpty else { return nil }
        let seasonRegex = try? NSRegularExpression(pattern: #"(?i)^(?:season[ ._-]*\d{1,2}|s\d{1,2}|第\s*[一二三四五六七八九十两\d]+\s*季|specials?|ova)$"#)
        let categoryFolders: Set<String> = [
            "tv", "tv series", "tv shows", "series", "anime", "drama", "documentary", "documentaries",
            "video", "videos", "movie", "movies", "film", "films",
            "电视剧", "剧集", "动漫", "番剧", "动画", "电影", "纪录片", "综艺"
        ]
        let dirComponentsList: [[String]] = paths.map { path in
            var comps = path.split(separator: "/").map { String($0).lowercased() }
            if !comps.isEmpty { comps.removeLast() } // remove video filename
            while let last = comps.last {
                let ns = last as NSString
                let isSeasonFolder = seasonRegex?.firstMatch(in: last, range: NSRange(location: 0, length: ns.length)) != nil
                if isSeasonFolder {
                    comps.removeLast()
                } else {
                    break
                }
            }
            return comps
        }
        guard var common = dirComponentsList.first, !common.isEmpty else { return nil }
        for comps in dirComponentsList.dropFirst() {
            var idx = 0
            while idx < common.count && idx < comps.count && common[idx] == comps[idx] {
                idx += 1
            }
            common = Array(common.prefix(idx))
            if common.isEmpty { return nil }
        }
        // 若剧集文件直接平铺在顶级分类目录（如 TV/）下，不把分类目录本身当作单剧锚点，防不同剧碰撞。
        if let leaf = common.last, categoryFolders.contains(leaf) {
            return nil
        }
        return common.joined(separator: "/")
    }

    private static func normalizedPath(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
            .joined(separator: "/")
    }

    private static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum ICloudAvailability: Equatable, Sendable {
    case available
    case missingEntitlement
    case accountUnavailable
}

/// 可靠的编译期条件 + 运行时能力检测：
/// - 绝不读取 `embedded.mobileprovision`（App Store 发布版不含该文件）。
/// - macOS 使用 `SecTaskCopyValueForEntitlement` 检测签名权限 + `FileManager.default.ubiquityIdentityToken` 检测登录账号。
/// - iOS / tvOS 使用可选 xcconfig 注入的编译条件 `ORBIRAY_ICLOUD_SYNC_ENTITLED`（或 Info.plist 显式声明）+ `FileManager.default.ubiquityIdentityToken` 检测账号。
public enum ICloudEntitlementProbe {
    public static let kvsEntitlementKey = "com.apple.developer.ubiquity-kvstore-identifier"

    public static func hasKVSEntitlement(appTargetEntitled: Bool = false) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        guard let value = SecTaskCopyValueForEntitlement(task, kvsEntitlementKey as CFString, nil) else {
            return false
        }
        if let str = value as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
        #else
        #if ORBIRAY_ICLOUD_SYNC_ENTITLED
        return true
        #else
        if appTargetEntitled { return true }
        return (Bundle.main.object(forInfoDictionaryKey: "OrbirayICloudSyncEntitled") as? Bool) == true
        #endif
        #endif
    }

    public static func hasSignedInICloudAccount() -> Bool {
        FileManager.default.ubiquityIdentityToken != nil
    }

    public static func currentAvailability(appTargetEntitled: Bool = false) -> ICloudAvailability {
        guard hasKVSEntitlement(appTargetEntitled: appTargetEntitled) else { return .missingEntitlement }
        guard hasSignedInICloudAccount() else { return .accountUnavailable }
        return .available
    }

    public static var isAvailable: Bool {
        currentAvailability() == .available
    }
}

/// 媒体服务器（Emby / Jellyfin / Plex）与本机状态合并规则：
/// - 缺时间戳的远端状态不可覆盖已有的本机记录；
/// - 有明确较新时间的远端取消观看必须应用（生成删除墓碑）；
/// - 重看中存在有效中途进度时，重看进度优先于历史 `played == true`；
/// - 远端未知总时长（`durationSeconds == 0`）或明确 `played == false` 时，绝不伪造 `position + 1` 时长导致误判为已看。
public enum MediaServerSyncMerger {
    public static func merge(
        local: EpisodeProgressSnapshot?,
        remote: MediaServerPlaybackState,
        completionThreshold: Double = 0.90
    ) -> EpisodeProgressSnapshot? {
        let effectiveDuration: Double
        if remote.durationSeconds > 0 {
            effectiveDuration = remote.durationSeconds
        } else if let localDur = local?.duration, localDur > remote.positionSeconds {
            effectiveDuration = localDur
        } else {
            effectiveDuration = 0
        }

        let hasResumePosition = remote.positionSeconds > 0 && (
            !remote.played ||
            effectiveDuration <= 0 ||
            remote.positionSeconds < effectiveDuration * completionThreshold
        )

        func makeResumeSnapshot(updated: Date) -> EpisodeProgressSnapshot {
            // 当总时长未知，或远端明确 Played=false 但位置已超过阈值时，以 duration=0 保留有效续播偏移且确保绝不误判为已看。
            let safeDuration: Double
            if effectiveDuration > 0 && remote.positionSeconds < effectiveDuration * completionThreshold {
                safeDuration = effectiveDuration
            } else {
                safeDuration = 0
            }
            return EpisodeProgressSnapshot(
                seconds: remote.positionSeconds,
                duration: safeDuration,
                updated: updated,
                isDeleted: false
            )
        }

        // 1. 远端缺少明确时间戳：绝不覆盖任何已存在的本机记录。
        guard let remoteUpdated = remote.updatedAt else {
            if let local { return local }
            if hasResumePosition {
                return makeResumeSnapshot(updated: Date(timeIntervalSince1970: 1))
            }
            if remote.played {
                let resolvedDur = max(effectiveDuration, 1)
                return EpisodeProgressSnapshot(
                    seconds: resolvedDur,
                    duration: resolvedDur,
                    updated: Date(timeIntervalSince1970: 1),
                    isDeleted: false
                )
            }
            return nil
        }

        // 2. 远端时间不晚于本机 -> 保留更新的本机状态。
        if let local, remoteUpdated <= local.updated {
            return local
        }

        // 3. 远端有明确较新时间：
        // 3a. 存在未播完/重看进度时优先保留位置（未知总时长或 Played=false 均不误判为已看）。
        if hasResumePosition {
            return makeResumeSnapshot(updated: remoteUpdated)
        }
        // 3b. 远端明确为已看。
        if remote.played {
            let resolvedDur = max(effectiveDuration, 1)
            return EpisodeProgressSnapshot(
                seconds: resolvedDur,
                duration: resolvedDur,
                updated: remoteUpdated,
                isDeleted: false
            )
        }
        // 3c. 远端明确较新且未看无进度 -> 应用取消观看（清除本机旧已看/旧进度）。
        if local != nil {
            return EpisodeProgressSnapshot.cleared(at: remoteUpdated)
        }
        return nil
    }
}

/// iCloud 同步数据载体（免 Orbiray 账号，默认关闭；仅包含本机/NAS 跨设备稳定键进度、按片标志与播放偏好，不含任何凭据或媒体服务器记录）。
public struct CloudSyncPayload: Codable, Equatable, Sendable {
    public var progress: [String: EpisodeProgressSnapshot]
    public var titleFlags: [String: TitleUserFlags]
    public var trackPreferences: [String: PlaybackTrackPreference]
    public var updatedAt: Date

    public init(
        progress: [String: EpisodeProgressSnapshot] = [:],
        titleFlags: [String: TitleUserFlags] = [:],
        trackPreferences: [String: PlaybackTrackPreference] = [:],
        updatedAt: Date = Date()
    ) {
        self.progress = progress
        self.titleFlags = titleFlags
        self.trackPreferences = trackPreferences
        self.updatedAt = updatedAt
    }
}

/// 可测试的键值同步存储抽象（生产实现基于 `NSUbiquitousKeyValueStore`）。
public protocol KeyValueSyncBacking: Sendable {
    func readData(forKey key: String) -> Data?
    func writeData(_ data: Data, forKey key: String)
    @discardableResult
    func synchronize() -> Bool
}

public final class UbiquitousKeyValueSyncBacking: KeyValueSyncBacking, @unchecked Sendable {
    private let store: NSUbiquitousKeyValueStore

    public init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    public func readData(forKey key: String) -> Data? {
        store.data(forKey: key)
    }

    public func writeData(_ data: Data, forKey key: String) {
        store.set(data, forKey: key)
    }

    @discardableResult
    public func synchronize() -> Bool {
        store.synchronize()
    }
}

/// 按时间戳（last-write-wins）无损合并本地与云端状态；
/// 显式删除/取消的墓碑记录（`isDeleted = true` 或 `bookmarked/favorited = false`）若时间戳更新则严格胜出，绝不复活旧状态。
public enum CloudSyncMerger {
    public static func merge(local: CloudSyncPayload, remote: CloudSyncPayload) -> CloudSyncPayload {
        var mergedProgress = local.progress
        for (k, r) in remote.progress {
            if let l = mergedProgress[k] {
                if r.updated > l.updated {
                    mergedProgress[k] = r
                }
            } else {
                mergedProgress[k] = r
            }
        }

        var mergedFlags = local.titleFlags
        for (k, r) in remote.titleFlags {
            if let l = mergedFlags[k] {
                var chosen = r.updated > l.updated ? r : l
                // continueWatchingDismissedAt 作为单调隐藏水位线独立取较大值，避免另一设备收藏/待看覆盖掉隐藏状态（任何更新的播放记录都会自然超越该水位线重新浮出）。
                if let ld = l.continueWatchingDismissedAt, let rd = r.continueWatchingDismissedAt {
                    chosen.continueWatchingDismissedAt = max(ld, rd)
                } else {
                    chosen.continueWatchingDismissedAt = l.continueWatchingDismissedAt ?? r.continueWatchingDismissedAt
                }
                mergedFlags[k] = chosen
            } else {
                mergedFlags[k] = r
            }
        }

        var mergedPrefs = local.trackPreferences
        for (k, r) in remote.trackPreferences {
            if let l = mergedPrefs[k] {
                if r.updated > l.updated {
                    mergedPrefs[k] = r
                }
            } else {
                mergedPrefs[k] = r
            }
        }

        return CloudSyncPayload(
            progress: mergedProgress,
            titleFlags: mergedFlags,
            trackPreferences: mergedPrefs,
            updatedAt: max(local.updatedAt, remote.updatedAt)
        )
    }
}

/// 默认关闭的可选 iCloud 同步协调器。
/// - 当 `isEnabled == false` 或当前构建缺少 KVS 签名权限时，绝不读写任何云端存储。
public final class ICloudSyncCoordinator: @unchecked Sendable {
    public static let defaultKey = "orbiray.icloud.libraryState.v2"

    private let backing: any KeyValueSyncBacking
    private let storageKey: String
    private let entitlementOverride: Bool?
    private let accountOverride: Bool?
    private let appTargetEntitled: Bool
    private let lock = NSLock()
    private var enabled: Bool = false

    public init(
        backing: any KeyValueSyncBacking = UbiquitousKeyValueSyncBacking(),
        storageKey: String = ICloudSyncCoordinator.defaultKey,
        enabled: Bool = false,
        isEntitlementAvailable: Bool? = nil,
        isAccountAvailable: Bool? = nil,
        appTargetEntitled: Bool = false
    ) {
        self.backing = backing
        self.storageKey = storageKey
        self.entitlementOverride = isEntitlementAvailable
        self.accountOverride = isAccountAvailable
        self.appTargetEntitled = appTargetEntitled
        self.enabled = enabled
    }

    public var availability: ICloudAvailability {
        let entitled = entitlementOverride ?? ICloudEntitlementProbe.hasKVSEntitlement(appTargetEntitled: appTargetEntitled)
        guard entitled else { return .missingEntitlement }
        // 若测试显式注入 isEntitlementAvailable == true 且未指定 accountOverride，允许内存 mock 同步；生产环境严格检查 iCloud 账号。
        let hasAccount: Bool
        if let accountOverride {
            hasAccount = accountOverride
        } else if entitlementOverride == true {
            hasAccount = true
        } else {
            hasAccount = ICloudEntitlementProbe.hasSignedInICloudAccount()
        }
        guard hasAccount else { return .accountUnavailable }
        return .available
    }

    public var isEntitlementAvailable: Bool {
        availability == .available
    }

    public var isEnabled: Bool {
        lock.withLock { enabled }
    }

    public func setEnabled(_ value: Bool) {
        lock.withLock { enabled = value }
    }

    /// 拉取云端数据并与本地合并；若同步未开启或缺少 KVS 签名权限，直接原样返回本地数据且不访问云端。
    public func pullAndMerge(local: CloudSyncPayload) -> (merged: CloudSyncPayload, changed: Bool, synced: Bool) {
        guard isEnabled, isEntitlementAvailable else {
            return (local, false, false)
        }
        let synced = backing.synchronize()
        guard let data = backing.readData(forKey: storageKey),
              let remote = try? JSONDecoder().decode(CloudSyncPayload.self, from: data) else {
            return (local, false, synced)
        }
        let merged = CloudSyncMerger.merge(local: local, remote: remote)
        let changed = (merged.progress != local.progress) ||
            (merged.titleFlags != local.titleFlags) ||
            (merged.trackPreferences != local.trackPreferences)
        return (merged, changed, synced)
    }

    /// 将本地状态与云端合并后推送；若同步未开启或缺少 KVS 签名权限，直接返回 false 且不写入云端。
    @discardableResult
    public func push(local: CloudSyncPayload) -> (merged: CloudSyncPayload, pushed: Bool) {
        guard isEnabled, isEntitlementAvailable else {
            return (local, false)
        }
        let merged: CloudSyncPayload
        if let data = backing.readData(forKey: storageKey),
           let remote = try? JSONDecoder().decode(CloudSyncPayload.self, from: data) {
            merged = CloudSyncMerger.merge(local: local, remote: remote)
        } else {
            merged = local
        }
        guard let encoded = try? JSONEncoder().encode(merged) else {
            return (merged, false)
        }
        if encoded.count <= 950_000 {
            backing.writeData(encoded, forKey: storageKey)
            return (merged, backing.synchronize())
        }
        var trimmed = merged
        let sortedPrefKeys = trimmed.trackPreferences.sorted { $0.value.updated > $1.value.updated }.prefix(200).map(\.key)
        let keepSet = Set(sortedPrefKeys)
        trimmed.trackPreferences = trimmed.trackPreferences.filter { keepSet.contains($0.key) }
        guard let smaller = try? JSONEncoder().encode(trimmed), smaller.count <= 950_000 else {
            return (merged, false)
        }
        backing.writeData(smaller, forKey: storageKey)
        return (trimmed, backing.synchronize())
    }
}
