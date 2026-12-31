import CryptoKit
import Combine
import CorePlayer
import Foundation
import PlatformHUD
import SharedUI
import SwiftUI
import VFSKit

/// 运行时路径与环境配置：
/// 仅在 `#if DEBUG` 下支持环境变量覆盖本机配置目录，便于后台自动化验收且不污染真实用户数据。
public struct AppRuntimeEnvironment: Sendable {

    public let profileDirectory: URL
    public let useIsolatedFileTokenStore: Bool
    public let initialMediaDirectory: URL

    public static func current() -> AppRuntimeEnvironment {
        #if os(tvOS)
        let directory: FileManager.SearchPathDirectory = .cachesDirectory
        #else
        let directory: FileManager.SearchPathDirectory = .applicationSupportDirectory
        #endif
        let defaultAppSupport = FileManager.default
            .urls(for: directory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Orbiray", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("Orbiray", isDirectory: true)

        #if os(macOS)
        let defaultMediaDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let fallbackMediaDir = FileManager.default.fileExists(atPath: defaultMediaDir.path)
            ? defaultMediaDir
            : FileManager.default.homeDirectoryForCurrentUser
        #else
        let fallbackMediaDir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.temporaryDirectory
        #endif

        #if DEBUG
        let env = ProcessInfo.processInfo.environment

        let envProfile = env["ORBIRAY_DEBUG_PROFILE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileDir: URL
        let isolatedTokenStore: Bool
        if let envProfile, !envProfile.isEmpty {
            profileDir = URL(fileURLWithPath: envProfile, isDirectory: true)
            isolatedTokenStore = true
        } else {
            profileDir = defaultAppSupport
            isolatedTokenStore = false
        }

        let envMedia = env["ORBIRAY_DEBUG_INITIAL_MEDIA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialMedia: URL
        if let envMedia, !envMedia.isEmpty {
            initialMedia = URL(fileURLWithPath: envMedia, isDirectory: true)
        } else {
            initialMedia = fallbackMediaDir
        }

        return AppRuntimeEnvironment(
            profileDirectory: profileDir,
            useIsolatedFileTokenStore: isolatedTokenStore,
            initialMediaDirectory: initialMedia
        )
        #else
        return AppRuntimeEnvironment(
            profileDirectory: defaultAppSupport,
            useIsolatedFileTokenStore: false,
            initialMediaDirectory: fallbackMediaDir
        )
        #endif
    }
}

private struct PersistedAppPreferences: Codable {
    var preferNativeDolbyMode: Bool
    var iCloudSyncEnabled: Bool?
    var mediaServerSyncEnabled: Bool?
}

@MainActor
public final class OrbirayAppState: ObservableObject {
    // MARK: - Published State

    @Published public var preferNativeDolbyMode: Bool {
        didSet { savePreferences() }
    }

    @Published public var iCloudSyncEnabled: Bool {
        didSet {
            if iCloudSyncEnabled && !isICloudSyncAvailable {
                iCloudSyncEnabled = false
                iCloudSyncCoordinator.setEnabled(false)
                syncStatusMessage = iCloudUnavailableMessage()
                return
            }
            iCloudSyncCoordinator.setEnabled(iCloudSyncEnabled)
            savePreferences()
            if iCloudSyncEnabled {
                Task { await syncWithICloud() }
            } else {
                debouncedICloudPushTask?.cancel()
                debouncedICloudPushTask = nil
                syncStatusMessage = uiText("iCloud 同步已关闭。", "iCloud sync is off.")
            }
        }
    }

    /// 退后台或退出前立即落盘挂起的心跳进度与防抖 iCloud 推送，避免丢失最后几秒观看记录；无脏数据时跳过冗余写盘。
    public func flushPendingPersistenceAndSync() {
        if hasPendingProgressDiskWrite {
            persistProgressToDisk(syncMirror: true, asyncBackground: false)
        }
        if debouncedICloudPushTask != nil {
            debouncedICloudPushTask?.cancel()
            debouncedICloudPushTask = nil
            scheduleICloudPushIfEnabled(immediate: true)
        }
    }

    public var iCloudAvailability: ICloudAvailability {
        iCloudSyncCoordinator.availability
    }

    public var isICloudSyncAvailable: Bool {
        iCloudSyncCoordinator.isEntitlementAvailable
    }

    private func iCloudUnavailableMessage() -> String {
        switch iCloudSyncCoordinator.availability {
        case .available:
            return ""
        case .missingEntitlement:
            return uiText("当前构建未启用 iCloud KVS 签名权限（可选通过 iCloudSync.xcconfig 启用），iCloud 同步已禁用。", "iCloud KVS entitlement is not enabled in this build (opt in with iCloudSync.xcconfig). iCloud sync is disabled.")
        case .accountUnavailable:
            return uiText("当前设备未登录 iCloud 账号或未开启 iCloud 云盘，iCloud 同步暂不可用。", "No active iCloud account on this device. iCloud sync is unavailable.")
        }
    }

    @Published public var mediaServerSyncEnabled: Bool {
        didSet {
            savePreferences()
            if mediaServerSyncEnabled {
                syncStatusMessage = uiText("媒体服务器进度与已看同步已开启（需明确用户身份）。", "Media server progress & watched sync enabled (explicit user identity required).")
            } else {
                syncStatusMessage = uiText("媒体服务器同步已关闭。", "Media server sync is off.")
            }
        }
    }

    @Published public private(set) var syncStatusMessage: String = ""
    @Published public private(set) var hasSavedOpenSubtitlesKey: Bool = false
    @Published public private(set) var offlineDownloads: [OfflineDownloadItem] = []
    @Published public private(set) var offlineStorageSummary: String = ""

    @Published public var libraryErrorMessage: String?
    @Published public var lastPlaybackErrorMessage: String?

    @Published public private(set) var sourceRows: [MediaSourceRowViewModel] = []
    @Published public private(set) var networkSources: [NetworkMediaSourceConfig] = []
    @Published public private(set) var networkScanSummaries: [String: String] = [:]
    @Published public private(set) var scanningNetworkSourceIDs: Set<String> = []
    @Published public private(set) var isBootstrappingLibrary: Bool = false
    @Published public private(set) var directoryCacheVersion: Int = 0
    private var periodicScanTask: Task<Void, Never>?
    private var lastScannedFingerprints: [String: [String: String]] = [:]
    private var hasLoadedScanFingerprints = false
    private var scanFingerprintsURL: URL {
        runtimeEnvironment.profileDirectory.appendingPathComponent("scan-fingerprints.json")
    }

    private func loadScanFingerprintsIfNeeded() {
        guard !hasLoadedScanFingerprints else { return }
        hasLoadedScanFingerprints = true
        guard let data = try? Data(contentsOf: scanFingerprintsURL),
              let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) else {
            return
        }
        for (sourceId, map) in decoded where lastScannedFingerprints[sourceId] == nil {
            lastScannedFingerprints[sourceId] = map
        }
    }

    private func persistScanFingerprints() {
        let snapshot = lastScannedFingerprints
        let targetURL = scanFingerprintsURL
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoded = try JSONEncoder().encode(snapshot)
                try encoded.write(to: targetURL, options: .atomic)
            } catch {
                // Fingerprints are an optimization cache; write failures are non-fatal.
            }
        }
    }

    public func startPeriodicLibraryScan(intervalSeconds: TimeInterval = 3600) {
        periodicScanTask?.cancel()
        let safeInterval = max(60, intervalSeconds)
        periodicScanTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(safeInterval)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.rescanAll(fullRescan: false)
            }
        }
    }

    public func stopPeriodicLibraryScan() {
        periodicScanTask?.cancel()
        periodicScanTask = nil
    }
    @Published public private(set) var isSourcesBusy: Bool = false
    @Published public var sourcesStatusMessage: String?
    @Published public var sourcesErrorMessage: String?

    @Published public private(set) var activeNetworkSource: NetworkMediaSourceConfig?
    @Published public private(set) var remoteBrowserBreadcrumbs: [(title: String, path: String)] = []
    @Published public private(set) var remoteBrowserEntries: [VFSEntry] = []
    @Published public private(set) var isRemoteBrowserLoading: Bool = false
    @Published public var remoteBrowserErrorMessage: String?
    @Published public var pendingSwitchToSourcesSidebar: Bool = false

    @Published public var currentBrowserPath: String = ""
    @Published public private(set) var browserBreadcrumbs: [(title: String, path: String)] = []
    @Published public var browserEntries: [VFSEntry] = []
    @Published public var isLoadingBrowser: Bool = false
    @Published public var browserErrorMessage: String?
    /// 同步内存态目录展示快照（按「源 + 路径 + 列表/网格模式」隔离）：
    /// 从剧集/子目录返回父目录时在同帧零等待恢复父目录内容，杜绝「当前目录为空」闪烁。
    private var remoteDisplaySnapshotCache: [String: [VFSEntry]] = [:]
    private var localDisplaySnapshotCache: [String: [VFSEntry]] = [:]
    private var localDirectoryRequest = UUID()

    @Published public private(set) var hasSavedTMDBAPIKey: Bool = false
    @Published public private(set) var needsTMDBKeychainAuthorization: Bool = false
    @Published public private(set) var metadataCacheSummary: String = uiText("尚未缓存影片元数据")

    // MARK: - Services

    public let runtimeEnvironment: AppRuntimeEnvironment
    public let libraryPlayerController: PlayerSessionController
    public let loopbackProxy: LocalHTTPStreamProxy
    public let bindingStore: SourceDirectoryBindingStore
    public let networkSourceStore: LocalNetworkSourceStore
    public let tmdbMetadataCache: TMDBMetadataCacheService
    public let onlineSubtitleService: OnlineSubtitleService
    public let offlineDownloadEngine: OfflineDownloadEngine
    public let iCloudSyncCoordinator: ICloudSyncCoordinator
    public let persistentStateMirror: BoundedPersistentStateMirror?
    private var iCloudObserver: NSObjectProtocol?
    private var authorizedSecrets: [String: NetworkSourceSecret] = [:]
    private var mediaServerSyncSessions: [String: NetworkSourceSession] = [:]
    private var activeMediaServerPlayItems: Set<String> = []

    private func credential(_ id: String, interactive: Bool = false) throws -> NetworkSourceSecret? {
        #if os(macOS)
        if let store = networkCredentialStore as? KeychainNetworkSourceCredentialStore {
            if let cached = authorizedSecrets[id] { return cached }
            do { return try store.silentSecret(for: id) }
            catch {
                guard interactive else { throw error }
                let value = try store.loadSecret(for: id)
                authorizedSecrets[id] = value
                return value
            }
        }
        #endif
        return try networkCredentialStore.loadSecret(for: id)
    }

    private let networkCredentialStore: any NetworkSourceCredentialStoreProtocol
    private static let tmdbCredentialAccountKey = "__orbiray_tmdb_api_key__"
    private static let openSubtitlesCredentialAccountKey = "__orbiray_opensubtitles_api_key__"

    private struct ActivePlaybackSessionEntry {
        let headers: [String: String]?
        let externalSubtitles: @Sendable () async -> [SubtitleChoice]
        let onRelease: @Sendable () async -> Void
    }

    private let directoryCache: DirectoryCache
    private var directoryRequest = UUID()
    private var directoryRead: Task<[VFSEntry], Error>?
    private var directoryTimeout: Task<Void, Never>?
    private var cacheBrowser = false
    private var activeNetworkSession: NetworkSourceSession?
    private var makeBrowserSession: (() -> NetworkSourceSession)?

    private func replaceBlockedSMBSession() {
        guard activeNetworkSource?.protocolKind == .smb, let makeBrowserSession else { return }
        let old = activeNetworkSession
        activeNetworkSession = makeBrowserSession()
        Task { await old?.disconnect() }
    }
    private var activePlaybackSessions: [String: ActivePlaybackSessionEntry] = [:]

    private let preferencesFileURL: URL
    private let sessionConfiguration: URLSessionConfiguration
    private var localVFS: LocalVFS
    public init(
        runtimeEnvironment: AppRuntimeEnvironment = .current(),
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        skipAutoBootstrap: Bool = false,
        cloudSyncCoordinator: ICloudSyncCoordinator? = nil,
        persistentStateMirror: BoundedPersistentStateMirror? = nil
    ) {
        self.sessionConfiguration = sessionConfiguration
        self.runtimeEnvironment = runtimeEnvironment
        self.libraryPlayerController = PlayerSessionController()
        self.loopbackProxy = LocalHTTPStreamProxy()

        let profileDir = runtimeEnvironment.profileDirectory
        let base = runtimeEnvironment.useIsolatedFileTokenStore ? profileDir :
            (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? profileDir)
        directoryCache = DirectoryCache(root: base.appendingPathComponent("Orbiray/RemoteDirectories"))
        let prefURL = profileDir.appendingPathComponent("preferences.json")
        self.preferencesFileURL = prefURL
        let networkSourcesFileURL = profileDir.appendingPathComponent("network-sources.json")
        #if os(tvOS)
        let resolvedMirror = persistentStateMirror ?? (runtimeEnvironment.useIsolatedFileTokenStore ? nil : BoundedPersistentStateMirror())
        #else
        let resolvedMirror = persistentStateMirror
        #endif
        self.persistentStateMirror = resolvedMirror

        // 若缓存目录被系统回收或 JSON 文件损坏，自动从有界持久化镜像恢复，并在 tvOS 首次迁移旧版标准域来源记录。
        let initialMirrorSnapshot = resolvedMirror?.load()
        try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        let diskPrefs: PersistedAppPreferences? = {
            guard let data = try? Data(contentsOf: prefURL) else { return nil }
            return try? JSONDecoder().decode(PersistedAppPreferences.self, from: data)
        }()
        let restoredPrefs: PersistedAppPreferences? = {
            if let diskPrefs { return diskPrefs }
            guard let prefData = initialMirrorSnapshot?.preferencesData,
                  let decoded = try? JSONDecoder().decode(PersistedAppPreferences.self, from: prefData) else {
                return nil
            }
            try? prefData.write(to: prefURL, options: .atomic)
            return decoded
        }()

        let diskSourcesValid: Bool = {
            guard let data = try? Data(contentsOf: networkSourcesFileURL) else { return false }
            return (try? JSONDecoder().decode([NetworkMediaSourceConfig].self, from: data)) != nil
        }()
        var migratedLegacySourcesData: Data? = nil
        if !diskSourcesValid {
            if let mirrorSources = initialMirrorSnapshot?.networkSourcesData,
               (try? JSONDecoder().decode([NetworkMediaSourceConfig].self, from: mirrorSources)) != nil {
                try? mirrorSources.write(to: networkSourcesFileURL, options: .atomic)
            } else {
                #if os(tvOS)
                if !runtimeEnvironment.useIsolatedFileTokenStore,
                   let legacyData = UserDefaults.standard.data(forKey: LocalNetworkSourceStore.legacyTVOSDefaultsKey),
                   (try? JSONDecoder().decode([NetworkMediaSourceConfig].self, from: legacyData)) != nil {
                    try? legacyData.write(to: networkSourcesFileURL, options: .atomic)
                    migratedLegacySourcesData = legacyData
                }
                #endif
            }
        }

        self.bindingStore = SourceDirectoryBindingStore(
            storageURL: profileDir.appendingPathComponent("source-bindings.json")
        )
        self.networkSourceStore = LocalNetworkSourceStore(
            storageURL: networkSourcesFileURL
        )
        self.tmdbMetadataCache = TMDBMetadataCacheService(
            cacheDirectory: profileDir.appendingPathComponent("metadata-cache", isDirectory: true), urlSession: URLSession(configuration: sessionConfiguration)
        )
        self.onlineSubtitleService = OnlineSubtitleService(
            cacheDirectory: profileDir.appendingPathComponent("downloaded-subtitles", isDirectory: true),
            urlSession: URLSession(configuration: sessionConfiguration)
        )
        self.offlineDownloadEngine = OfflineDownloadEngine(
            storageDirectory: profileDir.appendingPathComponent("offline-downloads", isDirectory: true)
        )
        if runtimeEnvironment.useIsolatedFileTokenStore {
            self.networkCredentialStore = FileNetworkSourceCredentialStore(
                fileURL: profileDir.appendingPathComponent("network-source-secrets.json")
            )
        } else {
            self.networkCredentialStore = KeychainNetworkSourceCredentialStore()
        }

        let loadedPrefs = restoredPrefs

        self.preferNativeDolbyMode = loadedPrefs?.preferNativeDolbyMode ?? false
        let persistedICloud = loadedPrefs?.iCloudSyncEnabled ?? false
        let initialServerSync = loadedPrefs?.mediaServerSyncEnabled ?? false
        #if ORBIRAY_ICLOUD_SYNC_ENTITLED
        let appTargetEntitled = true
        #else
        let appTargetEntitled = false
        #endif
        let coordinator = cloudSyncCoordinator ?? ICloudSyncCoordinator(
            enabled: false,
            appTargetEntitled: appTargetEntitled
        )
        let effectiveICloud = persistedICloud && coordinator.isEntitlementAvailable
        coordinator.setEnabled(effectiveICloud)
        self.iCloudSyncCoordinator = coordinator
        self.iCloudSyncEnabled = effectiveICloud
        self.mediaServerSyncEnabled = initialServerSync
        self.localVFS = LocalVFS(rootURL: runtimeEnvironment.initialMediaDirectory)
        if coordinator.availability != .available {
            self.syncStatusMessage = iCloudUnavailableMessage()
        }
        let mirrorFallback = initialMirrorSnapshot
        if let data = try? Data(contentsOf: progressURL),
           let decoded = try? JSONDecoder().decode([String: EpisodeProgressSnapshot].self, from: data) {
            progress = decoded
        } else if let restored = mirrorFallback?.progress, !restored.isEmpty {
            progress = restored
            persistProgressToDisk(syncMirror: false)
        }
        if let data = try? Data(contentsOf: titleFlagsURL),
           let decoded = try? JSONDecoder().decode([String: TitleUserFlags].self, from: data) {
            titleFlags = decoded
            publishTitleFlags()
        } else if let restored = mirrorFallback?.titleFlags, !restored.isEmpty {
            titleFlags = restored
            publishTitleFlags()
            persistTitleFlagsToDisk(syncMirror: false)
        }
        if let data = try? Data(contentsOf: trackPreferencesURL),
           let decoded = try? JSONDecoder().decode([String: PlaybackTrackPreference].self, from: data) {
            trackPreferences = decoded
        } else if let restored = mirrorFallback?.trackPreferences, !restored.isEmpty {
            trackPreferences = restored
            persistTrackPreferencesToDisk(syncMirror: false)
        }
        if let migratedLegacySourcesData {
            if let resolvedMirror {
                var snap = initialMirrorSnapshot ?? BoundedPersistentStateMirror.Snapshot()
                snap.networkSourcesData = migratedLegacySourcesData
                snap.updatedAt = Date()
                if resolvedMirror.save(snap) {
                    #if os(tvOS)
                    UserDefaults.standard.removeObject(forKey: LocalNetworkSourceStore.legacyTVOSDefaultsKey)
                    #endif
                }
            }
        }
        iCloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.iCloudSyncEnabled else { return }
                await self.syncWithICloud()
            }
        }
        self.isBootstrappingLibrary = !skipAutoBootstrap
        if !skipAutoBootstrap {
            Task { [weak self] in
                await self?.bootstrapInBackground()
            }
        }
    }

    deinit {
        if let observer = iCloudObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        scopedFolder?.stopAccessingSecurityScopedResource()
    }

    private let device = "local-device"
    private var localSources: [NetworkMediaSourceConfig] = []
    private var hasLoadedLocalSources = false
    private var hasLoadedNetworkSources = false
    private var allSources: [NetworkMediaSourceConfig] { networkSources + localSources }
    private var scans: [String: Task<Void, Never>] = [:]
    private var progress = [String: EpisodeProgressSnapshot]()
    private var titleFlags = [String: TitleUserFlags]()
    private var trackPreferences = [String: PlaybackTrackPreference]()
    private var cachedCrossDevicePayload = CloudSyncPayload()
    @Published public private(set) var watching: [String: Double] = [:]
    @Published public private(set) var watchingSeasons: [String: Int] = [:]
    @Published public private(set) var cardWatching: [String: Double] = [:]
    @Published public private(set) var unwatchedCounts: [String: Int] = [:]
    @Published public private(set) var seasonUnwatchedCounts: [String: Int] = [:]
    @Published public private(set) var watchingUpdatedAt: [String: Date] = [:]
    @Published public private(set) var watchingEpisodeCaption: [String: String] = [:]
    @Published public private(set) var watchedTitleIDs: Set<String> = []
    /// 卡片维度已看集合：电影使用 `title.id`，剧集按季使用 `"\(title.id)#s\(season)"`。
    @Published public private(set) var watchedCardIDs: Set<String> = []
    /// 每次播放进度/已看状态变动递增，驱动本地与远端文件浏览器及详情页实时刷新。
    @Published public private(set) var progressVersion: UInt64 = 0
    @Published public private(set) var bookmarkedTitleIDs: Set<String> = []
    @Published public private(set) var favoritedTitleIDs: Set<String> = []
    @Published public private(set) var onlineSubtitleCacheSummary: String = ""
    public static let completionThreshold: Double = 0.90

    /// O(1) 主线程快速索引，避免 15s 心跳与 SwiftUI 卡片渲染期间对全库线性扫描和重复 SHA256。
    private var titleBySourceAndPath: [String: GalleryTitle] = [:]
    private var playbackIDCache: [String: String] = [:]
    private var debouncedICloudPushTask: Task<Void, Never>?
    private var isApplyingCachedICloudPayload = false
    private var companionSubtitleTasks: [String: Task<Void, Never>] = [:]
    private final class LockedProgressWriteGate: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0

        func next() -> UInt64 {
            lock.lock()
            generation &+= 1
            let gen = generation
            lock.unlock()
            return gen
        }

        func isCurrent(_ gen: UInt64) -> Bool {
            lock.lock()
            let current = (generation == gen)
            lock.unlock()
            return current
        }
    }

    private let progressWriteQueue = DispatchQueue(label: "com.orbiray.progress-disk", qos: .utility)
    private let progressWriteGate = LockedProgressWriteGate()
    private var hasPendingProgressDiskWrite = false

    private func rebuildGalleryLookupIndexes() {
        var map: [String: GalleryTitle] = Dictionary(minimumCapacity: galleryTitles.count * 2)
        var freshPlaybackIDs: [String: String] = Dictionary(minimumCapacity: galleryTitles.count * 2)
        for title in galleryTitles {
            for files in title.seasons.values {
                for file in files {
                    let composite = "\(title.sourceKey)\0\(file.relativePath)"
                    map[composite] = title
                    freshPlaybackIDs[composite] = playbackIDCache[composite]
                        ?? Self.computePlaybackID(title.sourceKey, relativePath: file.relativePath)
                }
            }
        }
        titleBySourceAndPath = map
        playbackIDCache = freshPlaybackIDs
    }

    private func isCompleted(_ position: EpisodeProgressSnapshot) -> Bool {
        position.isCompleted(threshold: Self.completionThreshold)
    }

    private func publishTitleFlags() {
        bookmarkedTitleIDs = Set(titleFlags.filter { $0.value.bookmarked }.keys)
        favoritedTitleIDs = Set(titleFlags.filter { $0.value.favorited }.keys)
    }

    private func updatePersistentMirrorIfNeeded() {
        guard let mirror = persistentStateMirror else { return }
        let livePrefs = PersistedAppPreferences(
            preferNativeDolbyMode: preferNativeDolbyMode,
            iCloudSyncEnabled: iCloudSyncEnabled,
            mediaServerSyncEnabled: mediaServerSyncEnabled
        )
        let prefData = try? JSONEncoder().encode(livePrefs)
        let networkSourcesFileURL = runtimeEnvironment.profileDirectory.appendingPathComponent("network-sources.json")
        let sourcesData: Data?
        if hasLoadedNetworkSources {
            sourcesData = try? JSONEncoder().encode(networkSources)
        } else if let disk = try? Data(contentsOf: networkSourcesFileURL),
                  (try? JSONDecoder().decode([NetworkMediaSourceConfig].self, from: disk)) != nil {
            sourcesData = disk
        } else {
            sourcesData = mirror.load()?.networkSourcesData
        }
        let snapshot = BoundedPersistentStateMirror.Snapshot(
            preferencesData: prefData,
            networkSourcesData: sourcesData,
            progress: progress,
            titleFlags: titleFlags,
            trackPreferences: trackPreferences,
            updatedAt: Date()
        )
        _ = mirror.save(snapshot)
    }

    private func persistProgressToDisk(syncMirror: Bool = true, asyncBackground: Bool = false) {
        let snapshot = progress
        let url = progressURL
        let gate = progressWriteGate
        let gen = gate.next()
        if asyncBackground {
            hasPendingProgressDiskWrite = true
            progressWriteQueue.async {
                guard gate.isCurrent(gen) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let encoded = try? JSONEncoder().encode(snapshot), gate.isCurrent(gen) {
                    try? encoded.write(to: url, options: .atomic)
                }
            }
            return
        }
        hasPendingProgressDiskWrite = false
        var writeError: Error?
        progressWriteQueue.sync {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if writeError != nil {
            libraryErrorMessage = uiText("无法保存本机播放进度")
        }
        if syncMirror { updatePersistentMirrorIfNeeded() }
    }

    private func persistTitleFlagsToDisk(syncMirror: Bool = true) {
        do {
            try FileManager.default.createDirectory(at: titleFlagsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(titleFlags).write(to: titleFlagsURL, options: .atomic)
        } catch {
            libraryErrorMessage = uiText("无法保存待看与收藏状态")
        }
        if syncMirror { updatePersistentMirrorIfNeeded() }
    }

    private func persistTrackPreferencesToDisk(syncMirror: Bool = true) {
        do {
            try FileManager.default.createDirectory(at: trackPreferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(trackPreferences).write(to: trackPreferencesURL, options: .atomic)
        } catch {
            libraryErrorMessage = uiText("无法保存每片轨道偏好")
        }
        if syncMirror { updatePersistentMirrorIfNeeded() }
    }

    private func updateWatching() {
        var values = [String: Double]()
        var activeSeasons = [String: Int]()
        var perCardWatching = [String: Double]()
        var unwatched = [String: Int]()
        var perSeasonUnwatched = [String: Int]()
        var updatedDates = [String: Date]()
        var captions = [String: String]()
        var watchedTitles = Set<String>()
        var watchedCards = Set<String>()
        let hasGlobalProgress = !progress.isEmpty
        for title in galleryTitles {
            // 先用零正则快路径探测该片是否有任何观看记录；无记录的剧集 O(1) 读取预计算逻辑集数，避免主线程重复正则与排序。
            var progressByPath: [String: EpisodeProgressSnapshot] = [:]
            if hasGlobalProgress {
                for files in title.seasons.values {
                    for file in files {
                        if let rec = progress[playbackID(title.sourceKey, file)] {
                            progressByPath[file.relativePath] = rec
                        }
                    }
                }
            }
            let summary = NextEpisodeResolver.summarize(
                for: title,
                threshold: Self.completionThreshold,
                hasAnyProgress: !progressByPath.isEmpty,
                progress: { file in progressByPath[file.relativePath] }
            )
            let dismissedAt = titleFlags[title.id]?.continueWatchingDismissedAt
            let isDismissed: Bool = {
                guard let dismissedAt, let lastUpdated = summary.overall?.lastUpdated else { return false }
                return lastUpdated <= dismissedAt
            }()
            if title.isSeries {
                for (seasonNum, count) in summary.perSeasonUnwatched {
                    perSeasonUnwatched["\(title.id)#s\(seasonNum)"] = count
                }
                if !isDismissed {
                    for (seasonNum, fraction) in summary.perSeasonWatching {
                        perCardWatching["\(title.id)#s\(seasonNum)"] = fraction
                    }
                }
                for seasonNum in summary.watchedSeasons {
                    watchedCards.insert("\(title.id)#s\(seasonNum)")
                }
                if summary.totalUnwatched > 0 {
                    unwatched[title.id] = summary.totalUnwatched
                }
            } else if summary.isWatched {
                watchedCards.insert(title.id)
            }
            if summary.isWatched {
                watchedTitles.insert(title.id)
            }
            if !isDismissed,
               let recommendation = summary.overall,
               recommendation.isContinueWatching,
               let fraction = recommendation.progressFraction {
                values[title.id] = fraction
                if let lastUpdated = recommendation.lastUpdated {
                    updatedDates[title.id] = lastUpdated
                    if title.isSeries {
                        updatedDates["\(title.id)#s\(recommendation.season)"] = lastUpdated
                    }
                }
                let recSnap = progressByPath[recommendation.entry.relativePath]
                let remainingMinutes: Int? = {
                    guard let recSnap, recSnap.duration > 0, !recSnap.isCompleted(threshold: Self.completionThreshold) else { return nil }
                    let rem = max(0, recSnap.duration - recSnap.seconds)
                    return rem >= 60 ? Int((rem / 60.0).rounded()) : (rem > 5 ? 1 : nil)
                }()
                let epTag: String? = {
                    guard title.isSeries else { return nil }
                    if let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: recommendation.entry) {
                        return String(format: "S%02dE%02d", se.season, se.episode)
                    }
                    return GalleryTitle.seasonLabel(recommendation.season)
                }()
                var captionParts: [String] = []
                if let epTag { captionParts.append(epTag) }
                if let mins = remainingMinutes {
                    captionParts.append(uiText("剩余 \(mins) 分钟", "\(mins)m left"))
                } else if title.isSeries {
                    captionParts.append(uiText("下一集", "Next Episode"))
                }
                if !captionParts.isEmpty {
                    let cap = captionParts.joined(separator: " · ")
                    captions[title.id] = cap
                    if title.isSeries {
                        captions["\(title.id)#s\(recommendation.season)"] = cap
                    }
                }
                if title.isSeries {
                    activeSeasons[title.id] = recommendation.season
                } else {
                    perCardWatching[title.id] = fraction
                }
            }
        }
        if watching != values { watching = values }
        if watchingSeasons != activeSeasons { watchingSeasons = activeSeasons }
        if cardWatching != perCardWatching { cardWatching = perCardWatching }
        if unwatchedCounts != unwatched { unwatchedCounts = unwatched }
        if seasonUnwatchedCounts != perSeasonUnwatched { seasonUnwatchedCounts = perSeasonUnwatched }
        if watchingUpdatedAt != updatedDates { watchingUpdatedAt = updatedDates }
        if watchingEpisodeCaption != captions { watchingEpisodeCaption = captions }
        if watchedTitleIDs != watchedTitles { watchedTitleIDs = watchedTitles }
        if watchedCardIDs != watchedCards { watchedCardIDs = watchedCards }
        publishEcosystemSnapshots()
    }

    private func publishEcosystemSnapshots() {
        OrbiraySharedSnapshotStore.shared.updateSnapshot(
            titles: galleryTitles,
            watching: watching,
            watchingUpdatedAt: watchingUpdatedAt,
            watchingCaptions: watchingEpisodeCaption,
            watchingSeasons: watchingSeasons
        )
        OrbiraySpotlightIndexer.shared.indexTitles(galleryTitles)
    }
    private var progressURL: URL { runtimeEnvironment.profileDirectory.appendingPathComponent("local-progress.json") }
    private var titleFlagsURL: URL { runtimeEnvironment.profileDirectory.appendingPathComponent("title-flags.json") }
    private var trackPreferencesURL: URL { runtimeEnvironment.profileDirectory.appendingPathComponent("playback-preferences.json") }
    public var hasCompletedInitialSourceLoad: Bool { hasLoadedNetworkSources && hasLoadedLocalSources }
    private var inFlightGalleryRefresh: Task<Void, Never>?
    private var pendingGalleryRefresh = false
    private var pendingGalleryTriggerBackfill = false

    private func bootstrapInBackground() async {
        defer { isBootstrappingLibrary = false }
        // 1. 并行读取网络源与本机源配置，避免串行瀑布阻塞冷启动主屏幕首屏展示。
        async let loadedNetwork = networkSourceStore.all()
        async let loadedBindings: [String: SourceDirectoryBinding] = {
            await bindingStore.adoptSingleProfile(on: device)
            return await bindingStore.allBindings(forUserId: device)
        }()
        let (netSources, localBindings) = await (loadedNetwork, loadedBindings)
        networkSources = netSources
        hasLoadedNetworkSources = true
        localSources = localBindings.values.sorted { $0.updatedAt < $1.updatedAt }.map {
            NetworkMediaSourceConfig(id: $0.sourceId, name: URL(fileURLWithPath: $0.displayPath).lastPathComponent,
                                     protocolKind: .local, host: "", rootPath: $0.displayPath)
        }
        hasLoadedLocalSources = true
        updateRows()

        // 2. 立即渲染本地已缓存的主屏幕海报墙（命中单文件快照 <20ms），暂缓后台联网补齐与增量扫描。
        await refreshGallery(triggerBackfill: false)
        isBootstrappingLibrary = false

        // 3. 让主屏幕首帧和可见缩略图先完成绘制，再启动后台清理、增量扫描、iCloud 与多语言补齐。
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }

        loadScanFingerprintsIfNeeded()
        await pruneStaleGallerySourcesIfReady()
        if !galleryTitles.isEmpty {
            scheduleLocalizedBackfill()
        }
        await refreshMetadataCacheSummary()
        await refreshOfflineDownloads()
        await refreshOnlineSubtitleCacheSummary()
        refreshSavedOpenSubtitlesKeyStatus()
        if iCloudSyncEnabled {
            await syncWithICloud()
        }
        #if os(macOS) && DEBUG
        await checkDebugOpenSMBFromStdinIfRequested()
        #endif
        await configureTranslations()
        // 冷启动使用增量扫描（保留手动刷新按钮的 fullRescan: true），避免每次打开都全盘重写与重复刮削。
        rescanAll(fullRescan: false)
        // Previously indexed sources may be offline. Repair using the saved media IDs.
        for title in galleryTitles where title.poster == nil {
            guard !Task.isCancelled else { return }
            if let first = title.seasonNumbers.first, let file = title.seasons[first]?.first,
               await tmdbMetadataCache.repairIndexedPoster(for: file, apiKey: currentTMDBAPIKey(), sourceKey: title.sourceKey) {
                await refreshGallery()
            }
        }
    }

    public func refreshSources() async {
        await bindingStore.adoptSingleProfile(on: device)
        let bindings = await bindingStore.allBindings(forUserId: device)
        let mapped = bindings.values.sorted { $0.updatedAt < $1.updatedAt }.map {
            NetworkMediaSourceConfig(id: $0.sourceId, name: URL(fileURLWithPath: $0.displayPath).lastPathComponent,
                                     protocolKind: .local, host: "", rootPath: $0.displayPath)
        }
        if localSources != mapped {
            localSources = mapped
        }
        hasLoadedLocalSources = true
        updateRows()
        await pruneStaleGallerySourcesIfReady()
    }

    private func updateRows() {
        sourceRows = localSources.map {
            MediaSourceRowViewModel(id: $0.id, name: $0.name, protocolName: "local", boundLocalPath: $0.rootPath,
                                   lastScanSummary: networkScanSummaries[$0.id], isScanning: scanningNetworkSourceIDs.contains($0.id))
        }
    }

    public func addLocalFolderSource(folderURL: URL) async {
        let id = localSources.first { $0.rootPath == folderURL.standardizedFileURL.path }?.id ?? UUID().uuidString
        await rebindLocalFolder(sourceId: id, folderURL: folderURL)
    }

    public func rebindLocalFolder(sourceId: String, folderURL: URL) async {
        let access = folderURL.startAccessingSecurityScopedResource()
        defer { if access { folderURL.stopAccessingSecurityScopedResource() } }
        do {
            _ = try await bindingStore.bind(url: folderURL, userId: device, sourceId: sourceId)
            await refreshSources()
            await refreshGallery()
            scheduleScan(sourceId, restart: true)
        } catch { sourcesErrorMessage = friendlyError(error, context: uiText("添加文件夹失败")) }
    }

    public func deleteSource(sourceId: String) async {
        cancelScan(sourceId)
        if browsingFolder?.id == sourceId {
            closeFolder()
        }
        lastScannedFingerprints.removeValue(forKey: sourceId)
        persistScanFingerprints()
        await bindingStore.unbind(userId: device, sourceId: sourceId)
        await refreshSources()
        if allSources.isEmpty {
            localizationTask?.cancel()
            localizationTask = nil
            activeLocalizationSignature = nil
            pendingTrailingBackfill = false
            localizationGeneration &+= 1
        }
        await refreshGallery()
    }

    // MARK: - P0-1 Watched / Watchlist / Favorites & P0-3 Per-Title Track Preferences

    /// 查找与指定条目属于同一片/同一集且允许共享进度的兼容版本（如 4K 与 1080p 共享；导演剪辑版与院线版或 Part1/Part2 独立）。
    private func progressCompatibleVersions(sourceKey: String, entry: VFSEntry) -> [VFSEntry] {
        let composite = "\(sourceKey)\0\(entry.relativePath)"
        guard let title = titleBySourceAndPath[composite] ?? galleryTitles.first(where: { candidate in
            candidate.sourceKey == sourceKey && candidate.seasons.values.joined().contains(where: { $0.relativePath == entry.relativePath })
        }) else {
            return [entry]
        }
        let compatible = title.versions(for: entry).filter {
            VideoFilenameMetadataParser.canShareProgress(between: entry, and: $0)
        }
        return compatible.isEmpty ? [entry] : compatible
    }

    /// 获取条目及其兼容清晰度版本中最新的一条观看进度快照（用于跨版本续播与已看状态共享）。
    private func effectiveProgressSnapshot(sourceKey: String, entry: VFSEntry) -> EpisodeProgressSnapshot? {
        let versions = progressCompatibleVersions(sourceKey: sourceKey, entry: entry)
        var best: EpisodeProgressSnapshot?
        for variant in versions {
            guard let rec = progress[playbackID(sourceKey, variant)] else { continue }
            if best == nil || rec.updated > best!.updated {
                best = rec
            }
        }
        return best
    }

    public func entryProgressSnapshot(sourceKey: String, entry: VFSEntry) -> EpisodeProgressSnapshot? {
        guard let snap = effectiveProgressSnapshot(sourceKey: sourceKey, entry: entry), !snap.isDeleted else {
            return nil
        }
        return snap
    }

    public func isEpisodeWatched(sourceKey: String, entry: VFSEntry) -> Bool {
        guard let rec = effectiveProgressSnapshot(sourceKey: sourceKey, entry: entry) else { return false }
        return isCompleted(rec)
    }

    public func setEpisodeWatched(_ watched: Bool, sourceKey: String, entry: VFSEntry) {
        let now = Date()
        let targets = progressCompatibleVersions(sourceKey: sourceKey, entry: entry)
        for variant in targets {
            let id = playbackID(sourceKey, variant)
            if watched {
                let dur = max(progress[id]?.duration ?? 0, 1)
                progress[id] = EpisodeProgressSnapshot(seconds: dur, duration: dur, updated: now, isDeleted: false)
            } else {
                // 保留删除时间戳墓碑，避免多设备 iCloud 合并时旧的已看记录复活。
                progress[id] = EpisodeProgressSnapshot.cleared(at: now)
            }
        }
        progressVersion &+= 1
        updateWatching()
        persistProgressToDisk()
        scheduleICloudPushIfEnabled(immediate: true)
        if mediaServerSyncEnabled {
            let uniquePaths = Array(Set(targets.map(\.relativePath)))
            Task {
                for relPath in uniquePaths {
                    await syncPlayedStateToMediaServer(watched: watched, sourceKey: sourceKey, relativePath: relPath)
                }
            }
        }
    }

    /// 将整季所有剧集一键标为已看或未看（Infuse 标准交互）。
    public func setSeasonWatched(_ watched: Bool, title: GalleryTitle, season: Int) {
        let files = title.seasons[season] ?? []
        guard !files.isEmpty else { return }
        let now = Date()
        for entry in files {
            let id = playbackID(title.sourceKey, entry)
            if watched {
                let dur = max(progress[id]?.duration ?? 0, 1)
                progress[id] = EpisodeProgressSnapshot(seconds: dur, duration: dur, updated: now, isDeleted: false)
            } else {
                progress[id] = EpisodeProgressSnapshot.cleared(at: now)
            }
        }
        progressVersion &+= 1
        updateWatching()
        persistProgressToDisk()
        scheduleICloudPushIfEnabled(immediate: true)
        if mediaServerSyncEnabled {
            let uniquePaths = Array(Set(files.map(\.relativePath)))
            let sourceKey = title.sourceKey
            Task {
                for relPath in uniquePaths {
                    await syncPlayedStateToMediaServer(watched: watched, sourceKey: sourceKey, relativePath: relPath)
                }
            }
        }
    }

    /// 将整部电影或整部剧集一键标为已看或未看。
    public func setTitleWatched(_ watched: Bool, title: GalleryTitle) {
        let now = Date()
        var allPaths: [String] = []
        for files in title.seasons.values {
            for entry in files {
                allPaths.append(entry.relativePath)
                let id = playbackID(title.sourceKey, entry)
                if watched {
                    let dur = max(progress[id]?.duration ?? 0, 1)
                    progress[id] = EpisodeProgressSnapshot(seconds: dur, duration: dur, updated: now, isDeleted: false)
                } else {
                    progress[id] = EpisodeProgressSnapshot.cleared(at: now)
                }
            }
        }
        progressVersion &+= 1
        updateWatching()
        persistProgressToDisk()
        scheduleICloudPushIfEnabled(immediate: true)
        if mediaServerSyncEnabled {
            let sourceKey = title.sourceKey
            let uniquePaths = Array(Set(allPaths))
            Task {
                for relPath in uniquePaths {
                    await syncPlayedStateToMediaServer(watched: watched, sourceKey: sourceKey, relativePath: relPath)
                }
            }
        }
    }

    /// 从「继续观看」中移除：仅清除尚未看完的进行中残余进度，绝不抹除已完成剧集或同槽位已看完版本的已看历史，并记录隐藏时间戳抑制旧完播续推。
    public func clearTitleFromContinueWatching(_ title: GalleryTitle) {
        let now = Date()
        var progressMutated = false
        for files in title.seasons.values {
            for file in files {
                let id = playbackID(title.sourceKey, file)
                if let snap = progress[id], snap.hasActiveProgress, !isCompleted(snap) {
                    // 若共享进度兼容版本中已有已完成记录，直接移除本条未完成重看记录（绝不写入覆盖性的 isDeleted 墓碑抹除已完成历史）。
                    let hasCompletedSibling = progressCompatibleVersions(sourceKey: title.sourceKey, entry: file).contains { sibling in
                        guard sibling.relativePath != file.relativePath else { return false }
                        guard let sibSnap = progress[playbackID(title.sourceKey, sibling)] else { return false }
                        return isCompleted(sibSnap)
                    }
                    if hasCompletedSibling {
                        progress.removeValue(forKey: id)
                    } else {
                        progress[id] = EpisodeProgressSnapshot.cleared(at: now)
                    }
                    progressMutated = true
                }
            }
        }
        var flags = titleFlags[title.id] ?? TitleUserFlags()
        flags.continueWatchingDismissedAt = now
        flags.updated = now
        titleFlags[title.id] = flags
        persistTitleFlagsToDisk()
        if progressMutated {
            progressVersion &+= 1
            persistProgressToDisk()
        }
        updateWatching()
        scheduleICloudPushIfEnabled(immediate: true)
    }

    public func galleryTitleID(sourceKey: String, entry: VFSEntry) -> String {
        let composite = "\(sourceKey)\0\(entry.relativePath)"
        if let matched = titleBySourceAndPath[composite] ?? galleryTitles.first(where: { title in
            title.sourceKey == sourceKey && title.seasons.values.joined().contains(where: { $0.relativePath == entry.relativePath })
        }) {
            return matched.id
        }
        let query = TMDBMetadataCacheService.extractSearchQuery(from: VideoFilenameMetadataParser.metadataFilename(for: entry))
        let cacheKey = TMDBMetadataCacheService.cacheKey(for: query)
        return sourceKey + ":pending:" + cacheKey
    }

    public func isTitleBookmarked(_ titleId: String) -> Bool {
        titleFlags[titleId]?.bookmarked == true
    }

    public func setTitleBookmarked(_ value: Bool, titleId: String) {
        var flags = titleFlags[titleId] ?? TitleUserFlags()
        flags.bookmarked = value
        flags.updated = Date()
        titleFlags[titleId] = flags
        publishTitleFlags()
        persistTitleFlagsToDisk()
        scheduleICloudPushIfEnabled()
    }

    public func isTitleFavorited(_ titleId: String) -> Bool {
        titleFlags[titleId]?.favorited == true
    }

    public func setTitleFavorited(_ value: Bool, titleId: String) {
        var flags = titleFlags[titleId] ?? TitleUserFlags()
        flags.favorited = value
        flags.updated = Date()
        titleFlags[titleId] = flags
        publishTitleFlags()
        persistTitleFlagsToDisk()
        scheduleICloudPushIfEnabled()
    }

    public func playbackPreference(for itemId: String) -> PlaybackTrackPreference? {
        trackPreferences[itemId]
    }

    public func savePlaybackPreference(_ preference: PlaybackTrackPreference, for itemId: String) {
        if let existing = trackPreferences[itemId],
           existing.audioTrackId == preference.audioTrackId,
           existing.audioLanguage == preference.audioLanguage,
           existing.audioTitle == preference.audioTitle,
           existing.subtitleDisabled == preference.subtitleDisabled,
           existing.subtitleTrackId == preference.subtitleTrackId,
           existing.subtitleLanguage == preference.subtitleLanguage,
           existing.subtitleTitle == preference.subtitleTitle,
           existing.playbackRate == preference.playbackRate,
           existing.subtitleDelay == preference.subtitleDelay,
           existing.audioDelay == preference.audioDelay {
            // 偏好核心字段无变化时跳过写盘与立即 iCloud 推送，避免每 15s 播放心跳绕过防抖。
            return
        }
        var updated = preference
        updated.updated = Date()
        trackPreferences[itemId] = updated
        persistTrackPreferencesToDisk()
        scheduleICloudPushIfEnabled(immediate: false)
    }

    public func savePlaybackProgress(itemId: String, positionSec: Double, durationSec: Double,
                                     selectedAudioTrack: Int? = nil, selectedSubTrack: Int? = nil,
                                     sourceKey: String? = nil, relativePath: String? = nil,
                                     isPaused: Bool = true, isStopped: Bool = false) async {
        let safePos = (positionSec.isFinite && positionSec >= 0) ? positionSec : 0
        let hasValidDuration = durationSec.isFinite && durationSec > 0
        if !hasValidDuration {
            // 起播后尚未获取总时长就退出时，绝不覆盖/清零本机已有进度，但必须向媒体服务器补发 stop 以关闭播放会话。
            if isStopped, mediaServerSyncEnabled, let sourceKey, let relativePath {
                let playKey = "\(sourceKey)\0\(relativePath)"
                if activeMediaServerPlayItems.remove(playKey) != nil {
                    await syncProgressToMediaServer(
                        sourceKey: sourceKey,
                        relativePath: relativePath,
                        positionSec: safePos,
                        durationSec: 0,
                        isPaused: true,
                        isStopped: true
                    )
                }
            }
            return
        }
        guard positionSec.isFinite else { return }
        if isStopped, let sourceKey, let relativePath {
            activeMediaServerPlayItems.remove("\(sourceKey)\0\(relativePath)")
        }
        let now = Date()
        if positionSec <= 0 {
            // 已观看完成的影片重开后尚未起播（0:00 立即暂停/关闭）时，绝不覆盖为「清除/未看」墓碑，防止误清已看记录与同步删除。
            if let existing = progress[itemId], isCompleted(existing) {
                return
            }
            progress[itemId] = EpisodeProgressSnapshot.cleared(at: now)
        } else if positionSec >= durationSec * Self.completionThreshold {
            // 播完后保留完成记录（夹紧到 durationSec），避免重新变成未看或回退第一集。
            progress[itemId] = EpisodeProgressSnapshot(seconds: durationSec, duration: durationSec, updated: now, isDeleted: false)
        } else {
            progress[itemId] = EpisodeProgressSnapshot(seconds: positionSec, duration: durationSec, updated: now, isDeleted: false)
        }
        // 产生新的有效观看进度时，清除可能因时钟偏移或刚移出导致的过时隐藏时间戳，确保影片正常浮出到「继续观看」。
        if positionSec > 0, let sourceKey, let relativePath,
           let matchedTitle = titleBySourceAndPath["\(sourceKey)\0\(relativePath)"],
           var flags = titleFlags[matchedTitle.id],
           flags.continueWatchingDismissedAt != nil {
            flags.continueWatchingDismissedAt = nil
            flags.updated = now
            titleFlags[matchedTitle.id] = flags
            persistTitleFlagsToDisk(syncMirror: false)
        }
        if selectedAudioTrack != nil || selectedSubTrack != nil {
            var pref = trackPreferences[itemId] ?? PlaybackTrackPreference()
            if let audio = selectedAudioTrack { pref.audioTrackId = audio }
            if let sub = selectedSubTrack {
                if sub < 0 {
                    pref.subtitleDisabled = true
                    pref.subtitleTrackId = nil
                } else {
                    pref.subtitleDisabled = false
                    pref.subtitleTrackId = sub
                }
            }
            pref.updated = Date()
            trackPreferences[itemId] = pref
            persistTrackPreferencesToDisk()
        }
        progressVersion &+= 1
        updateWatching()
        let isLiveHeartbeat = !isPaused && !isStopped
        persistProgressToDisk(syncMirror: !isLiveHeartbeat, asyncBackground: isLiveHeartbeat)
        scheduleICloudPushIfEnabled(immediate: !isLiveHeartbeat)
        if mediaServerSyncEnabled, let sourceKey, let relativePath {
            await syncProgressToMediaServer(
                sourceKey: sourceKey,
                relativePath: relativePath,
                positionSec: positionSec,
                durationSec: durationSec,
                isPaused: isPaused,
                isStopped: isStopped
            )
        }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func computePlaybackID(_ key: String, relativePath: String) -> String {
        let digest = SHA256.hash(data: Data((key + "\0" + relativePath).utf8))
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(Self.hexDigits[Int(byte >> 4)])
            bytes.append(Self.hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func playbackID(_ key: String, _ entry: VFSEntry) -> String {
        let composite = "\(key)\0\(entry.relativePath)"
        if let cached = playbackIDCache[composite] {
            return cached
        }
        let computed = Self.computePlaybackID(key, relativePath: entry.relativePath)
        playbackIDCache[composite] = computed
        return computed
    }

    private func resumed(_ request: PlaybackLaunchRequest, key: String, entry: VFSEntry, startFromBeginning: Bool = false) -> PlaybackLaunchRequest {
        let id = playbackID(key, entry)
        let saved = startFromBeginning ? nil : effectiveProgressSnapshot(sourceKey: key, entry: entry)
        // 已完成或已清除记录的影片不从片尾续播，从 0 重新开始。
        let startPosition: Double
        if let saved, saved.hasActiveProgress, !isCompleted(saved) {
            startPosition = saved.seconds
        } else {
            startPosition = 0
        }
        let composite = "\(key)\0\(entry.relativePath)"
        let artworkURL = (titleBySourceAndPath[composite] ?? galleryTitles.first(where: { title in
            title.sourceKey == key && title.seasons.values.joined().contains(where: { $0.relativePath == entry.relativePath })
        }))?.poster
        return PlaybackLaunchRequest(
            url: request.url,
            title: request.title,
            itemId: id,
            startPosition: startPosition,
            playbackSessionId: request.playbackSessionId,
            hintsExtension: request.hintsExtension,
            sourceKey: key,
            relativePath: entry.relativePath,
            savedPreference: trackPreferences[id],
            artworkURL: artworkURL
        )
    }

    public func rescanAll(fullRescan: Bool = true) {
        for source in allSources { scheduleScan(source.id, fullRescan: fullRescan) }
    }

    private func cancelScan(_ id: String) {
        scans.removeValue(forKey: id)?.cancel()
        scanningNetworkSourceIDs.remove(id)
        networkScanSummaries[id] = nil
        updateRows()
    }

    // Keep the metadata pipeline bounded; never enqueue the entire NAS at once.
    private func matchArtwork(
        _ files: [VFSEntry],
        sourceKey: String?,
        apiKey: String?,
        concurrency: Int = 6,
        fastFirstPaint: Bool = false
    ) async {
        guard !files.isEmpty else { return }
        let cache = tmdbMetadataCache
        var next = files.makeIterator()
        var lastUpdate = ContinuousClock.now
        var needsImmediateFirstPaint = fastFirstPaint || galleryTitles.allSatisfy { $0.poster == nil }
        await withTaskGroup(of: Bool.self) { group in
            func submit(_ file: VFSEntry) {
                group.addTask {
                    guard !Task.isCancelled else { return false }
                    let info = await cache.resolveMetadata(
                        for: VideoFilenameMetadataParser.metadataFilename(for: file),
                        apiKey: apiKey,
                        folderSeason: VideoFilenameMetadataParser.folderSeason(for: file),
                        sourceKey: sourceKey,
                        relativePath: file.relativePath
                    )
                    return info != nil
                }
            }
            for _ in 0..<concurrency {
                if let file = next.next() { submit(file) }
            }
            var dirty = false
            for await matched in group {
                guard !Task.isCancelled else { break }
                if let file = next.next() { submit(file) }
                dirty = dirty || matched
                if dirty && needsImmediateFirstPaint {
                    // 首页尚无海报时，第一张海报就绪立即刷新首屏，迅速消除“正在扫描文件来源…”转圈。
                    await refreshGallery(triggerBackfill: false)
                    needsImmediateFirstPaint = false
                    lastUpdate = .now
                    dirty = false
                } else if dirty && ContinuousClock.now - lastUpdate > .milliseconds(800) {
                    await refreshGallery(triggerBackfill: false)
                    lastUpdate = .now
                    dirty = false
                }
            }
            if dirty && !Task.isCancelled { await refreshGallery(triggerBackfill: false) }
        }
    }

    @MainActor
    private final class ProgressiveScanState {
        var tasks: [Task<Void, Never>] = []
        var streamedCacheKeys: Set<String> = []
        var streamedPaths: Set<String> = []

        func cancelAll() {
            for t in tasks { t.cancel() }
            tasks.removeAll()
        }
    }

    private func handleProgressiveScanBatch(
        _ batchFiles: [VFSEntry],
        source: NetworkMediaSourceConfig,
        sourceKey: String,
        apiKey: String?,
        progressive: ProgressiveScanState
    ) {
        guard !batchFiles.isEmpty, !Task.isCancelled, progressive.streamedCacheKeys.count < 32 else { return }
        var reps: [VFSEntry] = []
        for file in batchFiles {
            let metaName = VideoFilenameMetadataParser.metadataFilename(for: file)
            let q = TMDBMetadataCacheService.extractSearchQuery(from: metaName)
            let ck = TMDBMetadataCacheService.cacheKey(for: q)
            if progressive.streamedCacheKeys.insert(ck).inserted {
                progressive.streamedPaths.insert(file.relativePath)
                reps.append(file)
                if reps.count >= 12 || progressive.streamedCacheKeys.count >= 32 { break }
            }
        }
        guard !reps.isEmpty else { return }
        let previous = progressive.tasks.last
        let sourceID = source.id
        let nextTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  self.allSources.contains(where: { $0.id == sourceID }) else { return }
            try? await self.tmdbMetadataCache.rememberGallery(source: source, files: batchFiles, replaceAll: false)
            await previous?.value
            guard !Task.isCancelled,
                  self.allSources.contains(where: { $0.id == sourceID }) else { return }
            await self.matchArtwork(reps, sourceKey: sourceKey, apiKey: apiKey, concurrency: 6, fastFirstPaint: true)
        }
        progressive.tasks.append(nextTask)
    }

    public func scheduleScan(_ id: String, restart: Bool = false, fullRescan: Bool = false) {
        if restart { cancelScan(id) }
        guard scans[id] == nil, let source = allSources.first(where: { $0.id == id }) else { return }
        loadScanFingerprintsIfNeeded()
        scanningNetworkSourceIDs.insert(id)
        sourcesErrorMessage = nil
        libraryErrorMessage = nil
        updateRows()
        scans[id] = Task { [weak self] in
            await self?.runScan(id: id, source: source, fullRescan: fullRescan)
        }
    }

    private func runScan(id: String, source: NetworkMediaSourceConfig, fullRescan: Bool) async {
        guard !Task.isCancelled else { return }
        let progressive = ProgressiveScanState()
        defer {
            progressive.cancelAll()
            if !Task.isCancelled {
                scans[id] = nil
                scanningNetworkSourceIDs.remove(id)
                directoryCacheVersion &+= 1
                updateRows()
            }
        }
        do {
            let apiKey = currentTMDBAPIKey()
            let key = GalleryTitle.key(source)
            let initialVisibleCount = galleryTitles.filter { $0.sourceKey == key && $0.poster != nil }.count
            // Start a small sample during discovery, rotating past repeatedly unmatchable titles.
            let early = Array(galleryTitles.filter { $0.sourceKey == key && ($0.id.contains(":pending:") || $0.poster == nil) }
                .prefix(12).compactMap { $0.seasons[$0.seasonNumbers.first ?? -1]?.first })
            async let warmup: Void = matchArtwork(
                early,
                sourceKey: key,
                apiKey: apiKey,
                concurrency: 3,
                fastFirstPaint: initialVisibleCount == 0
            )

            // 当该源在首页尚无足够海报时，边遍历目录边流式落盘并提前刮削首批代表作，1-2 秒即可出图。
            let shouldStreamProgressively = initialVisibleCount < 24
            let batchHandler: (@Sendable ([VFSEntry]) async -> Void)?
            if shouldStreamProgressively {
                batchHandler = { [weak self] batchFiles in
                    guard let self else { return }
                    await self.handleProgressiveScanBatch(batchFiles, source: source, sourceKey: key, apiKey: apiKey, progressive: progressive)
                }
            } else {
                batchHandler = nil
            }

            let (files, skipped) = try await discover(source, onBatch: batchHandler)
            try Task.checkCancellation()
            await progressive.tasks.last?.value
            progressive.tasks.removeAll()

            let nextFingerprints = Dictionary(
                files.map { ($0.relativePath, "\($0.size)|\($0.modifiedAt?.timeIntervalSince1970 ?? 0)") },
                uniquingKeysWith: { _, latest in latest }
            )
            let previousFingerprints = lastScannedFingerprints[id]
            let changedPaths: Set<String>
            if fullRescan || previousFingerprints == nil {
                changedPaths = Set(nextFingerprints.keys)
            } else {
                changedPaths = Set(nextFingerprints.compactMap { path, fp in
                    previousFingerprints?[path] == fp ? nil : path
                })
            }
            let deletedAny = previousFingerprints.map { prev in
                prev.keys.contains { nextFingerprints[$0] == nil }
            } ?? false
            let hasPendingInGallery = galleryTitles.contains { title in
                title.sourceKey == key && (title.id.contains(":pending:") || title.poster == nil)
            }
            // 增量扫描无新增/变更/删除、无离线目录且无待刮削条目时，直接跳过写盘与重复刮削。
            if !fullRescan, previousFingerprints != nil, changedPaths.isEmpty, !deletedAny, skipped.isEmpty, !hasPendingInGallery {
                await warmup
                networkScanSummaries[id] = uiText("无变更（\(files.count) 个视频）", "No changes (\(files.count) videos)")
                return
            }
            try await tmdbMetadataCache.rememberGallery(source: source, files: files, replaceAll: true, preservingFolders: skipped)
            lastScannedFingerprints[id] = nextFingerprints
            persistScanFingerprints()
            await refreshGallery(triggerBackfill: false)

            let attemptedPaths = Set(early.map(\.relativePath)).union(progressive.streamedPaths)
            let titles = galleryTitles.filter { $0.sourceKey == key }
            var priorityReps: [VFSEntry] = []
            var secondaryReps: [VFSEntry] = []
            for title in titles {
                let isUnscraped = title.id.contains(":pending:") || title.poster == nil
                for seasonNum in title.seasonNumbers {
                    guard let rep = title.seasons[seasonNum]?.first,
                          !attemptedPaths.contains(rep.relativePath) else { continue }
                    let missingSeasonPoster = title.isSeries && title.seasonInfos[seasonNum]?.poster == nil
                    if isUnscraped || missingSeasonPoster {
                        priorityReps.append(rep)
                    } else if fullRescan {
                        secondaryReps.append(rep)
                    } else if previousFingerprints != nil,
                              (title.seasons[seasonNum] ?? []).contains(where: { changedPaths.contains($0.relativePath) }) {
                        secondaryReps.append(rep)
                    }
                }
            }
            let representatives = priorityReps + secondaryReps
            await matchArtwork(
                representatives,
                sourceKey: key,
                apiKey: apiKey,
                concurrency: early.isEmpty ? 6 : 4,
                fastFirstPaint: galleryTitles.allSatisfy { $0.poster == nil }
            )
            await warmup
            try Task.checkCancellation()
            await refreshGallery()
            await refreshMetadataCacheSummary()
            if !Task.isCancelled {
                networkScanSummaries[id] = skipped.isEmpty ? uiText("已扫描 \(files.count) 个视频", "Scanned \(files.count) videos")
                    : uiText("已扫描 \(files.count) 个视频，重试后仍有 \(skipped.count) 个目录无法读取\n", "Scanned \(files.count) videos. Unreadable folders after retry: \(skipped.count)\n") + skipped.joined(separator: "\n")
            }
        } catch {
            guard !Task.isCancelled else { return }
            if case VFSError.permissionDenied(let reason) = error, reason.contains("Keychain") || reason.contains("钥匙串") {
                networkScanSummaries[id] = uiText("打开共享以授权访问")
                return
            }
            let message = friendlyError(error, context: uiText("「\(source.name)」扫描失败", "Could not scan “\(source.name)”"))
            networkScanSummaries[id] = message
            sourcesErrorMessage = message
            libraryErrorMessage = message
        }
    }

    private func localRoot(_ id: String) async throws -> URL {
        guard case .resolved(let url, _) = await bindingStore.resolve(userId: device, sourceId: id) else {
            throw VFSError.invalidPath(uiText("请重新选择文件夹"))
        }
        return url
    }

    // Keep original names and opaque item IDs for Plex, Jellyfin and Emby.
    private func discover(
        _ source: NetworkMediaSourceConfig,
        onBatch: (@Sendable ([VFSEntry]) async -> Void)? = nil
    ) async throws -> ([VFSEntry], [String]) {
        let root = source.protocolKind == .local ? try await localRoot(source.id) : nil
        let scoped = root?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { root?.stopAccessingSecurityScopedResource() } }
        let local = root.map { LocalVFS(rootURL: $0) }
        let secret = local == nil ? try credential(source.id) : nil
        let urlSession = URLSession(configuration: sessionConfiguration)
        let cache = directoryCache
        return try await Self.crawlSource(
            source: source,
            local: local,
            secret: secret,
            urlSession: urlSession,
            directoryCache: cache,
            onBatch: onBatch
        )
    }

    /// 脱离 MainActor 的并发 BFS 目录爬虫：
    /// - 根目录单次校验连接与认证，随后按协议启用并发池（HTTP/WebDAV/Emby/Jellyfin/Plex/Local=6，SMB=最多 3 会话并自动回退单会话）
    /// - 目录缓存异步批量落盘，不阻塞网络列举流水线
    /// - 支持首屏空库时边发现边批量回报，显著缩短首次出图等待时间
    private nonisolated static func crawlSource(
        source: NetworkMediaSourceConfig,
        local: LocalVFS?,
        secret: NetworkSourceSecret?,
        urlSession: URLSession,
        directoryCache: DirectoryCache,
        onBatch: (@Sendable ([VFSEntry]) async -> Void)?
    ) async throws -> ([VFSEntry], [String]) {
        let primarySession = local == nil ? NetworkSourceSession(config: source, secret: secret, urlSession: urlSession) : nil
        var extraSMBSessions: [NetworkSourceSession] = []
        defer {
            let sessionsToClose = (primarySession.map { [$0] } ?? []) + extraSMBSessions
            if !sessionsToClose.isEmpty {
                Task {
                    for s in sessionsToClose {
                        await s.disconnect()
                    }
                }
            }
        }

        func readWithSession(_ path: String, session: NetworkSourceSession?) async throws -> [VFSEntry] {
            if let local { return try await local.listDirectory(at: path) }
            guard let session else { throw VFSError.closed }
            return try await session.listDirectory(at: path)
        }

        // 1. 先单次列举根目录，核验可达性与认证（保持根目录失败立即抛错的语义，同时避免媒体服务器并发重复登录）。
        try Task.checkCancellation()
        let rootEntries = try await readWithSession("", session: primarySession)
        var pendingCacheBatch: [(path: String, entries: [VFSEntry])] = []
        var cacheFlushTask: Task<Void, Never>?
        func enqueueCacheWrite(path: String, entries: [VFSEntry]) {
            guard local == nil else { return }
            pendingCacheBatch.append((path, entries))
            if pendingCacheBatch.count >= 16 {
                let batch = pendingCacheBatch
                pendingCacheBatch.removeAll(keepingCapacity: true)
                let previous = cacheFlushTask
                cacheFlushTask = Task(priority: .utility) {
                    await previous?.value
                    guard !Task.isCancelled else { return }
                    await directoryCache.storeBatch(batch, source: source)
                }
            }
        }
        func flushCacheWrites() async {
            if !pendingCacheBatch.isEmpty {
                let batch = pendingCacheBatch
                pendingCacheBatch.removeAll(keepingCapacity: false)
                let previous = cacheFlushTask
                cacheFlushTask = Task(priority: .utility) {
                    await previous?.value
                    guard !Task.isCancelled else { return }
                    await directoryCache.storeBatch(batch, source: source)
                }
            }
            await cacheFlushTask?.value
        }

        enqueueCacheWrite(path: "", entries: rootEntries)

        var seen: Set<String> = [""]
        var queue: [(path: String, depth: Int)] = []
        var files: [VFSEntry] = []
        var skipped: [String] = []
        var progressiveBuffer: [VFSEntry] = []
        var hasEmittedFirstBatch = false
        var lastBatchEmit = ContinuousClock.now
        let ignoredNames: Set<String> = ["@eaDir", "#recycle", "#snapshot"]

        func processEntries(_ entries: [VFSEntry], depth: Int) {
            for entry in entries where !entry.name.hasPrefix(".") && !ignoredNames.contains(entry.name) {
                if entry.isDirectory {
                    if depth < 32, seen.insert(entry.relativePath).inserted {
                        queue.append((entry.relativePath, depth + 1))
                    }
                } else if entry.isPlayableVideo {
                    files.append(entry)
                    if onBatch != nil {
                        progressiveBuffer.append(entry)
                    }
                }
            }
        }

        processEntries(rootEntries, depth: 0)
        if let onBatch, !progressiveBuffer.isEmpty {
            let chunk = progressiveBuffer
            progressiveBuffer.removeAll(keepingCapacity: true)
            hasEmittedFirstBatch = true
            lastBatchEmit = .now
            await onBatch(chunk)
        }

        guard !queue.isEmpty else {
            await flushCacheWrites()
            return (files, skipped)
        }

        // 2. 按协议决定并发 worker 数量：HTTP/WebDAV/媒体服务器/本地最多 6 并发；SMB 最多 3 会话并支持辅助会话失败自动回退。
        let maxWorkers: Int
        var workerSessions: [NetworkSourceSession?] = []
        if local != nil {
            maxWorkers = min(6, max(1, queue.count))
            workerSessions = Array(repeating: nil, count: maxWorkers)
        } else if source.protocolKind == .smb {
            maxWorkers = queue.count >= 3 ? min(3, queue.count) : 1
            workerSessions.append(primarySession)
            if maxWorkers > 1 {
                for _ in 1..<maxWorkers {
                    let helper = NetworkSourceSession(config: source, secret: secret, urlSession: urlSession)
                    extraSMBSessions.append(helper)
                    workerSessions.append(helper)
                }
            }
        } else {
            maxWorkers = min(6, max(1, queue.count))
            workerSessions = Array(repeating: primarySession, count: maxWorkers)
        }

        struct CrawlStepResult: Sendable {
            let slot: Int
            let path: String
            let depth: Int
            let entries: [VFSEntry]?
            let retiredHelper: Bool
        }

        var queueHead = 0
        var freeSlots = Array(0..<maxWorkers)
        var inFlight = 0
        let isSMB = (source.protocolKind == .smb)

        try await withThrowingTaskGroup(of: CrawlStepResult.self) { group in
            func submitAvailable() {
                while queueHead < queue.count && !freeSlots.isEmpty {
                    let slot = freeSlots.removeFirst()
                    let (path, depth) = queue[queueHead]
                    queueHead += 1
                    inFlight += 1
                    let sessionForSlot = workerSessions[slot]
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            let entries = try await readWithSession(path, session: sessionForSlot)
                            return CrawlStepResult(slot: slot, path: path, depth: depth, entries: entries, retiredHelper: false)
                        } catch {
                            try Task.checkCancellation()
                            // SMB 辅助连接若被服务端限制并发会话数，直接退役该辅助槽并交回主连接处理。
                            if isSMB && slot > 0 {
                                return CrawlStepResult(slot: slot, path: path, depth: depth, entries: nil, retiredHelper: true)
                            }
                            do {
                                try await Task.sleep(for: .milliseconds(250))
                                let retryEntries = try await readWithSession(path, session: sessionForSlot)
                                return CrawlStepResult(slot: slot, path: path, depth: depth, entries: retryEntries, retiredHelper: false)
                            } catch {
                                try Task.checkCancellation()
                                return CrawlStepResult(slot: slot, path: path, depth: depth, entries: nil, retiredHelper: false)
                            }
                        }
                    }
                }
            }

            submitAvailable()
            while inFlight > 0 {
                try Task.checkCancellation()
                guard let step = try await group.next() else { break }
                inFlight -= 1
                if step.retiredHelper {
                    // 把目录放回队列由主会话继续处理，不回收已退役的辅助槽。
                    queue.append((step.path, step.depth))
                } else {
                    freeSlots.append(step.slot)
                    if let entries = step.entries {
                        enqueueCacheWrite(path: step.path, entries: entries)
                        processEntries(entries, depth: step.depth)
                        if let onBatch, !progressiveBuffer.isEmpty {
                            let threshold = hasEmittedFirstBatch ? 40 : 12
                            let elapsed = ContinuousClock.now - lastBatchEmit
                            if progressiveBuffer.count >= threshold || elapsed >= .milliseconds(1200) {
                                let chunk = progressiveBuffer
                                progressiveBuffer.removeAll(keepingCapacity: true)
                                hasEmittedFirstBatch = true
                                lastBatchEmit = .now
                                await onBatch(chunk)
                            }
                        }
                    } else {
                        skipped.append(step.path)
                    }
                }
                submitAvailable()
            }
        }

        if let onBatch, !progressiveBuffer.isEmpty, !Task.isCancelled {
            let chunk = progressiveBuffer
            progressiveBuffer.removeAll(keepingCapacity: false)
            await onBatch(chunk)
        }
        await flushCacheWrites()
        return (files, skipped)
    }


    @Published public private(set) var browsingFolder: NetworkMediaSourceConfig?
    private var scopedFolder: URL?

    public func browseFolder(_ id: String) async {
        guard let source = localSources.first(where: { $0.id == id }) else { return }
        do {
            let root = try await localRoot(id)
            closeFolder()
            if root.startAccessingSecurityScopedResource() { scopedFolder = root }
            localVFS = LocalVFS(rootURL: root)
            currentBrowserPath = ""
            browserBreadcrumbs = [(title: source.name, path: "")]
            isLoadingBrowser = true
            browsingFolder = source
        } catch { sourcesErrorMessage = friendlyError(error, context: uiText("无法打开文件夹")) }
    }

    public func closeFolder() {
        localDirectoryRequest = UUID()
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
        browsingFolder = nil
        browserBreadcrumbs = []
        browserEntries = []
        isLoadingBrowser = false
        localDisplaySnapshotCache.removeAll()
    }

    public func preferredSelection(_ title: GalleryTitle) -> NextEpisodeResolver.Recommendation? {
        NextEpisodeResolver.resolve(
            for: title,
            threshold: Self.completionThreshold,
            progress: { file in self.progress[self.playbackID(title.sourceKey, file)] }
        )
    }

    public func preferredSelection(_ title: GalleryTitle, inSeason season: Int?) -> NextEpisodeResolver.Recommendation? {
        guard let season, let seasonFiles = title.seasons[season], !seasonFiles.isEmpty else {
            return preferredSelection(title)
        }
        let scoped = GalleryTitle(
            id: title.id,
            sourceKey: title.sourceKey,
            title: title.title,
            originalTitle: title.originalTitle,
            year: title.yearText(forSeason: season),
            genres: title.genres,
            poster: title.posterURL(forSeason: season),
            backdrop: title.backdrop,
            added: title.added,
            seasons: [season: seasonFiles]
        )
        return NextEpisodeResolver.resolve(
            for: scoped,
            threshold: Self.completionThreshold,
            progress: { file in self.progress[self.playbackID(title.sourceKey, file)] }
        )
    }

    public func preferredFile(_ title: GalleryTitle) -> VFSEntry? {
        preferredSelection(title)?.entry
    }

    public func preferredFile(_ title: GalleryTitle, inSeason season: Int?) -> VFSEntry? {
        preferredSelection(title, inSeason: season)?.entry ?? season.flatMap { title.seasons[$0]?.first } ?? preferredFile(title)
    }

    private func localDisplaySnapshotKey(path: String, listMode: Bool) -> String {
        "\(browsingFolder?.id ?? "")\0\(path)\0\(listMode ? 1 : 0)"
    }

    private func prepareLocalDirectoryDisplay(for path: String) {
        let listMode = UserDefaults.standard.bool(forKey: "files.listMode")
        let key = localDisplaySnapshotKey(path: path, listMode: listMode)
        browserErrorMessage = nil
        if let snapshot = localDisplaySnapshotCache[key] {
            browserEntries = snapshot
            isLoadingBrowser = false
        } else {
            browserEntries = []
            isLoadingBrowser = true
        }
    }

    public func reloadBrowser() async {
        let path = currentBrowserPath
        let listMode = UserDefaults.standard.bool(forKey: "files.listMode")
        let requestID = UUID()
        localDirectoryRequest = requestID
        if browserEntries.isEmpty {
            isLoadingBrowser = true
        }
        browserErrorMessage = nil
        do {
            let rawEntries = try await localVFS.listDirectory(at: path)
            let display: [VFSEntry]
            if listMode {
                display = rawEntries
            } else {
                display = await FolderPosterGridHelper.flattenMultiSeasonFolders(in: rawEntries) { [localVFS] subPath in
                    try? await localVFS.listDirectory(at: subPath)
                }
            }
            guard localDirectoryRequest == requestID, currentBrowserPath == path else { return }
            browserEntries = display
            localDisplaySnapshotCache[localDisplaySnapshotKey(path: path, listMode: listMode)] = display
        } catch {
            guard localDirectoryRequest == requestID, currentBrowserPath == path else { return }
            browserErrorMessage = error.localizedDescription
            if browserEntries.isEmpty { browserEntries = [] }
        }
        if localDirectoryRequest == requestID {
            isLoadingBrowser = false
        }
    }

    private static func validatedNewItemName(_ rawName: String) -> String? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(":") else {
            return nil
        }
        return trimmed
    }

    public func renameLocalEntry(_ entry: VFSEntry, newName: String) async -> String? {
        guard let cleanName = Self.validatedNewItemName(newName) else {
            return uiText("文件名不合法，请避免斜杠或空名称。", "Invalid filename.")
        }
        do {
            let sourceURL = try localVFS.resolveURL(for: entry.relativePath)
            let targetURL = sourceURL.deletingLastPathComponent().appendingPathComponent(cleanName)
            guard sourceURL != targetURL else { return nil }
            guard !FileManager.default.fileExists(atPath: targetURL.path) else {
                return uiText("目标名称已存在。", "A file or folder with that name already exists.")
            }
            try FileManager.default.moveItem(at: sourceURL, to: targetURL)
            localDisplaySnapshotCache.removeAll()
            await reloadBrowser()
            if let sourceId = browsingFolder?.id {
                scheduleScan(sourceId)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func deleteLocalEntry(_ entry: VFSEntry) async -> String? {
        do {
            let targetURL = try localVFS.resolveURL(for: entry.relativePath)
            let fm = FileManager.default
            #if os(macOS)
            do {
                try fm.trashItem(at: targetURL, resultingItemURL: nil)
            } catch {
                try fm.removeItem(at: targetURL)
            }
            #else
            try fm.removeItem(at: targetURL)
            #endif
            localDisplaySnapshotCache.removeAll()
            await reloadBrowser()
            if let sourceId = browsingFolder?.id {
                scheduleScan(sourceId)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func renameRemoteEntry(_ entry: VFSEntry, newName: String) async -> String? {
        guard let cleanName = Self.validatedNewItemName(newName) else {
            return uiText("文件名不合法，请避免斜杠或空名称。", "Invalid filename.")
        }
        guard let session = activeNetworkSession, let source = activeNetworkSource else {
            return uiText("当前未连接到远端媒体源。", "No active remote source.")
        }
        do {
            _ = try await session.renameItem(at: entry.relativePath, to: cleanName, isDirectory: entry.isDirectory)
            await directoryCache.clear(source.id)
            remoteDisplaySnapshotCache = remoteDisplaySnapshotCache.filter { !$0.key.hasPrefix("\(source.id)\0") }
            await refreshRemoteDirectory()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func deleteRemoteEntry(_ entry: VFSEntry) async -> String? {
        guard let session = activeNetworkSession, let source = activeNetworkSource else {
            return uiText("当前未连接到远端媒体源。", "No active remote source.")
        }
        do {
            try await session.deleteItem(at: entry.relativePath, isDirectory: entry.isDirectory)
            await directoryCache.clear(source.id)
            remoteDisplaySnapshotCache = remoteDisplaySnapshotCache.filter { !$0.key.hasPrefix("\(source.id)\0") }
            await refreshRemoteDirectory()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func openBrowserDirectory(_ entry: VFSEntry) {
        guard entry.isDirectory else { return }
        if browserBreadcrumbs.isEmpty, let rootName = browsingFolder?.name {
            browserBreadcrumbs = [(title: rootName, path: "")]
        }
        browserBreadcrumbs.append((title: entry.name, path: entry.relativePath))
        currentBrowserPath = entry.relativePath
        prepareLocalDirectoryDisplay(for: entry.relativePath)
        Task { await reloadBrowser() }
    }

    public func navigateBrowserUp() {
        if browserBreadcrumbs.count > 1 {
            browserBreadcrumbs.removeLast()
            let nextPath = browserBreadcrumbs.last?.path ?? ""
            currentBrowserPath = nextPath
            prepareLocalDirectoryDisplay(for: nextPath)
            Task { await reloadBrowser() }
            return
        }
        guard !currentBrowserPath.isEmpty else { return }
        let parts = currentBrowserPath.split(separator: "/").dropLast()
        let nextPath = parts.joined(separator: "/")
        navigateBrowserToPath(nextPath)
    }

    public func navigateBrowserBreadcrumb(index: Int) {
        guard index >= 0, index < browserBreadcrumbs.count else { return }
        browserBreadcrumbs = Array(browserBreadcrumbs.prefix(index + 1))
        let nextPath = browserBreadcrumbs.last?.path ?? ""
        currentBrowserPath = nextPath
        prepareLocalDirectoryDisplay(for: nextPath)
        Task { await reloadBrowser() }
    }

    public func navigateBrowserToPath(_ nextPath: String) {
        if let idx = browserBreadcrumbs.lastIndex(where: { $0.path == nextPath }) {
            browserBreadcrumbs = Array(browserBreadcrumbs.prefix(idx + 1))
        } else if let rootName = browsingFolder?.name {
            var rebuilt: [(title: String, path: String)] = [(rootName, "")]
            var acc = ""
            for part in nextPath.split(separator: "/").map(String.init) {
                acc = acc.isEmpty ? part : "\(acc)/\(part)"
                rebuilt.append((part, acc))
            }
            browserBreadcrumbs = rebuilt
        }
        currentBrowserPath = nextPath
        prepareLocalDirectoryDisplay(for: nextPath)
        Task { await reloadBrowser() }
    }

    public func resolveBrowserEntryURL(_ entry: VFSEntry) throws -> URL {
        try localVFS.resolveURL(for: entry.relativePath)
    }

    /// 保存 TMDB API Key / Read Access Token（仅存本机 Keychain，绝不上传服务端）。
    public func refreshSavedTMDBKeyStatus() {
        hasSavedTMDBAPIKey = hasSavedNetworkSecret(for: Self.tmdbCredentialAccountKey)
    }

    public func saveTMDBAPIKey(_ apiKey: String) {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let secret = NetworkSourceSecret(apiToken: trimmed)
            try networkCredentialStore.saveSecret(secret, for: Self.tmdbCredentialAccountKey)
            authorizedSecrets[Self.tmdbCredentialAccountKey] = secret
            didReportTMDBKeyReadFailure = false
            needsTMDBKeychainAuthorization = false
            hasSavedTMDBAPIKey = true
            metadataBackfillStatus = uiText("已保存 TMDB 密钥，正在补齐多语言元数据...", "TMDB key saved, starting localized metadata backfill...")
            Task { await configureTranslations() }
            scheduleLocalizedBackfill(force: true)
        } catch {
            sourcesErrorMessage = uiText("保存 TMDB API Key 失败，请检查系统钥匙串权限。", "Failed to save TMDB API key. Check keychain permissions.")
        }
    }

    public func clearTMDBAPIKey() {
        do {
            try networkCredentialStore.deleteSecret(for: Self.tmdbCredentialAccountKey)
            authorizedSecrets.removeValue(forKey: Self.tmdbCredentialAccountKey)
            didReportTMDBKeyReadFailure = false
            needsTMDBKeychainAuthorization = false
            hasSavedTMDBAPIKey = false
            metadataBackfillStatus = uiText("已清除 TMDB 密钥。", "TMDB API key cleared.")
            localizationTask?.cancel()
            localizationTask = nil
            activeLocalizationSignature = nil
            pendingTrailingBackfill = false
            localizationGeneration &+= 1
            Task { await configureTranslations() }
        } catch {
            sourcesErrorMessage = uiText("删除 TMDB API Key 失败，请检查系统钥匙串权限。", "Failed to delete TMDB API key. Check keychain permissions.")
        }
    }

    // MARK: - P0-5 Online Subtitles (Keychain-backed, never hardcoded or logged)

    public func refreshSavedOpenSubtitlesKeyStatus() {
        hasSavedOpenSubtitlesKey = hasSavedNetworkSecret(for: Self.openSubtitlesCredentialAccountKey)
    }

    public func saveOpenSubtitlesAPIKey(_ apiKey: String) {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let secret = NetworkSourceSecret(apiToken: trimmed)
            try networkCredentialStore.saveSecret(secret, for: Self.openSubtitlesCredentialAccountKey)
            authorizedSecrets[Self.openSubtitlesCredentialAccountKey] = secret
            hasSavedOpenSubtitlesKey = true
        } catch {
            sourcesErrorMessage = uiText("保存 OpenSubtitles API Key 失败，请检查系统钥匙串权限。", "Failed to save OpenSubtitles API key. Check keychain permissions.")
        }
    }

    public func clearOpenSubtitlesAPIKey() {
        do {
            try networkCredentialStore.deleteSecret(for: Self.openSubtitlesCredentialAccountKey)
            authorizedSecrets.removeValue(forKey: Self.openSubtitlesCredentialAccountKey)
            hasSavedOpenSubtitlesKey = false
        } catch {
            sourcesErrorMessage = uiText("删除 OpenSubtitles API Key 失败，请检查系统钥匙串权限。", "Failed to delete OpenSubtitles API key. Check keychain permissions.")
        }
    }

    private func currentOpenSubtitlesAPIKey() -> String? {
        if let stored = try? credential(Self.openSubtitlesCredentialAccountKey, interactive: true)?.apiToken,
           !stored.isEmpty {
            return stored
        }
        return nil
    }

    public func searchOnlineSubtitles(
        query: String,
        season: Int?,
        episode: Int?,
        languages: [String]
    ) async -> OnlineSubtitleSearchReport {
        await onlineSubtitleService.search(
            query: query,
            season: season,
            episode: episode,
            languages: languages,
            apiKey: currentOpenSubtitlesAPIKey()
        )
    }

    public func downloadOnlineSubtitle(_ result: OnlineSubtitleResult, mediaKey: String) async throws -> URL {
        let url = try await onlineSubtitleService.download(
            result: result,
            mediaKey: mediaKey,
            apiKey: currentOpenSubtitlesAPIKey()
        )
        await refreshOnlineSubtitleCacheSummary()
        return url
    }

    public func cachedOnlineSubtitles(for mediaKey: String) -> [SubtitleChoice] {
        onlineSubtitleService.cachedSubtitles(for: mediaKey).map(SubtitleChoice.init(url:))
    }

    public func refreshOnlineSubtitleCacheSummary() async {
        let stats = await onlineSubtitleService.cacheStats()
        if stats.fileCount == 0 {
            onlineSubtitleCacheSummary = uiText("暂无已缓存的在线字幕", "No cached online subtitles")
        } else {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(min(stats.totalBytes, UInt64(Int64.max))), countStyle: .file)
            onlineSubtitleCacheSummary = uiText("已缓存 \(stats.fileCount) 个字幕（\(formatted)）", "\(stats.fileCount) cached subtitle(s) (\(formatted))")
        }
    }

    public func clearOnlineSubtitleCache() async {
        await onlineSubtitleService.clearCache()
        await refreshOnlineSubtitleCacheSummary()
    }

    // MARK: - P0-6 Offline Downloads (iOS / macOS; tvOS does not promise permanent downloads)

    public func refreshOfflineDownloads() async {
        offlineDownloads = await offlineDownloadEngine.allItems()
        let bytes = await offlineDownloadEngine.totalStorageBytes()
        if bytes == 0 {
            offlineStorageSummary = uiText("尚未占用离线视频空间", "No offline video storage used")
        } else {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
            offlineStorageSummary = uiText("已占用本机空间：\(formatted)", "Local offline storage: \(formatted)")
        }
    }

    public func offlineBadgeState(sourceKey: String, entry: VFSEntry) -> OfflineBadgeState? {
        guard OfflineDownloadEngine.isPermanentDownloadSupported else { return nil }
        guard let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }),
              source.protocolKind != .local else { return nil }
        let id = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: entry.relativePath)
        guard let item = offlineDownloads.first(where: { $0.id == id }) else {
            return .notDownloaded
        }
        switch item.state {
        case .queued: return .queued
        case .downloading: return .downloading(progress: item.progress)
        case .paused: return .paused(progress: item.progress)
        case .completed: return .completed
        case .failed: return .failed(item.errorMessage ?? uiText("失败", "Failed"))
        }
    }

    public func toggleOfflineDownload(sourceKey: String, entry: VFSEntry, title: String? = nil) {
        guard OfflineDownloadEngine.isPermanentDownloadSupported else { return }
        let id = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: entry.relativePath)
        if let existing = offlineDownloads.first(where: { $0.id == id }) {
            switch existing.state {
            case .queued, .downloading:
                pauseOfflineDownload(id: id)
            case .paused, .failed:
                resumeOfflineDownload(existing)
            case .completed:
                deleteOfflineDownload(id: id)
            }
            return
        }
        startOfflineDownload(
            sourceKey: sourceKey,
            relativePath: entry.relativePath,
            filename: entry.name,
            title: title ?? entry.name,
            expectedSize: entry.size,
            sourceModifiedAt: entry.modifiedAt
        )
    }

    public func startOfflineDownload(
        sourceKey: String,
        relativePath: String,
        filename: String,
        title: String,
        expectedSize: UInt64 = 0,
        sourceModifiedAt: Date? = nil
    ) {
        guard OfflineDownloadEngine.isPermanentDownloadSupported,
              let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }),
              source.protocolKind != .local else { return }
        let secret: NetworkSourceSecret?
        do {
            secret = try credential(source.id, interactive: true)
        } catch {
            sourcesErrorMessage = uiText("读取共享凭据失败，无法开始离线下载。", "Failed to read credentials for offline download.")
            return
        }
        let cfg = sessionConfiguration
        Task {
            do {
                _ = try await offlineDownloadEngine.enqueueOrResume(
                    sourceId: source.id,
                    sourceKey: sourceKey,
                    relativePath: relativePath,
                    filename: filename,
                    title: title,
                    expectedSize: expectedSize,
                    sourceModifiedAt: sourceModifiedAt,
                    openHandle: {
                        let session = NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: cfg))
                        return try await session.openFileForDownload(relativePath: relativePath)
                    },
                    onChange: { [weak self] in
                        await self?.refreshOfflineDownloads()
                    }
                )
                await refreshOfflineDownloads()
                // 同步拉取同目录匹配的外挂字幕到离线包目录（可随删除取消，写入前验证任务仍存在避免孤儿文件）。
                if [.smb, .webdav, .http].contains(source.protocolKind) {
                    let downloadId = OfflineDownloadItem.stableId(sourceKey: sourceKey, relativePath: relativePath)
                    companionSubtitleTasks[downloadId]?.cancel()
                    let subTask = Task.detached(priority: .utility) { [offlineDownloadEngine] in
                        let subSession = NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: cfg))
                        defer { Task { await subSession.disconnect() } }
                        let parent = (relativePath as NSString).deletingLastPathComponent
                        guard !Task.isCancelled,
                              let siblings = try? await subSession.listDirectory(at: parent) else { return }
                        let targetEntry = VFSEntry(name: filename, relativePath: relativePath, isDirectory: false, size: expectedSize)
                        let matches = VideoFilenameMetadataParser.subtitleChoices(for: targetEntry, in: siblings)
                        for sub in matches {
                            guard !Task.isCancelled else { return }
                            let isBitmap = [".sup", ".sub"].contains(where: sub.name.lowercased().hasSuffix)
                            if let data = await subSession.fetchFileData(relativePath: sub.relativePath, maxBytes: (isBitmap ? 64 : 10) * 1024 * 1024),
                               !Task.isCancelled {
                                await offlineDownloadEngine.saveCompanionSubtitle(
                                    sourceKey: sourceKey,
                                    relativePath: relativePath,
                                    filename: sub.name,
                                    data: data,
                                    requireExistingItem: true
                                )
                            }
                            if sub.name.lowercased().hasSuffix(".idx") {
                                let pairName = (sub.name as NSString).deletingPathExtension + ".sub"
                                if let pair = siblings.first(where: { !$0.isDirectory && $0.name.caseInsensitiveCompare(pairName) == .orderedSame }),
                                   let pairData = await subSession.fetchFileData(relativePath: pair.relativePath, maxBytes: 64 * 1024 * 1024),
                                   !Task.isCancelled {
                                    await offlineDownloadEngine.saveCompanionSubtitle(
                                        sourceKey: sourceKey,
                                        relativePath: relativePath,
                                        filename: pair.name,
                                        data: pairData,
                                        requireExistingItem: true
                                    )
                                }
                            }
                        }
                    }
                    companionSubtitleTasks[downloadId] = subTask
                }
            } catch {
                sourcesErrorMessage = error.localizedDescription
            }
        }
    }

    public func pauseOfflineDownload(id: String) {
        Task {
            await offlineDownloadEngine.pause(id: id) { [weak self] in
                await self?.refreshOfflineDownloads()
            }
            await refreshOfflineDownloads()
        }
    }

    public func resumeOfflineDownload(_ item: OfflineDownloadItem) {
        startOfflineDownload(
            sourceKey: item.sourceKey,
            relativePath: item.relativePath,
            filename: item.filename,
            title: item.title,
            expectedSize: item.totalBytes,
            sourceModifiedAt: item.sourceModifiedAt
        )
    }

    public func deleteOfflineDownload(id: String) {
        companionSubtitleTasks.removeValue(forKey: id)?.cancel()
        Task {
            await offlineDownloadEngine.delete(id: id) { [weak self] in
                await self?.refreshOfflineDownloads()
            }
            await refreshOfflineDownloads()
        }
    }

    private func makeOfflineLaunchRequest(url: URL, title: String, sourceKey: String, entry: VFSEntry, startFromBeginning: Bool = false) async -> PlaybackLaunchRequest {
        let companionURLs = await offlineDownloadEngine.companionSubtitleURLs(sourceKey: sourceKey, relativePath: entry.relativePath)
        let sessionId: String?
        if !companionURLs.isEmpty {
            let sid = UUID().uuidString
            activePlaybackSessions[sid] = ActivePlaybackSessionEntry(
                headers: nil,
                externalSubtitles: { companionURLs.map(SubtitleChoice.init(url:)) },
                onRelease: {}
            )
            sessionId = sid
        } else {
            sessionId = nil
        }
        return resumed(
            PlaybackLaunchRequest(url: url, title: title, playbackSessionId: sessionId, hintsExtension: url.pathExtension),
            key: sourceKey,
            entry: entry,
            startFromBeginning: startFromBeginning
        )
    }

    public func prepareOfflinePlayback(_ item: OfflineDownloadItem) async -> PlaybackLaunchRequest? {
        lastPlaybackErrorMessage = nil
        guard let url = await offlineDownloadEngine.completedFileURL(sourceKey: item.sourceKey, relativePath: item.relativePath) else {
            lastPlaybackErrorMessage = uiText("未找到已下载的离线文件，可能已被移除。", "Offline file was not found and may have been removed.")
            return nil
        }
        let entry = VFSEntry(name: item.filename, relativePath: item.relativePath, isDirectory: false, size: item.totalBytes)
        return await makeOfflineLaunchRequest(url: url, title: item.title, sourceKey: item.sourceKey, entry: entry)
    }

    // MARK: - P0-8 Opt-in Accountless Sync (iCloud for Local/NAS; Explicit-User Media Servers)

    public func syncNow() {
        Task {
            var messages: [String] = []
            if iCloudSyncEnabled {
                await syncWithICloud()
                if !syncStatusMessage.isEmpty { messages.append(syncStatusMessage) }
            }
            if mediaServerSyncEnabled {
                await pullMediaServerStatesBatch(interactive: true)
                if !syncStatusMessage.isEmpty { messages.append(syncStatusMessage) }
            }
            if messages.count > 1 {
                syncStatusMessage = messages.joined(separator: " ")
            }
        }
    }

    private enum MediaServerPullOutcome {
        case skipped
        case upToDate
        case updated
        case authFailed(String)
        case failed(String)
    }

    private func pullMediaServerStatesBatch(interactive: Bool = false) async {
        let serverSources = allSources.filter { [.emby, .jellyfin, .plex].contains($0.protocolKind) }
        guard !serverSources.isEmpty else {
            syncStatusMessage = uiText("未配置 Emby / Jellyfin / Plex 媒体服务器。", "No Emby / Jellyfin / Plex sources configured.")
            return
        }
        var updatedCount = 0
        var lastErrorMessage: String?
        for source in serverSources {
            let key = GalleryTitle.key(source)
            let itemsToPull = galleryTitles
                .filter { $0.sourceKey == key }
                .prefix(24)
                .compactMap { title -> VFSEntry? in
                    if let rec = NextEpisodeResolver.resolve(for: title, threshold: Self.completionThreshold, progress: {
                        progress[playbackID(key, $0)]
                    }) {
                        return rec.entry
                    }
                    return title.seasonNumbers.first.flatMap { title.seasons[$0]?.first }
                }
            for entry in itemsToPull {
                let outcome = await pullMediaServerStateIfEnabled(source: source, sourceKey: key, entry: entry, interactive: interactive)
                switch outcome {
                case .updated:
                    updatedCount += 1
                case .authFailed(let msg):
                    lastErrorMessage = msg
                    break
                case .failed(let msg):
                    lastErrorMessage = msg
                case .skipped, .upToDate:
                    break
                }
                if case .authFailed = outcome { break }
            }
        }
        if updatedCount > 0 {
            if let err = lastErrorMessage {
                syncStatusMessage = uiText("已更新 \(updatedCount) 项播放进度，部分来源出错：\(err)", "Updated \(updatedCount) item(s); some sources failed: \(err)")
            } else {
                syncStatusMessage = uiText("媒体服务器同步完成，已更新 \(updatedCount) 项播放进度。", "Media server sync complete: updated \(updatedCount) item(s).")
            }
        } else if let err = lastErrorMessage {
            syncStatusMessage = err
        } else {
            syncStatusMessage = uiText("媒体服务器同步完成，所有已检查项目均已是最新。", "Media server sync complete: all checked items are up to date.")
        }
    }

    /// 将本机仅属于 NAS / 本地源的数据映射为不含本机 UUID 的跨设备稳定同步载荷（严格过滤 Emby/Jellyfin/Plex 媒体服务器）。
    public func buildCrossDeviceSyncPayload() -> CloudSyncPayload {
        var sourcesByLocalKey: [String: NetworkMediaSourceConfig] = [:]
        for source in allSources where CrossDeviceSyncKey.supportsICloudSync(for: source) {
            sourcesByLocalKey[GalleryTitle.key(source)] = source
        }

        var syncedProgress: [String: EpisodeProgressSnapshot] = [:]
        var syncedFlags: [String: TitleUserFlags] = [:]
        var syncedPrefs: [String: PlaybackTrackPreference] = [:]

        for title in galleryTitles {
            guard let source = sourcesByLocalKey[title.sourceKey] else { continue }
            if let remoteTitleKey = CrossDeviceSyncKey.titleKey(for: source, title: title),
               let flags = titleFlags[title.id] {
                if let existing = syncedFlags[remoteTitleKey] {
                    if flags.updated > existing.updated { syncedFlags[remoteTitleKey] = flags }
                } else {
                    syncedFlags[remoteTitleKey] = flags
                }
            }
            for entry in title.seasons.values.joined() {
                guard let remoteEpKey = CrossDeviceSyncKey.episodeKey(for: source, relativePath: entry.relativePath) else { continue }
                let localId = playbackID(title.sourceKey, entry)
                if let rec = progress[localId] {
                    if let existing = syncedProgress[remoteEpKey] {
                        if rec.updated > existing.updated { syncedProgress[remoteEpKey] = rec }
                    } else {
                        syncedProgress[remoteEpKey] = rec
                    }
                }
                if let pref = trackPreferences[localId] {
                    if let existing = syncedPrefs[remoteEpKey] {
                        if pref.updated > existing.updated { syncedPrefs[remoteEpKey] = pref }
                    } else {
                        syncedPrefs[remoteEpKey] = pref
                    }
                }
            }
        }

        let localCrossDevice = CloudSyncPayload(
            progress: syncedProgress,
            titleFlags: syncedFlags,
            trackPreferences: syncedPrefs,
            updatedAt: Date()
        )
        return CloudSyncMerger.merge(local: cachedCrossDevicePayload, remote: localCrossDevice)
    }

    @discardableResult
    private func applyCrossDeviceSyncPayload(_ payload: CloudSyncPayload) -> Bool {
        cachedCrossDevicePayload = payload
        var sourcesByLocalKey: [String: NetworkMediaSourceConfig] = [:]
        for source in allSources where CrossDeviceSyncKey.supportsICloudSync(for: source) {
            sourcesByLocalKey[GalleryTitle.key(source)] = source
        }

        var progressChanged = false
        var flagsChanged = false
        var prefsChanged = false

        for title in galleryTitles {
            guard let source = sourcesByLocalKey[title.sourceKey] else { continue }
            if let remoteTitleKey = CrossDeviceSyncKey.titleKey(for: source, title: title),
               let remoteFlags = payload.titleFlags[remoteTitleKey] {
                let localFlags = titleFlags[title.id]
                if localFlags == nil || remoteFlags.updated > localFlags!.updated {
                    if localFlags != remoteFlags {
                        titleFlags[title.id] = remoteFlags
                        flagsChanged = true
                    }
                }
            }
            for entry in title.seasons.values.joined() {
                guard let remoteEpKey = CrossDeviceSyncKey.episodeKey(for: source, relativePath: entry.relativePath) else { continue }
                let localId = playbackID(title.sourceKey, entry)
                if let remoteRec = payload.progress[remoteEpKey] {
                    let localRec = progress[localId]
                    if localRec == nil || remoteRec.updated > localRec!.updated {
                        if localRec != remoteRec {
                            progress[localId] = remoteRec
                            progressChanged = true
                        }
                    }
                }
                if let remotePref = payload.trackPreferences[remoteEpKey] {
                    let localPref = trackPreferences[localId]
                    if localPref == nil || remotePref.updated > localPref!.updated {
                        if localPref != remotePref {
                            trackPreferences[localId] = remotePref
                            prefsChanged = true
                        }
                    }
                }
            }
        }

        if flagsChanged {
            publishTitleFlags()
            persistTitleFlagsToDisk()
        }
        if progressChanged {
            progressVersion &+= 1
            persistProgressToDisk()
        }
        if progressChanged || flagsChanged {
            updateWatching()
        }
        if prefsChanged {
            persistTrackPreferencesToDisk()
        }
        return progressChanged || flagsChanged || prefsChanged
    }

    private func scheduleICloudPushIfEnabled(immediate: Bool = true) {
        guard iCloudSyncEnabled else { return }
        guard isICloudSyncAvailable else {
            syncStatusMessage = iCloudUnavailableMessage()
            return
        }
        if !immediate {
            debouncedICloudPushTask?.cancel()
            debouncedICloudPushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, self.iCloudSyncEnabled else { return }
                self.scheduleICloudPushIfEnabled(immediate: true)
            }
            return
        }
        debouncedICloudPushTask?.cancel()
        debouncedICloudPushTask = nil
        let payload = buildCrossDeviceSyncPayload()
        let result = iCloudSyncCoordinator.push(local: payload)
        cachedCrossDevicePayload = result.merged
        if result.pushed {
            syncStatusMessage = uiText("已同步到 iCloud。", "Synced to iCloud.")
        } else {
            syncStatusMessage = uiText("iCloud 当前不可用（请检查系统 iCloud 开关与登录状态）。", "iCloud unavailable. Check system iCloud settings and sign-in.")
        }
    }

    public func syncWithICloud() async {
        guard iCloudSyncEnabled else { return }
        guard isICloudSyncAvailable else {
            syncStatusMessage = iCloudUnavailableMessage()
            return
        }
        let localPayload = buildCrossDeviceSyncPayload()
        let pull = iCloudSyncCoordinator.pullAndMerge(local: localPayload)
        _ = applyCrossDeviceSyncPayload(pull.merged)
        let push = iCloudSyncCoordinator.push(local: pull.merged)
        cachedCrossDevicePayload = push.merged
        if push.pushed {
            syncStatusMessage = uiText("iCloud 同步已完成。", "iCloud sync complete.")
        } else {
            syncStatusMessage = uiText("未能写入 iCloud，请确认设备已登录 iCloud。", "Could not sync to iCloud. Check your device iCloud sign-in.")
        }
    }

    /// 按媒体源复用已认证同步会话，避免每 15 秒心跳与暂停/停止高频重复登录。
    private func reusableMediaServerSession(
        for source: NetworkMediaSourceConfig,
        interactive: Bool = false
    ) throws -> NetworkSourceSession {
        if let existing = mediaServerSyncSessions[source.id], existing.config == source {
            return existing
        }
        if let stale = mediaServerSyncSessions.removeValue(forKey: source.id) {
            Task { await stale.disconnect() }
        }
        let secret = try credential(source.id, interactive: interactive)
        let created = NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: sessionConfiguration))
        mediaServerSyncSessions[source.id] = created
        return created
    }

    private func invalidateMediaServerSession(sourceId: String) {
        if let existing = mediaServerSyncSessions.removeValue(forKey: sourceId) {
            let prefix = GalleryTitle.key(existing.config) + "\0"
            activeMediaServerPlayItems = activeMediaServerPlayItems.filter { !$0.hasPrefix(prefix) }
            Task { await existing.disconnect() }
        }
    }

    public func reportMediaServerPlaybackStarted(
        sourceKey: String?,
        relativePath: String?,
        positionSec: Double,
        durationSec: Double
    ) async {
        guard !Task.isCancelled,
              mediaServerSyncEnabled,
              let sourceKey, let relativePath,
              let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }),
              [.emby, .jellyfin, .plex].contains(source.protocolKind) else { return }
        let session: NetworkSourceSession
        do {
            session = try reusableMediaServerSession(for: source)
        } catch {
            return
        }
        let playKey = "\(sourceKey)\0\(relativePath)"
        activeMediaServerPlayItems.insert(playKey)
        do {
            try await session.reportServerPlaybackStarted(
                for: relativePath,
                positionSeconds: positionSec,
                durationSeconds: durationSec
            )
        } catch {
            activeMediaServerPlayItems.remove(playKey)
            guard !Task.isCancelled else { return }
            if case VFSError.permissionDenied = error {
                invalidateMediaServerSession(sourceId: source.id)
            }
            syncStatusMessage = friendlyError(error, context: uiText("媒体服务器起播上报失败"))
        }
    }

    @discardableResult
    private func pullMediaServerStateIfEnabled(source: NetworkMediaSourceConfig, sourceKey: String, entry: VFSEntry, interactive: Bool = false) async -> MediaServerPullOutcome {
        guard !Task.isCancelled,
              mediaServerSyncEnabled,
              [.emby, .jellyfin, .plex].contains(source.protocolKind) else { return .skipped }
        let session: NetworkSourceSession
        do {
            session = try reusableMediaServerSession(for: source, interactive: interactive)
        } catch {
            let msg = uiText("读取 \(source.name) 凭据失败，跳过远端进度读取。", "Failed to read credentials for \(source.name); skipped remote sync.")
            syncStatusMessage = msg
            return .authFailed(msg)
        }
        do {
            guard let remote = try await session.fetchServerPlaybackState(for: entry.relativePath) else { return .upToDate }
            guard !Task.isCancelled,
                  mediaServerSyncEnabled,
                  allSources.contains(where: { $0.id == source.id && GalleryTitle.key($0) == sourceKey }) else { return .skipped }
            let id = playbackID(sourceKey, entry)
            let local = progress[id]
            var didUpdate = false
            if let merged = MediaServerSyncMerger.merge(
                local: local,
                remote: remote,
                completionThreshold: Self.completionThreshold
            ), merged != local {
                progress[id] = merged
                progressVersion &+= 1
                updateWatching()
                persistProgressToDisk()
                didUpdate = true
            }
            syncStatusMessage = uiText("已从 \(source.name) 同步进度（用户：\(remote.userIdentity)）。", "Synced from \(source.name) (user: \(remote.userIdentity)).")
            return didUpdate ? .updated : .upToDate
        } catch {
            guard !Task.isCancelled else { return .skipped }
            let msg = friendlyError(error, context: uiText("媒体服务器进度读取失败"))
            syncStatusMessage = msg
            if case VFSError.permissionDenied = error {
                invalidateMediaServerSession(sourceId: source.id)
                return .authFailed(msg)
            }
            return .failed(msg)
        }
    }

    private func syncProgressToMediaServer(
        sourceKey: String,
        relativePath: String,
        positionSec: Double,
        durationSec: Double,
        isPaused: Bool,
        isStopped: Bool
    ) async {
        guard !Task.isCancelled,
              mediaServerSyncEnabled,
              let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }),
              [.emby, .jellyfin, .plex].contains(source.protocolKind) else { return }
        let session: NetworkSourceSession
        do {
            session = try reusableMediaServerSession(for: source)
        } catch {
            syncStatusMessage = uiText("读取 \(source.name) 凭据失败，未回写播放进度。", "Failed to read credentials for \(source.name); progress not synced.")
            return
        }
        do {
            if isStopped {
                try await session.reportServerPlaybackStopped(
                    for: relativePath,
                    positionSeconds: positionSec,
                    durationSeconds: durationSec
                )
            } else {
                try await session.reportServerPlaybackProgress(
                    for: relativePath,
                    positionSeconds: positionSec,
                    durationSeconds: durationSec,
                    isPaused: isPaused
                )
            }
            guard !Task.isCancelled else { return }
            syncStatusMessage = uiText("已将播放进度写回 \(source.name)。", "Synced playback progress to \(source.name).")
        } catch {
            guard !Task.isCancelled else { return }
            if case VFSError.permissionDenied = error {
                invalidateMediaServerSession(sourceId: source.id)
            }
            syncStatusMessage = friendlyError(error, context: uiText("媒体服务器进度回写失败"))
        }
    }

    private func syncPlayedStateToMediaServer(watched: Bool, sourceKey: String, relativePath: String) async {
        guard !Task.isCancelled,
              mediaServerSyncEnabled,
              let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }),
              [.emby, .jellyfin, .plex].contains(source.protocolKind) else { return }
        let session: NetworkSourceSession
        do {
            session = try reusableMediaServerSession(for: source)
        } catch {
            syncStatusMessage = uiText("读取 \(source.name) 凭据失败，未回写已看状态。", "Failed to read credentials for \(source.name); watched state not synced.")
            return
        }
        do {
            try await session.setServerPlayed(watched, for: relativePath)
            guard !Task.isCancelled else { return }
            syncStatusMessage = uiText("已将已看状态同步至 \(source.name)。", "Synced watched state to \(source.name).")
        } catch {
            guard !Task.isCancelled else { return }
            if case VFSError.permissionDenied = error {
                invalidateMediaServerSession(sourceId: source.id)
            }
            syncStatusMessage = friendlyError(error, context: uiText("媒体服务器已看状态回写失败"))
        }
    }

    private var lastCacheSummaryRefreshAt: Date?

    public func refreshMetadataCacheSummary(force: Bool = false) async {
        if !force, let last = lastCacheSummaryRefreshAt, Date().timeIntervalSince(last) < 10 {
            return
        }
        lastCacheSummaryRefreshAt = Date()
        let stats = await tmdbMetadataCache.cacheStats()
        if stats.itemCount == 0 {
            metadataCacheSummary = uiText("尚未缓存影片元数据（用户数据目录）")
        } else {
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(min(stats.totalBytes, UInt64(Int64.max))), countStyle: .file)
            metadataCacheSummary = uiText("已缓存 \(stats.itemCount) 部影片（\(sizeText)）", "\(stats.itemCount) titles cached (\(sizeText))")
        }
    }

    public func clearMetadataCache() async {
        for id in Array(scans.keys) { cancelScan(id) }
        lastScannedFingerprints.removeAll()
        persistScanFingerprints()
        LocalPosterImageCache.shared.invalidateAll()
        await tmdbMetadataCache.clearCache()
        await refreshGallery()
        rescanAll()
        await refreshMetadataCacheSummary(force: true)
    }

    private var didReportTMDBKeyReadFailure = false

    private func currentTMDBAPIKey() -> String? {
        do {
            if let stored = try credential(Self.tmdbCredentialAccountKey)?.apiToken,
               !stored.isEmpty {
                didReportTMDBKeyReadFailure = false
                if needsTMDBKeychainAuthorization { needsTMDBKeychainAuthorization = false }
                return stored
            }
        } catch {
            if !didReportTMDBKeyReadFailure {
                didReportTMDBKeyReadFailure = true
                sourcesErrorMessage = "读取 TMDB API Key 失败，请检查系统钥匙串权限。"
            }
            if hasSavedNetworkSecret(for: Self.tmdbCredentialAccountKey) {
                hasSavedTMDBAPIKey = true
                if !needsTMDBKeychainAuthorization {
                    needsTMDBKeychainAuthorization = true
                }
            }
        }
        if let envKey = ProcessInfo.processInfo.environment["TMDB_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return envKey
        }
        return nil
    }

    public func loadSiblingPosterData(for entry: VFSEntry) async -> Data? {
        let sourceKey = (activeNetworkSource ?? browsingFolder).map(GalleryTitle.key)
        return await tmdbMetadataCache.resolvePosterData(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
            sourceKey: sourceKey, relativePath: entry.relativePath
        )
    }

    /// 本地文件浏览器卡片信息加载：仅对单个视频文件、或仅含 1 部影片/一整季电视剧的文件夹执行刮削；
    /// 装有多个子目录或多部独立电影的分类文件夹不参与刮削，直接以普通文件夹形式展示。
    public func loadLocalFolderCardInfo(for entry: VFSEntry) async -> FolderPosterCardInfo {
        if entry.isDirectory, let config = browsingFolder,
           let saved = await tmdbMetadataCache.folderOverride(source: config, path: entry.relativePath, apiKey: currentTMDBAPIKey()) {
            return saved
        }
        if !entry.isDirectory {
            return await tmdbMetadataCache.resolveCardInfo(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
                sourceKey: browsingFolder.map(GalleryTitle.key), relativePath: entry.relativePath
            )
        }
        guard let children = try? await localVFS.listDirectory(at: entry.relativePath) else {
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: uiText("文件夹"))
        }
        return await resolveDirectoryCardInfo(entry: entry, children: children, source: browsingFolder) { [localVFS] path in
            try? await localVFS.listDirectory(at: path)
        }
    }

    /// 远端网络媒体源卡片信息加载：仅对单个视频文件、或仅含 1 部影片/一整季电视剧的文件夹执行刮削；
    /// 装有多个子目录或多部独立电影的分类文件夹（如 MCU、TV series）绝不触发在线刮削。
    public func loadRemoteFolderCardInfo(for entry: VFSEntry) async -> FolderPosterCardInfo {
        let source = activeNetworkSource
        if entry.isDirectory, let config = activeNetworkSource,
           let saved = await tmdbMetadataCache.folderOverride(source: config, path: entry.relativePath, apiKey: currentTMDBAPIKey()) {
            return saved
        }
        if !entry.isDirectory {
            return await tmdbMetadataCache.resolveCardInfo(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
                sourceKey: source.map(GalleryTitle.key), relativePath: entry.relativePath
            )
        }
        // Never enqueue speculative opendir calls on the interactive SMB connection.
        // The library scanner and explicit navigation populate this cache.
        guard cacheBrowser, let source,
              let children = await directoryCache.read(source: source, path: entry.relativePath),
              !Task.isCancelled else {
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: uiText("文件夹"))
        }
        return await resolveDirectoryCardInfo(entry: entry, children: children, source: source) { [directoryCache] path in
            await directoryCache.read(source: source, path: path)
        }
    }

    private func resolveDirectoryCardInfo(
        entry: VFSEntry,
        children: [VFSEntry],
        source: NetworkMediaSourceConfig?,
        listChildren: @escaping (String) async -> [VFSEntry]?
    ) async -> FolderPosterCardInfo {
        guard let primaryVideo = await FolderPosterGridHelper.resolveDeepPrimaryVideo(in: children, listChildren: listChildren) else {
            let visibleCount = children.filter { $0.isDirectory || $0.isPlayableVideo }.count
            let sub = visibleCount > 0 ? uiText("\(visibleCount) 项", "\(visibleCount) items") : uiText("文件夹")
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: sub)
        }
        // 卡片与进入文件夹后的详情页统一使用同一个主视频文件名刮削，保证内外命中同一条缓存（避免文件夹名缺少 SxxExx 被误判为电影）
        let scrapeTargetName = VideoFilenameMetadataParser.metadataFilename(for: primaryVideo)
        let info = await tmdbMetadataCache.resolveCardInfo(
            for: scrapeTargetName, apiKey: currentTMDBAPIKey(),
            folderSeason: VideoFilenameMetadataParser.folderSeason(for: primaryVideo),
            sourceKey: source.map(GalleryTitle.key), relativePath: primaryVideo.relativePath
        )
        return info.mediaIdentity != nil ? info.withResolvedVideo(primaryVideo) : info
    }

    public func loadFolderCardInfo(for entry: VFSEntry) async -> FolderPosterCardInfo {
        let sourceKey = (activeNetworkSource ?? browsingFolder).map(GalleryTitle.key)
        return await tmdbMetadataCache.resolveCardInfo(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
            sourceKey: sourceKey, relativePath: entry.relativePath
        )
    }

    public func loadEpisodeStillData(for entry: VFSEntry, season: Int, episode: Int, stillURLString: String?, showIdentity: String? = nil) async -> Data? {
        let sourceKey = (activeNetworkSource ?? browsingFolder).map(GalleryTitle.key)
        return await tmdbMetadataCache.resolveEpisodeStillData(
            forShowFilename: VideoFilenameMetadataParser.metadataFilename(for: entry),
            season: season,
            episode: episode,
            stillURLString: stillURLString,
            sourceKey: sourceKey, relativePath: entry.relativePath,
            showIdentity: showIdentity
        )
    }

    public func searchMetadataCandidates(keyword: String, mediaTypeFilter: String) async -> MetadataSearchReport {
        await tmdbMetadataCache.manualSearch(
            keyword: keyword,
            mediaTypeFilter: mediaTypeFilter,
            apiKey: currentTMDBAPIKey()
        )
    }

    private func matchTarget(_ entry: VFSEntry, remote: Bool) async -> VFSEntry? {
        guard entry.isDirectory else { return entry }
        let capturedSession = remote ? activeNetworkSession : nil
        let capturedSourceID = remote ? activeNetworkSource?.id : browsingFolder?.id
        let children: [VFSEntry]?
        if remote {
            guard let capturedSession else { return nil }
            children = try? await capturedSession.listDirectory(at: entry.relativePath)
        } else {
            children = try? await localVFS.listDirectory(at: entry.relativePath)
        }
        guard !Task.isCancelled, let children else { return nil }
        if remote, activeNetworkSource?.id != capturedSourceID { return nil }
        return await FolderPosterGridHelper.resolveDeepPrimaryVideo(in: children) { [weak self] path in
            guard let self, !Task.isCancelled else { return nil }
            if remote {
                guard self.activeNetworkSource?.id == capturedSourceID, let capturedSession else { return nil }
                let next = try? await capturedSession.listDirectory(at: path)
                guard !Task.isCancelled, self.activeNetworkSource?.id == capturedSourceID else { return nil }
                return next
            }
            guard self.browsingFolder?.id == capturedSourceID else { return nil }
            return try? await self.localVFS.listDirectory(at: path)
        }
    }

    public func applyMetadataCandidate(_ candidate: MetadataSearchCandidate, for target: VFSEntry, remote: Bool) async -> VideoEntryDetailMetadata? {
        let source = remote ? activeNetworkSource : browsingFolder
        let primary: VFSEntry?
        if target.isDirectory {
            // 手动匹配文件夹时始终绑定到文件夹本身，使目录内全部集数统一遵循该海报与剧集元数据（不再只绑第 1 集）。
            primary = nil
        } else {
            primary = target
        }
        // 取消或切源后绝不回退写入文件夹覆盖。
        if Task.isCancelled { return nil }
        if remote, activeNetworkSource?.id != source?.id { return nil }
        if !remote, browsingFolder?.id != source?.id { return nil }
        let entry = primary ?? target
        let folder = target.isDirectory ? source.map { (source: $0, path: target.relativePath) } : nil
        guard primary != nil || folder != nil else { return nil }
        let folderInferredSeason = target.isDirectory
            ? TMDBMetadataCacheService.explicitSeason(in: target.name)
            : VideoFilenameMetadataParser.folderSeason(for: entry)
        let updated = await tmdbMetadataCache.applyCandidate(
            candidate,
            forFilename: entry.isDirectory ? entry.name + ".mkv" : VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(),
            folderSeason: folderInferredSeason, folder: folder,
            sourceKey: source.map(GalleryTitle.key), relativePath: entry.relativePath
        )
        if updated != nil {
            LocalPosterImageCache.shared.invalidateAll()
            await refreshGallery()
        }
        await refreshMetadataCacheSummary()
        return updated
    }

    private func galleryFilesForMetadataAction(title: GalleryTitle, entry: VFSEntry, seasonFilter: Int?) -> [VFSEntry] {
        let raw: [VFSEntry]
        if let seasonFilter, let seasonFiles = title.seasons[seasonFilter], !seasonFiles.isEmpty {
            raw = seasonFiles
        } else {
            raw = Array(title.seasons.values.joined())
        }
        var seen = Set<String>()
        var ordered: [VFSEntry] = []
        if seen.insert(entry.relativePath).inserted {
            ordered.append(entry)
        }
        for file in raw where seen.insert(file.relativePath).inserted {
            ordered.append(file)
        }
        return ordered
    }

    /// 仅当目标目录独占属于同一剧集/单季（绝不包含同一来源下其他影片的任何视频文件）时才允许写入目录级覆盖，
    /// 避免在平铺电影目录（如 `Movies/` 下有数十部不同电影）手动匹配 1 部影片时劫持整个目录。
    private func exclusiveSeriesFolderOverride(
        for files: [VFSEntry],
        title: GalleryTitle,
        isSeriesCandidate: Bool
    ) -> (NetworkMediaSourceConfig, String)? {
        guard title.isSeries || isSeriesCandidate else { return nil }
        guard let source = allSources.first(where: { GalleryTitle.key($0) == title.sourceKey }),
              ![.emby, .jellyfin, .plex].contains(source.protocolKind) else { return nil }
        let dirs = Set(files.map { TMDBMetadataCacheService.normalizedRelativeDirectory(of: $0.relativePath) })
        guard dirs.count == 1, let dir = dirs.first, !dir.isEmpty else { return nil }
        let targetPaths = Set(files.map(\.relativePath))
        // 检查整个媒体库同来源中，该目录下是否混有属于其他影片或非本次目标的视频文件。
        for otherTitle in galleryTitles where otherTitle.sourceKey == title.sourceKey && otherTitle.id != title.id {
            for otherFile in otherTitle.seasons.values.joined() {
                if TMDBMetadataCacheService.normalizedRelativeDirectory(of: otherFile.relativePath) == dir {
                    return nil
                }
            }
        }
        // 同时确认同片其他未选中的季不会位于同一平铺目录而被误覆盖。
        for sameTitleFile in title.seasons.values.joined() where !targetPaths.contains(sameTitleFile.relativePath) {
            if TMDBMetadataCacheService.normalizedRelativeDirectory(of: sameTitleFile.relativePath) == dir {
                return nil
            }
        }
        return (source, dir)
    }

    public func applyMetadataCandidate(
        _ candidate: MetadataSearchCandidate,
        forGalleryTitle title: GalleryTitle,
        entry: VFSEntry
    ) async -> VideoEntryDetailMetadata? {
        let targetFiles = galleryFilesForMetadataAction(title: title, entry: entry, seasonFilter: candidate.season)
        let folderOverride = exclusiveSeriesFolderOverride(
            for: targetFiles,
            title: title,
            isSeriesCandidate: candidate.isTV
        )
        let apiKey = currentTMDBAPIKey()
        var primaryUpdated: VideoEntryDetailMetadata?
        if let folderOverride, let primaryFile = targetFiles.first {
            // 独占单剧/单季目录只需写入一次文件夹级覆盖（TMDBMetadataCacheService 内部会自动清理旧冲突单集绑定），避免对后续集写入冗余 itemBindingKey。
            primaryUpdated = await tmdbMetadataCache.applyCandidate(
                candidate,
                forFilename: VideoFilenameMetadataParser.metadataFilename(for: primaryFile),
                apiKey: apiKey,
                folderSeason: VideoFilenameMetadataParser.folderSeason(for: primaryFile),
                folder: folderOverride,
                sourceKey: title.sourceKey,
                relativePath: primaryFile.relativePath
            )
        } else {
            for (idx, file) in targetFiles.enumerated() {
                let applied = await tmdbMetadataCache.applyCandidate(
                    candidate,
                    forFilename: VideoFilenameMetadataParser.metadataFilename(for: file),
                    apiKey: apiKey,
                    folderSeason: VideoFilenameMetadataParser.folderSeason(for: file),
                    folder: nil,
                    sourceKey: title.sourceKey,
                    relativePath: file.relativePath
                )
                if idx == 0 { primaryUpdated = applied }
            }
        }
        if primaryUpdated != nil {
            LocalPosterImageCache.shared.invalidateAll()
            await refreshGallery()
        }
        await refreshMetadataCacheSummary()
        return primaryUpdated
    }

    public func invalidateMetadataCache(
        forGalleryTitle title: GalleryTitle,
        entry: VFSEntry,
        clearManualBinding: Bool = true
    ) async {
        LocalPosterImageCache.shared.invalidateAll()
        let targetFiles = galleryFilesForMetadataAction(title: title, entry: entry, seasonFilter: nil)
        // 不再提前单独删除 folderOverride，统一交由 invalidateCache(..., clearManualBinding:) 内部在移除绑定同时保护共享 tmdb-* 缓存目录。
        for file in targetFiles {
            await tmdbMetadataCache.invalidateCache(
                for: VideoFilenameMetadataParser.metadataFilename(for: file),
                sourceKey: title.sourceKey,
                relativePath: file.relativePath,
                clearManualBinding: clearManualBinding
            )
        }
        await refreshGallery()
        await refreshMetadataCacheSummary()
    }

    public func invalidateMetadataCache(for target: VFSEntry, remote: Bool, clearManualBinding: Bool = true) async {
        LocalPosterImageCache.shared.invalidateAll()
        if target.isDirectory, let source = remote ? activeNetworkSource : browsingFolder,
           await tmdbMetadataCache.hasFolderOverride(source: source, path: target.relativePath) {
            do { try await tmdbMetadataCache.clearFolderOverride(source: source, path: target.relativePath) }
            catch { sourcesErrorMessage = error.localizedDescription }
            await refreshGallery()
            await refreshMetadataCacheSummary()
            return
        }
        let source = remote ? activeNetworkSource : browsingFolder
        guard let entry = await matchTarget(target, remote: remote) else { return }
        await tmdbMetadataCache.invalidateCache(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            sourceKey: source.map(GalleryTitle.key),
            relativePath: entry.relativePath,
            clearManualBinding: clearManualBinding
        )
        await refreshGallery()
        await refreshMetadataCacheSummary()
    }

    /// 单文件夹递归刷新扫描：刷新目录缓存（含季子目录等嵌套目录）、清理已删除子目录僵尸条目并重新入库刮削，无需重扫整个 NAS。
    public func rescanSingleFolder(folderPath: String, remote: Bool) async {
        let maxDepth = 4
        let maxDirectories = 64
        if remote {
            guard let source = activeNetworkSource, let session = activeNetworkSession else { return }
            let capturedSourceId = source.id
            let supportsDirReplacement = [.smb, .http, .webdav].contains(source.protocolKind)
            var queue: [(path: String, depth: Int)] = [(folderPath, 0)]
            var visited = Set<String>()
            var allVideos: [VFSEntry] = []
            var failedFolders: [String] = []
            var lastError: Error?
            var reachedLimit = false
            while !queue.isEmpty {
                guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else { return }
                if visited.count >= maxDirectories {
                    reachedLimit = true
                    break
                }
                let current = queue.removeFirst()
                guard visited.insert(current.path).inserted else { continue }
                do {
                    let entries = try await session.listDirectory(at: current.path)
                    guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else { return }
                    if cacheBrowser { await directoryCache.store(entries, source: source, path: current.path) }
                    let visibleVideos = entries.filter { !$0.isDirectory && $0.isPlayableVideo && !$0.name.hasPrefix(".") }
                    allVideos.append(contentsOf: visibleVideos)
                    if current.depth < maxDepth {
                        for dir in FolderPosterGridHelper.meaningfulSubdirectories(in: entries) {
                            queue.append((dir.relativePath, current.depth + 1))
                        }
                    } else if !FolderPosterGridHelper.meaningfulSubdirectories(in: entries).isEmpty {
                        reachedLimit = true
                    }
                } catch {
                    if error is CancellationError { return }
                    lastError = error
                    failedFolders.append(current.path)
                }
            }
            guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else { return }
            if visited.count == failedFolders.count, let lastError {
                remoteBrowserErrorMessage = friendlyError(lastError, context: uiText("扫描文件夹失败", "Folder scan failed"))
                return
            }
            if supportsDirReplacement && !reachedLimit {
                try? await tmdbMetadataCache.rememberGallery(
                    source: source,
                    files: allVideos,
                    replacingSubtree: folderPath,
                    preservingFolders: failedFolders
                )
            } else {
                try? await tmdbMetadataCache.rememberGallery(source: source, files: allVideos)
            }
            let apiKey = currentTMDBAPIKey()
            let sourceKey = GalleryTitle.key(source)
            for video in allVideos {
                guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else { return }
                _ = await tmdbMetadataCache.resolveMetadata(
                    for: VideoFilenameMetadataParser.metadataFilename(for: video),
                    apiKey: apiKey,
                    folderSeason: VideoFilenameMetadataParser.folderSeason(for: video),
                    sourceKey: sourceKey,
                    relativePath: video.relativePath
                )
            }
            guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else { return }
            remoteDisplaySnapshotCache.removeAll()
            LocalPosterImageCache.shared.invalidateAll()
            await refreshRemoteDirectory()
            await refreshGallery()
            if let lastError, !failedFolders.isEmpty {
                remoteBrowserErrorMessage = friendlyError(lastError, context: uiText("部分子目录扫描失败", "Some subfolders failed to scan"))
            }
        } else {
            guard let source = browsingFolder else { return }
            let capturedSourceId = source.id
            var queue: [(path: String, depth: Int)] = [(folderPath, 0)]
            var visited = Set<String>()
            var allVideos: [VFSEntry] = []
            var failedFolders: [String] = []
            var lastError: Error?
            var reachedLimit = false
            while !queue.isEmpty {
                guard !Task.isCancelled, browsingFolder?.id == capturedSourceId else { return }
                if visited.count >= maxDirectories {
                    reachedLimit = true
                    break
                }
                let current = queue.removeFirst()
                guard visited.insert(current.path).inserted else { continue }
                do {
                    let entries = try await localVFS.listDirectory(at: current.path)
                    guard !Task.isCancelled, browsingFolder?.id == capturedSourceId else { return }
                    let visibleVideos = entries.filter { !$0.isDirectory && $0.isPlayableVideo && !$0.name.hasPrefix(".") }
                    allVideos.append(contentsOf: visibleVideos)
                    if current.depth < maxDepth {
                        for dir in FolderPosterGridHelper.meaningfulSubdirectories(in: entries) {
                            queue.append((dir.relativePath, current.depth + 1))
                        }
                    } else if !FolderPosterGridHelper.meaningfulSubdirectories(in: entries).isEmpty {
                        reachedLimit = true
                    }
                } catch {
                    if error is CancellationError { return }
                    lastError = error
                    failedFolders.append(current.path)
                }
            }
            guard !Task.isCancelled, browsingFolder?.id == capturedSourceId else { return }
            if visited.count == failedFolders.count, let lastError {
                libraryErrorMessage = friendlyError(lastError, context: uiText("扫描文件夹失败", "Folder scan failed"))
                return
            }
            if !reachedLimit {
                try? await tmdbMetadataCache.rememberGallery(
                    source: source,
                    files: allVideos,
                    replacingSubtree: folderPath,
                    preservingFolders: failedFolders
                )
            } else {
                try? await tmdbMetadataCache.rememberGallery(source: source, files: allVideos)
            }
            let apiKey = currentTMDBAPIKey()
            let sourceKey = GalleryTitle.key(source)
            for video in allVideos {
                guard !Task.isCancelled, browsingFolder?.id == capturedSourceId else { return }
                _ = await tmdbMetadataCache.resolveMetadata(
                    for: VideoFilenameMetadataParser.metadataFilename(for: video),
                    apiKey: apiKey,
                    folderSeason: VideoFilenameMetadataParser.folderSeason(for: video),
                    sourceKey: sourceKey,
                    relativePath: video.relativePath
                )
            }
            guard !Task.isCancelled, browsingFolder?.id == capturedSourceId else { return }
            localDisplaySnapshotCache.removeAll()
            LocalPosterImageCache.shared.invalidateAll()
            await reloadBrowser()
            await refreshGallery()
            if let lastError, !failedFolders.isEmpty {
                libraryErrorMessage = friendlyError(lastError, context: uiText("部分子目录扫描失败", "Some subfolders failed to scan"))
            }
        }
    }

    /// 读取本地文件夹同目录 `.nfo` 与 `fanart/clearlogo/poster`，缺失字段自动由用户数据目录 TMDB 二级缓存补全。
    public func loadLocalEntryDetailMetadata(for entry: VFSEntry, siblings: [VFSEntry]) async -> VideoEntryDetailMetadata? {
        let companion = VideoFilenameMetadataParser.findCompanionEntries(for: entry, in: siblings)
        let fallbackTitle = VideoFilenameMetadataParser.parse(filename: entry.name).cleanTitle
        let nfoURL = companion.nfo.flatMap { try? localVFS.resolveURL(for: $0.relativePath) }
        let backdropURL = companion.backdrop.flatMap { try? localVFS.resolveURL(for: $0.relativePath) }
        let logoURL = companion.logo.flatMap { try? localVFS.resolveURL(for: $0.relativePath) }
        let samePosterAsBackdrop = (companion.poster?.relativePath == companion.backdrop?.relativePath)
        let posterURL = samePosterAsBackdrop ? nil : companion.poster.flatMap { try? localVFS.resolveURL(for: $0.relativePath) }

        let localPayload = await Task.detached(priority: .userInitiated) { () -> (nfo: VideoEntryDetailMetadata?, backdrop: Data?, logo: Data?, poster: Data?) in
            func readBoundedFile(_ url: URL?, maxBytes: Int) -> Data? {
                guard let url else { return nil }
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maxBytes {
                    return nil
                }
                guard let data = try? Data(contentsOf: url), data.count <= maxBytes else { return nil }
                return data
            }
            let parsedNFO: VideoEntryDetailMetadata? = {
                guard let data = readBoundedFile(nfoURL, maxBytes: 2 * 1024 * 1024),
                      let xml = String(data: data, encoding: .utf8) else { return nil }
                return VideoFilenameMetadataParser.parseNFO(xml: xml, fallbackTitle: fallbackTitle)
            }()
            let backdropData = readBoundedFile(backdropURL, maxBytes: 8 * 1024 * 1024)
            let logoData = readBoundedFile(logoURL, maxBytes: 4 * 1024 * 1024)
            let posterData = samePosterAsBackdrop
                ? backdropData
                : readBoundedFile(posterURL, maxBytes: 6 * 1024 * 1024)
            return (parsedNFO, backdropData, logoData, posterData)
        }.value

        let parsedNFO = localPayload.nfo
        let backdropData = localPayload.backdrop
        let logoData = localPayload.logo
        let posterData = localPayload.poster

        let isTVEpisode = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) != nil
        let tmdbMeta: VideoEntryDetailMetadata?
        if parsedNFO == nil || backdropData == nil || (parsedNFO?.cast.isEmpty ?? true) || isTVEpisode {
            tmdbMeta = await tmdbMetadataCache.resolveMetadata(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
                sourceKey: browsingFolder.map(GalleryTitle.key), relativePath: entry.relativePath
            )
            await refreshMetadataCacheSummary()
        } else {
            tmdbMeta = nil
        }

        return mergeDetailMetadata(
            fallbackTitle: fallbackTitle,
            localNFO: parsedNFO,
            localBackdrop: backdropData,
            localLogo: logoData,
            localPoster: posterData,
            tmdb: tmdbMeta
        )
    }

    /// 读取远端网络源同目录 `.nfo` 与 `fanart/clearlogo/poster`，缺失字段自动由用户数据目录 TMDB 二级缓存补全。
    public func loadRemoteEntryDetailMetadata(for entry: VFSEntry, siblings: [VFSEntry]) async -> VideoEntryDetailMetadata? {
        let companion = VideoFilenameMetadataParser.findCompanionEntries(for: entry, in: siblings)
        let fallbackTitle = VideoFilenameMetadataParser.parse(filename: entry.name).cleanTitle

        var parsedNFO: VideoEntryDetailMetadata?
        var backdropData: Data?
        var logoData: Data?
        var posterData: Data?

        if let session = activeNetworkSession {
            if let nfo = companion.nfo,
               let data = await session.fetchFileData(relativePath: nfo.relativePath, maxBytes: 512 * 1024),
               let xml = String(data: data, encoding: .utf8) {
                parsedNFO = VideoFilenameMetadataParser.parseNFO(xml: xml, fallbackTitle: fallbackTitle)
            }
            if let b = companion.backdrop {
                backdropData = await session.fetchFileData(relativePath: b.relativePath, maxBytes: 6 * 1024 * 1024)
            }
            if let l = companion.logo {
                logoData = await session.fetchFileData(relativePath: l.relativePath, maxBytes: 3 * 1024 * 1024)
            }
            if let p = companion.poster {
                posterData = (p.relativePath == companion.backdrop?.relativePath)
                    ? backdropData
                    : await session.fetchFileData(relativePath: p.relativePath, maxBytes: 4 * 1024 * 1024)
            }
        }

        let isTVEpisode = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) != nil
        let tmdbMeta: VideoEntryDetailMetadata?
        if parsedNFO == nil || backdropData == nil || (parsedNFO?.cast.isEmpty ?? true) || isTVEpisode {
            tmdbMeta = await tmdbMetadataCache.resolveMetadata(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
                sourceKey: activeNetworkSource.map(GalleryTitle.key), relativePath: entry.relativePath
            )
            await refreshMetadataCacheSummary()
        } else {
            tmdbMeta = nil
        }

        return mergeDetailMetadata(
            fallbackTitle: fallbackTitle,
            localNFO: parsedNFO,
            localBackdrop: backdropData,
            localLogo: logoData,
            localPoster: posterData,
            tmdb: tmdbMeta
        )
    }

    private func mergeDetailMetadata(
        fallbackTitle: String,
        localNFO: VideoEntryDetailMetadata?,
        localBackdrop: Data?,
        localLogo: Data?,
        localPoster: Data?,
        tmdb: VideoEntryDetailMetadata?
    ) -> VideoEntryDetailMetadata? {
        guard localNFO != nil || localBackdrop != nil || localLogo != nil || localPoster != nil || tmdb != nil else {
            return nil
        }
        let mergedCast = (localNFO?.cast.isEmpty == false ? localNFO?.cast : tmdb?.cast) ?? []
        let mergedGenres = (localNFO?.genres.isEmpty == false ? localNFO?.genres : tmdb?.genres) ?? []
        let mergedEpisodes = (tmdb?.episodes.isEmpty == false ? tmdb?.episodes : localNFO?.episodes) ?? []
        return VideoEntryDetailMetadata(
            displayTitle: localNFO?.displayTitle ?? tmdb?.displayTitle ?? fallbackTitle,
            originalTitle: tmdb?.originalTitle,
            year: localNFO?.year ?? tmdb?.year,
            runtimeText: localNFO?.runtimeText ?? tmdb?.runtimeText,
            contentRating: localNFO?.contentRating ?? tmdb?.contentRating,
            rating: localNFO?.rating ?? tmdb?.rating,
            genres: mergedGenres,
            overview: localNFO?.overview ?? tmdb?.overview,
            cast: mergedCast,
            backdropData: localBackdrop ?? tmdb?.backdropData,
            logoData: localLogo ?? tmdb?.logoData,
            posterData: localPoster ?? tmdb?.posterData,
            episodes: mergedEpisodes, matchedSeason: tmdb?.matchedSeason,
            mediaType: tmdb?.mediaType
        )
    }

    // MARK: - Network Media Sources (SMB / WebDAV / HTTP(HLS) / Emby / Jellyfin / Plex)

    @Published public private(set) var galleryTitles: [GalleryTitle] = []
    @Published public private(set) var activeGallerySourceKeys: Set<String> = []
    @Published public private(set) var metadataBackfillStatus: String = ""
    private var localizationTask: Task<Void, Never>?
    private var localizationGeneration: UInt64 = 0
    private var activeLocalizationSignature: String?
    private var pendingTrailingBackfill = false

    private func configureTranslations() async {
        await tmdbMetadataCache.configureTranslations(apiKey: currentTMDBAPIKey()) { [weak self] in
            await self?.refreshGallery()
        }
    }

    func refreshMediaLanguages() async {
        await refreshGallery()
    }

    public func retryTMDBKeychainAuthorizationAndBackfill() {
        do {
            if let secret = try credential(Self.tmdbCredentialAccountKey, interactive: true),
               let stored = secret.apiToken,
               !stored.isEmpty {
                authorizedSecrets[Self.tmdbCredentialAccountKey] = secret
                hasSavedTMDBAPIKey = true
                didReportTMDBKeyReadFailure = false
                needsTMDBKeychainAuthorization = false
                metadataBackfillStatus = uiText("密钥已授权，正在强制补齐多语言元数据...", "Key authorized, retrying metadata backfill...")
                Task { await configureTranslations() }
                scheduleLocalizedBackfill(force: true)
            } else {
                authorizedSecrets.removeValue(forKey: Self.tmdbCredentialAccountKey)
                hasSavedTMDBAPIKey = false
                needsTMDBKeychainAuthorization = false
                metadataBackfillStatus = uiText("未配置 TMDB 密钥。", "TMDB API key is not configured.")
            }
        } catch {
            didReportTMDBKeyReadFailure = true
            needsTMDBKeychainAuthorization = hasSavedNetworkSecret(for: Self.tmdbCredentialAccountKey)
            metadataBackfillStatus = uiText("钥匙串授权或读取失败，请检查系统权限后重试。", "Keychain authorization failed. Check permissions and retry.")
        }
    }

    public func refreshGallery(triggerBackfill: Bool = true) async {
        if let existing = inFlightGalleryRefresh {
            pendingGalleryRefresh = true
            if triggerBackfill { pendingGalleryTriggerBackfill = true }
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var shouldBackfill = triggerBackfill
            while !Task.isCancelled {
                self.pendingGalleryRefresh = false
                let sources = self.allSources
                let titles = await self.tmdbMetadataCache.gallery(sources: sources)
                guard !Task.isCancelled else { break }
                if sources != self.allSources {
                    // 异步加载期间来源列表已更新（如冷启动加载完成），立即用最新来源重算，绝不中断丢失刷新。
                    shouldBackfill = shouldBackfill || self.pendingGalleryTriggerBackfill
                    self.pendingGalleryTriggerBackfill = false
                    continue
                }
                if self.galleryTitles != titles {
                    self.galleryTitles = titles
                }
                self.rebuildGalleryLookupIndexes()
                let nextSourceKeys = Set(titles.map(\.sourceKey))
                if self.activeGallerySourceKeys != nextSourceKeys {
                    self.activeGallerySourceKeys = nextSourceKeys
                }
                if self.iCloudSyncEnabled && !self.isApplyingCachedICloudPayload &&
                    (!self.cachedCrossDevicePayload.progress.isEmpty ||
                     !self.cachedCrossDevicePayload.titleFlags.isEmpty ||
                     !self.cachedCrossDevicePayload.trackPreferences.isEmpty) {
                    self.isApplyingCachedICloudPayload = true
                    _ = self.applyCrossDeviceSyncPayload(self.cachedCrossDevicePayload)
                    self.isApplyingCachedICloudPayload = false
                }
                self.updateWatching()
                if shouldBackfill && !titles.isEmpty {
                    self.scheduleLocalizedBackfill()
                }
                guard self.pendingGalleryRefresh else { break }
                shouldBackfill = shouldBackfill || self.pendingGalleryTriggerBackfill
                self.pendingGalleryTriggerBackfill = false
            }
        }
        inFlightGalleryRefresh = task
        await task.value
        if inFlightGalleryRefresh == task {
            inFlightGalleryRefresh = nil
        }
        if pendingGalleryRefresh && !Task.isCancelled {
            let needBackfill = pendingGalleryTriggerBackfill
            pendingGalleryRefresh = false
            pendingGalleryTriggerBackfill = false
            await refreshGallery(triggerBackfill: needBackfill)
        }
    }

    private func scheduleLocalizedBackfill(force: Bool = false) {
        guard let key = currentTMDBAPIKey(), !key.isEmpty else {
            if didReportTMDBKeyReadFailure {
                metadataBackfillStatus = uiText("读取 TMDB 密钥失败，请点击下方按钮重新授权。", "Failed to read TMDB key. Click below to authorize and retry.")
            } else {
                metadataBackfillStatus = uiText("未配置 TMDB 密钥，已跳过后台多语言补齐。", "TMDB API key is not configured. Backfill skipped.")
            }
            return
        }
        let sources = allSources
        guard !sources.isEmpty else {
            localizationTask?.cancel()
            localizationTask = nil
            activeLocalizationSignature = nil
            pendingTrailingBackfill = false
            localizationGeneration &+= 1
            metadataBackfillStatus = uiText("暂无媒体来源，未执行多语言补齐。", "No media sources configured. Backfill skipped.")
            return
        }
        let targetLang = MediaLanguage.metadata.selection
        let artworkLang = MediaLanguage.artwork.selection
        metadataBackfillStatus = uiText("正在检查并补齐 \(targetLang) 元数据...", "Checking and backfilling \(targetLang) metadata...")
        let signature = "\(targetLang)|\(artworkLang)|\(sources.map { GalleryTitle.key($0) }.sorted().joined(separator: ","))"
        // Coalesce identical in-flight backfill requests and schedule one trailing pass so new entries are never missed.
        if !force, localizationTask != nil, activeLocalizationSignature == signature {
            pendingTrailingBackfill = true
            return
        }
        localizationTask?.cancel()
        pendingTrailingBackfill = false
        activeLocalizationSignature = signature
        localizationGeneration &+= 1
        let gen = localizationGeneration
        localizationTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.localizationGeneration == gen else { return }
                    self.localizationTask = nil
                    self.activeLocalizationSignature = nil
                    if self.pendingTrailingBackfill {
                        self.pendingTrailingBackfill = false
                        self.scheduleLocalizedBackfill()
                    }
                }
            }
            guard let self else { return }
            let updated = await self.tmdbMetadataCache.ensureLocalizedMetadata(
                for: sources,
                apiKey: key,
                targetLanguage: targetLang,
                artworkLanguage: artworkLang,
                onBatchUpdate: { [weak self] in
                    guard let appState = self else { return }
                    await MainActor.run {
                        guard appState.localizationGeneration == gen, !appState.allSources.isEmpty else { return }
                        LocalPosterImageCache.shared.invalidateAll()
                    }
                    let shouldRefresh = await MainActor.run {
                        appState.localizationGeneration == gen && !appState.allSources.isEmpty
                    }
                    guard shouldRefresh else { return }
                    await appState.refreshGallery(triggerBackfill: false)
                }
            )
            let issueMessage = await self.tmdbMetadataCache.lastBackfillIssueMessage()
            let cancelled = Task.isCancelled
            guard !cancelled else { return }
            await MainActor.run {
                guard self.localizationGeneration == gen, !cancelled else { return }
                if let issueMessage, !issueMessage.isEmpty {
                    self.metadataBackfillStatus = issueMessage
                } else if updated > 0 {
                    self.metadataBackfillStatus = uiText("已完成多语言补齐：更新 \(updated) 条。", "Backfill complete: updated \(updated) item(s).")
                } else {
                    self.metadataBackfillStatus = uiText("未新增缓存，请检查授权和网络，或确认是否已有缓存。", "No new cache added. Check authorization/network or existing cache.")
                }
            }
        }
    }

    public func refreshAllMetadataForCurrentLanguage() async {
        await refreshMediaLanguages()
    }

    public func galleryMetadata(_ entry: VFSEntry, sourceKey: String? = nil) async -> VideoEntryDetailMetadata? {
        await tmdbMetadataCache.resolveMetadata(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry),
            sourceKey: sourceKey, relativePath: entry.relativePath)
    }

    public func reloadNetworkSources() async {
        let loaded = await networkSourceStore.all()
        let changed = (networkSources != loaded)
        if changed {
            networkSources = loaded
        }
        hasLoadedNetworkSources = true
        if changed {
            updatePersistentMirrorIfNeeded()
        }
        await pruneStaleGallerySourcesIfReady()
    }

    private func pruneStaleGallerySourcesIfReady() async {
        guard hasLoadedLocalSources && hasLoadedNetworkSources else { return }
        let keys = Set(allSources.map(GalleryTitle.key))
        do {
            try await tmdbMetadataCache.removeGallerySources(keeping: keys)
            let previousCount = galleryTitles.count
            galleryTitles.removeAll { !keys.contains($0.sourceKey) }
            if galleryTitles.count != previousCount {
                rebuildGalleryLookupIndexes()
                let nextSourceKeys = Set(galleryTitles.map(\.sourceKey))
                if activeGallerySourceKeys != nextSourceKeys {
                    activeGallerySourceKeys = nextSourceKeys
                }
                updateWatching()
            }
        } catch {
            sourcesErrorMessage = friendlyError(error, context: uiText("清理旧媒体源索引失败"))
        }
    }

    public func hasSavedNetworkSecret(for sourceId: String) -> Bool {
        if let keychain = networkCredentialStore as? KeychainNetworkSourceCredentialStore {
            return keychain.containsSecret(for: sourceId)
        }
        if let secret = try? networkCredentialStore.loadSecret(for: sourceId) {
            return !secret.isEmpty
        }
        return false
    }

    public func saveNetworkSource(
        _ draft: NetworkMediaSourceConfig,
        secret: NetworkSourceSecret?,
        keepExistingSecretIfEmpty: Bool = true
    ) async {
        isSourcesBusy = true
        sourcesErrorMessage = nil
        sourcesStatusMessage = nil
        defer { isSourcesBusy = false }

        var config = draft
        config.isSyncedWithBackend = false
        let isEditing = networkSources.contains { $0.id == draft.id }

        do {
            if isEditing {
                cancelScan(config.id)
                lastScannedFingerprints.removeValue(forKey: config.id)
                persistScanFingerprints()
                invalidateMediaServerSession(sourceId: config.id)
                if activeNetworkSource?.id == config.id { cancelDirectoryRead() }
                await directoryCache.clear(config.id)
            }
            try await networkSourceStore.upsert(config)
            if let secret, !secret.isEmpty {
                try networkCredentialStore.saveSecret(secret, for: config.id)
                authorizedSecrets[config.id] = nil
                invalidateMediaServerSession(sourceId: config.id)
            } else if !keepExistingSecretIfEmpty {
                try networkCredentialStore.deleteSecret(for: config.id)
                authorizedSecrets[config.id] = nil
                invalidateMediaServerSession(sourceId: config.id)
            }

            await reloadNetworkSources()
            updatePersistentMirrorIfNeeded()
            scheduleScan(config.id, restart: true)
            if activeNetworkSource?.id == config.id {
                await openNetworkSource(config)
            }
            sourcesStatusMessage = isEditing ? uiText("已更新网络媒体源「\(config.name)」。", "Updated “\(config.name)”") : uiText("已添加网络媒体源「\(config.name)」。", "Added “\(config.name)”")
        } catch {
            sourcesErrorMessage = friendlyError(error, context: uiText("保存网络媒体源失败"))
        }
    }

    public func deleteNetworkSource(id: String) async {
        isSourcesBusy = true
        sourcesErrorMessage = nil
        defer { isSourcesBusy = false }

        if activeNetworkSource?.id == id {
            await closeRemoteBrowser()
        }
        cancelScan(id)
        lastScannedFingerprints.removeValue(forKey: id)
        persistScanFingerprints()
        invalidateMediaServerSession(sourceId: id)
        for item in offlineDownloads where item.sourceId == id && item.state != .completed {
            companionSubtitleTasks.removeValue(forKey: item.id)?.cancel()
        }
        await offlineDownloadEngine.cancelUnfinished(forSourceId: id) { [weak self] in
            await self?.refreshOfflineDownloads()
        }
        do {
            try networkCredentialStore.deleteSecret(for: id)
            authorizedSecrets[id] = nil
            try await networkSourceStore.delete(id: id)
            await directoryCache.clear(id)
            remoteDisplaySnapshotCache = remoteDisplaySnapshotCache.filter { !$0.key.hasPrefix("\(id)\0") }
            networkScanSummaries.removeValue(forKey: id)
            await reloadNetworkSources()
            updatePersistentMirrorIfNeeded()
            if allSources.isEmpty {
                localizationTask?.cancel()
                localizationTask = nil
                activeLocalizationSignature = nil
                pendingTrailingBackfill = false
                localizationGeneration &+= 1
            }
            await refreshGallery()
            libraryErrorMessage = nil
            sourcesStatusMessage = uiText("已删除网络媒体源并清理本机凭据。")
        } catch {
            sourcesErrorMessage = friendlyError(error, context: uiText("删除网络媒体源失败"))
        }
    }

    /// 连接并浏览网络媒体源根目录；`ephemeralSecret` 仅用于临时内存连接（绝不落盘或写 Keychain）。
    public func openNetworkSource(
        _ source: NetworkMediaSourceConfig,
        ephemeralSecret: NetworkSourceSecret? = nil
    ) async {
        cancelDirectoryRead()
        if let existing = activeNetworkSession { Task { await existing.disconnect() } }
        activeNetworkSession = nil
        makeBrowserSession = nil
        cacheBrowser = ephemeralSecret == nil
        activeNetworkSource = source
        remoteBrowserBreadcrumbs = [(title: source.name, path: "")]
        remoteBrowserEntries = []
        isRemoteBrowserLoading = true
        remoteBrowserErrorMessage = nil

        let secret: NetworkSourceSecret?
        do {
            secret = try ephemeralSecret ?? credential(source.id, interactive: true)
        } catch {
            activeNetworkSource = nil
            isRemoteBrowserLoading = false
            sourcesErrorMessage = friendlyError(error, context: uiText("无法读取已存凭据，请允许访问钥匙串后再试"))
            return
        }
        makeBrowserSession = { [sessionConfiguration] in
            NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: sessionConfiguration))
        }
        activeNetworkSession = makeBrowserSession?()
        await loadRemoteDirectory(path: "")
    }

    private func remoteDisplaySnapshotKey(sourceId: String, path: String, listMode: Bool) -> String {
        "\(sourceId)\0\(path)\0\(listMode ? 1 : 0)"
    }

    private func prepareRemoteDirectoryDisplay(for path: String, refreshing: Bool) {
        guard let source = activeNetworkSource else { return }
        let listMode = UserDefaults.standard.bool(forKey: "files.listMode")
        let key = remoteDisplaySnapshotKey(sourceId: source.id, path: path, listMode: listMode)
        remoteBrowserErrorMessage = nil
        if refreshing {
            if remoteBrowserEntries.isEmpty {
                isRemoteBrowserLoading = true
            }
            return
        }
        if let snapshot = remoteDisplaySnapshotCache[key] {
            remoteBrowserEntries = snapshot
            isRemoteBrowserLoading = false
        } else {
            remoteBrowserEntries = []
            isRemoteBrowserLoading = true
        }
    }

    public func beginOpenRemoteSubdirectory(_ entry: VFSEntry) {
        guard entry.isDirectory else { return }
        remoteBrowserBreadcrumbs.append((title: entry.name, path: entry.relativePath))
        prepareRemoteDirectoryDisplay(for: entry.relativePath, refreshing: false)
        Task { await loadRemoteDirectory(path: entry.relativePath, alreadyPrepared: true) }
    }

    public func beginNavigateRemoteUp() {
        guard remoteBrowserBreadcrumbs.count > 1 else { return }
        remoteBrowserBreadcrumbs.removeLast()
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        prepareRemoteDirectoryDisplay(for: path, refreshing: false)
        Task { await loadRemoteDirectory(path: path, alreadyPrepared: true) }
    }

    public func beginNavigateRemoteBreadcrumb(index: Int) {
        guard index >= 0, index < remoteBrowserBreadcrumbs.count else { return }
        remoteBrowserBreadcrumbs = Array(remoteBrowserBreadcrumbs.prefix(index + 1))
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        prepareRemoteDirectoryDisplay(for: path, refreshing: false)
        Task { await loadRemoteDirectory(path: path, alreadyPrepared: true) }
    }

    public func openRemoteSubdirectory(_ entry: VFSEntry) async {
        guard entry.isDirectory else { return }
        remoteBrowserBreadcrumbs.append((title: entry.name, path: entry.relativePath))
        prepareRemoteDirectoryDisplay(for: entry.relativePath, refreshing: false)
        await loadRemoteDirectory(path: entry.relativePath, alreadyPrepared: true)
    }

    public func navigateRemoteUp() async {
        guard remoteBrowserBreadcrumbs.count > 1 else { return }
        remoteBrowserBreadcrumbs.removeLast()
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        prepareRemoteDirectoryDisplay(for: path, refreshing: false)
        await loadRemoteDirectory(path: path, alreadyPrepared: true)
    }

    public func navigateRemoteBreadcrumb(index: Int) async {
        guard index >= 0, index < remoteBrowserBreadcrumbs.count else { return }
        remoteBrowserBreadcrumbs = Array(remoteBrowserBreadcrumbs.prefix(index + 1))
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        prepareRemoteDirectoryDisplay(for: path, refreshing: false)
        await loadRemoteDirectory(path: path, alreadyPrepared: true)
    }

    public func refreshRemoteDirectory() async {
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        await loadRemoteDirectory(path: path, refreshing: true)
    }

    /// 网格/列表布局切换时优先从内存快照或本地目录缓存瞬时重投影，避免把 Grid 平铺项残留进 List 视图或强刷网络。
    public func reloadRemoteDirectoryForLayoutChange() async {
        guard let source = activeNetworkSource else { return }
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        let listMode = UserDefaults.standard.bool(forKey: "files.listMode")
        let snapshotKey = remoteDisplaySnapshotKey(sourceId: source.id, path: path, listMode: listMode)
        // 取消可能仍在途的旧布局读取，防止旧读取晚归覆写新布局。
        cancelDirectoryRead(resetLoading: false)
        let request = directoryRequest
        if let snapshot = remoteDisplaySnapshotCache[snapshotKey] {
            remoteBrowserEntries = snapshot
            isRemoteBrowserLoading = false
            return
        }
        if cacheBrowser, let cached = await directoryCache.read(source: source, path: path) {
            guard request == directoryRequest else { return }
            let projected: [VFSEntry]
            if listMode {
                projected = cached
            } else {
                projected = await FolderPosterGridHelper.flattenMultiSeasonFolders(in: cached) { [directoryCache] p in
                    await directoryCache.read(source: source, path: p)
                }
            }
            guard request == directoryRequest,
                  activeNetworkSource?.id == source.id,
                  (remoteBrowserBreadcrumbs.last?.path ?? "") == path,
                  UserDefaults.standard.bool(forKey: "files.listMode") == listMode else { return }
            remoteBrowserEntries = projected
            remoteDisplaySnapshotCache[snapshotKey] = projected
            isRemoteBrowserLoading = false
            return
        }
        prepareRemoteDirectoryDisplay(for: path, refreshing: false)
        await loadRemoteDirectory(path: path, refreshing: false, alreadyPrepared: true)
    }

    private func cancelDirectoryRead(resetLoading: Bool = true) {
        directoryRequest = UUID()
        directoryRead?.cancel()
        directoryRead = nil
        directoryTimeout?.cancel()
        directoryTimeout = nil
        if resetLoading {
            isRemoteBrowserLoading = false
        }
    }

    public func closeRemoteBrowser() async {
        cancelDirectoryRead()
        if let session = activeNetworkSession { Task { await session.disconnect() } }
        activeNetworkSession = nil
        makeBrowserSession = nil
        activeNetworkSource = nil
        remoteBrowserBreadcrumbs = []
        remoteBrowserEntries = []
        remoteBrowserErrorMessage = nil
        remoteDisplaySnapshotCache.removeAll()
    }

    private func loadRemoteDirectory(path: String, refreshing: Bool = false, alreadyPrepared: Bool = false) async {
        // A cancelled synchronous SMB read still owns its actor until libsmb2 returns.
        if directoryRead != nil { replaceBlockedSMBSession() }
        guard let session = activeNetworkSession, let source = activeNetworkSource else { return }
        cancelDirectoryRead(resetLoading: false)
        let request = directoryRequest
        let listMode = UserDefaults.standard.bool(forKey: "files.listMode")
        let snapshotKey = remoteDisplaySnapshotKey(sourceId: source.id, path: path, listMode: listMode)
        if !alreadyPrepared {
            prepareRemoteDirectoryDisplay(for: path, refreshing: refreshing)
        }
        let hadSnapshotOrVisible = !remoteBrowserEntries.isEmpty
        if !hadSnapshotOrVisible {
            // 读取磁盘缓存与多季目录平铺期间始终保持 loading 状态，绝不出现 entries 为空且 loading 为 false 的闪屏窗口。
            isRemoteBrowserLoading = true
        }
        let cached: [VFSEntry]?
        if hadSnapshotOrVisible {
            cached = remoteBrowserEntries
        } else if cacheBrowser {
            cached = await directoryCache.read(source: source, path: path)
            guard request == directoryRequest else { return }
            if let cached {
                let flattened: [VFSEntry]
                if listMode {
                    flattened = cached
                } else {
                    flattened = await FolderPosterGridHelper.flattenMultiSeasonFolders(in: cached) { [directoryCache] p in
                        await directoryCache.read(source: source, path: p)
                    }
                }
                guard request == directoryRequest else { return }
                if remoteBrowserEntries != flattened {
                    remoteBrowserEntries = flattened
                }
                remoteDisplaySnapshotCache[snapshotKey] = flattened
                isRemoteBrowserLoading = false
            }
        } else {
            cached = nil
        }
        let read = Task { try await session.listDirectory(at: path) }
        directoryRead = read
        // A blocking SMB call may not observe cancellation until it returns.
        // End UI waiting independently, and ignore its eventual result.
        directoryTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.directoryRequest == request else { return }
            self.replaceBlockedSMBSession()
            self.cancelDirectoryRead()
            self.remoteBrowserErrorMessage = cached == nil ? uiText("目录读取超时，请检查网络后重试。") : uiText("刷新超时，正在显示上次读取的内容。")
        }
        do {
            let entries = try await read.value
            guard request == directoryRequest else { return }
            directoryTimeout?.cancel()
            directoryRead = nil
            if cacheBrowser { await directoryCache.store(entries, source: source, path: path) }
            guard request == directoryRequest else { return }
            let flattened: [VFSEntry]
            if listMode {
                flattened = entries
            } else {
                flattened = await FolderPosterGridHelper.flattenMultiSeasonFolders(in: entries) { [directoryCache] p in
                    await directoryCache.read(source: source, path: p)
                }
            }
            guard request == directoryRequest else { return }
            if remoteBrowserEntries != flattened {
                remoteBrowserEntries = flattened
            }
            remoteDisplaySnapshotCache[snapshotKey] = flattened
            isRemoteBrowserLoading = false
            if [.smb, .http, .webdav].contains(source.protocolKind) {
                try? await tmdbMetadataCache.rememberGallery(source: source, files: entries, replacingDirectory: path)
            }
        } catch {
            guard request == directoryRequest else { return }
            directoryTimeout?.cancel()
            directoryRead = nil
            isRemoteBrowserLoading = false
            replaceBlockedSMBSession()
            if case VFSError.permissionDenied = error {
                remoteBrowserEntries = []
                remoteDisplaySnapshotCache = remoteDisplaySnapshotCache.filter { !$0.key.hasPrefix("\(source.id)\0") }
                if cacheBrowser { await directoryCache.clear(source.id) }
                guard directoryRequest == request else { return }
            }
            remoteBrowserErrorMessage = friendlyError(error, context: remoteBrowserEntries.isEmpty ? uiText("连接或读取远端目录失败") : uiText("刷新失败，已保留上次内容"))
        }
    }

    /// 构造本地文件直连播放请求，并自动扫描同级文件夹下的外挂字幕。
    /// 构造网络媒体源点播请求，自动扫描并预取同级文件夹下的外挂字幕，在关窗时统一释放代理/连接与临时字幕。
    public func prepareRemotePlaybackRequest(for entry: VFSEntry, startFromBeginning: Bool = false) async -> PlaybackLaunchRequest? {
        lastPlaybackErrorMessage = nil
        guard let source = activeNetworkSource, let session = activeNetworkSession else {
            let msg = uiText("当前未连接到网络媒体源。")
            remoteBrowserErrorMessage = msg
            lastPlaybackErrorMessage = msg
            return nil
        }
        let key = GalleryTitle.key(source)
        let capturedSourceId = source.id
        let capturedSiblings = remoteBrowserEntries
        if let offlineURL = await offlineDownloadEngine.completedFileURL(sourceKey: key, relativePath: entry.relativePath) {
            guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else { return nil }
            return await makeOfflineLaunchRequest(url: offlineURL, title: entry.name, sourceKey: key, entry: entry, startFromBeginning: startFromBeginning)
        }
        await pullMediaServerStateIfEnabled(source: source, sourceKey: key, entry: entry)
        guard !Task.isCancelled,
              activeNetworkSource?.id == capturedSourceId,
              activeNetworkSession === session else { return nil }
        guard let request = await prepareRemotePlaybackRequest(for: entry, session: session, siblings: capturedSiblings, reportToBrowser: true) else { return nil }
        guard !Task.isCancelled, activeNetworkSource?.id == capturedSourceId else {
            if let sid = request.playbackSessionId { await releasePlaybackSession(id: sid) }
            return nil
        }
        return resumed(request, key: key, entry: entry, startFromBeginning: startFromBeginning)
    }

    public func prepareGalleryPlayback(_ entry: VFSEntry, sourceKey: String, startFromBeginning: Bool = false) async -> PlaybackLaunchRequest? {
        lastPlaybackErrorMessage = nil
        // P0-6: 若该影片已离线下载，断网也可直接打开本地离线文件（同时挂载离线伴随字幕）。
        if let offlineURL = await offlineDownloadEngine.completedFileURL(sourceKey: sourceKey, relativePath: entry.relativePath) {
            guard !Task.isCancelled else { return nil }
            return await makeOfflineLaunchRequest(
                url: offlineURL,
                title: entry.name,
                sourceKey: sourceKey,
                entry: entry,
                startFromBeginning: startFromBeginning
            )
        }
        guard let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }) else {
            lastPlaybackErrorMessage = uiText("找不到对应的媒体源，可能已被移除。", "Media source was not found and may have been removed.")
            return nil
        }
        if source.protocolKind == .local {
            do {
                let root = try await localRoot(source.id)
                let scoped = root.startAccessingSecurityScopedResource()
                let fs = LocalVFS(rootURL: root)
                guard let file = try? fs.resolveURL(for: entry.relativePath), FileManager.default.fileExists(atPath: file.path) else {
                    if scoped { root.stopAccessingSecurityScopedResource() }
                    lastPlaybackErrorMessage = uiText("未找到本地视频文件，请检查文件位置是否变更。", "Local video file was not found. Check whether the file was moved or deleted.")
                    return nil
                }
                let parent = (entry.relativePath as NSString).deletingLastPathComponent
                let id = UUID().uuidString
                activePlaybackSessions[id] = ActivePlaybackSessionEntry(headers: nil, externalSubtitles: {
                    let siblings = (try? await fs.listDirectory(at: parent)) ?? []
                    return VideoFilenameMetadataParser.subtitleChoices(for: entry, in: siblings).compactMap { try? fs.resolveURL(for: $0.relativePath) }.map(SubtitleChoice.init(url:))
                }, onRelease: {
                    if scoped { root.stopAccessingSecurityScopedResource() }
                })
                return resumed(PlaybackLaunchRequest(url: file, title: entry.name, playbackSessionId: id), key: sourceKey, entry: entry, startFromBeginning: startFromBeginning)
            } catch {
                lastPlaybackErrorMessage = friendlyError(error, context: uiText("打开文件失败"))
                return nil
            }
        }
        if [.emby, .jellyfin, .plex].contains(source.protocolKind) {
            let session: NetworkSourceSession
            do { session = try reusableMediaServerSession(for: source, interactive: true) }
            catch {
                lastPlaybackErrorMessage = uiText("未能读取钥匙串，请在文件中打开共享并授权。")
                return nil
            }
            await pullMediaServerStateIfEnabled(source: source, sourceKey: sourceKey, entry: entry)
            guard !Task.isCancelled, allSources.contains(where: { $0.id == source.id && GalleryTitle.key($0) == sourceKey }) else { return nil }
            let request = await prepareRemotePlaybackRequest(for: entry, session: session, siblings: nil, reportToBrowser: false)
            guard !Task.isCancelled else {
                if let sid = request?.playbackSessionId { await releasePlaybackSession(id: sid) }
                return nil
            }
            return request.map { resumed($0, key: sourceKey, entry: entry, startFromBeginning: startFromBeginning) }
        }
        let secret: NetworkSourceSecret?
        do { secret = try credential(source.id, interactive: true) }
        catch {
            lastPlaybackErrorMessage = uiText("未能读取钥匙串，请在文件中打开共享并授权。")
            return nil
        }
        let session = NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: sessionConfiguration))
        // The indexed entry already contains the path (or server ID) needed to start.
        // A directory listing is optional and must never gate video access.
        let request = await prepareRemotePlaybackRequest(for: entry, session: session, siblings: nil, reportToBrowser: false)
        await session.disconnect()
        return request.map { resumed($0, key: sourceKey, entry: entry, startFromBeginning: startFromBeginning) }
    }

    private func prepareRemotePlaybackRequest(for entry: VFSEntry, session: NetworkSourceSession,
                                              siblings knownEntries: [VFSEntry]?,
                                              reportToBrowser: Bool = false) async -> PlaybackLaunchRequest? {
        lastPlaybackErrorMessage = nil
        if reportToBrowser {
            remoteBrowserErrorMessage = nil
        }
        do {
            let target = try await session.preparePlaybackTarget(for: entry)
            let playbackSessionId = UUID().uuidString

            let cleanupTempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("orbiray-remote-subs", isDirectory: true)
                .appendingPathComponent(playbackSessionId, isDirectory: true)
            let subtitles: @Sendable () async -> [SubtitleChoice] = {
                let parent = (entry.relativePath as NSString).deletingLastPathComponent
                let canReuseKnown: Bool = {
                    guard let knownEntries, !knownEntries.isEmpty else { return false }
                    // 海报网格平铺展开（flattenMultiSeasonFolders）会剥离 .srt/.ass 伴随文件且混入子目录条目；
                    // 仅当全部条目位于当前视频的真实父目录且包含非视频伴随项（或显式列表浏览）时才直接复用，否则按真实父目录列举以防丢字幕。
                    let sameParent = knownEntries.allSatisfy {
                        ($0.relativePath as NSString).deletingLastPathComponent == parent
                    }
                    let hasSubtitleEntry = knownEntries.contains { !$0.isDirectory && !$0.isPlayableVideo }
                    return sameParent && hasSubtitleEntry
                }()
                let siblings: [VFSEntry]
                if canReuseKnown, let knownEntries {
                    siblings = knownEntries
                } else {
                    guard [.smb, .webdav, .http].contains(session.config.protocolKind) else { return [] }
                    let reader = await session.subtitleReader()
                    let listing = try? await reader.listDirectory(at: parent)
                    await reader.disconnect()
                    guard !Task.isCancelled, let listing else { return [] }
                    siblings = listing
                }
                let matches = VideoFilenameMetadataParser.subtitleChoices(for: entry, in: siblings)
                if !matches.isEmpty {
                    try? FileManager.default.createDirectory(at: cleanupTempDir, withIntermediateDirectories: true)
                }
                return matches.map { sub in
                    let companion = (sub.name as NSString).deletingPathExtension + ".sub"
                    let pair = sub.name.lowercased().hasSuffix(".idx") ? siblings.first {
                        !$0.isDirectory && $0.name.caseInsensitiveCompare(companion) == .orderedSame
                    } : nil
                    return SubtitleChoice(name: sub.name) {
                        let url = cleanupTempDir.appendingPathComponent((sub.name as NSString).lastPathComponent)
                        if FileManager.default.fileExists(atPath: url.path) { return url }
                        let reader = await session.subtitleReader()
                        defer { Task { await reader.disconnect() } }
                        for part in [pair, sub].compactMap({ $0 }) {
                            let bitmap = [".sup", ".sub"].contains(where: part.name.lowercased().hasSuffix)
                            let destination = part == sub ? url : url.deletingPathExtension().appendingPathExtension("sub")
                            guard !Task.isCancelled,
                                  let data = await reader.fetchFileData(relativePath: part.relativePath, maxBytes: (bitmap ? 128 : 10) * 1024 * 1024),
                                  !Task.isCancelled, (try? data.write(to: destination, options: .atomic)) != nil else { return nil }
                        }
                        return url
                    }
                }
            }

            switch target {
            case .directURL(let url, let headers, let title, let hintsExt, let onRelease):
                activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
                    headers: headers.isEmpty ? nil : headers,
                    externalSubtitles: subtitles,
                    onRelease: {
                        await onRelease?()
                        try? FileManager.default.removeItem(at: cleanupTempDir)
                    }
                )
                return PlaybackLaunchRequest(
                    url: url,
                    title: title,
                    playbackSessionId: playbackSessionId,
                    hintsExtension: entry.mediaContainer ?? hintsExt
                )

            case .proxiedFile(let handle, let filename, let title, let hintsExt, let onRelease):
                let registration: StreamRegistration
                do { registration = try await loopbackProxy.register(handle: handle, filename: filename) }
                catch { await onRelease(); throw error }
                let proxy = loopbackProxy
                activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
                    headers: nil,
                    externalSubtitles: subtitles,
                    onRelease: {
                        await proxy.unregister(token: registration.token)
                        await onRelease()
                        try? FileManager.default.removeItem(at: cleanupTempDir)
                    }
                )
                return PlaybackLaunchRequest(
                    url: registration.url,
                    title: title,
                    playbackSessionId: playbackSessionId,
                    hintsExtension: entry.mediaContainer ?? hintsExt
                )
            }
        } catch {
            if !Task.isCancelled {
                let message = friendlyError(error, context: uiText("准备远端播放流失败"))
                lastPlaybackErrorMessage = message
                if reportToBrowser {
                    remoteBrowserErrorMessage = message
                }
            }
            return nil
        }
    }

    public struct StandaloneLaunchPayload: Sendable {
        public let url: URL
        public let title: String
        public let headers: [String: String]?
        public let hintsExtension: String?
        public let startPosition: Double
        public let musicMode: Bool
        public let subtitleURLs: [(label: String, url: URL)]
        public let createdAt: Date

        public init(
            url: URL,
            title: String,
            headers: [String: String]? = nil,
            hintsExtension: String? = nil,
            startPosition: Double = 0,
            musicMode: Bool = false,
            subtitleURLs: [(label: String, url: URL)] = []
        ) {
            self.url = url
            self.title = title
            self.headers = headers
            self.hintsExtension = hintsExtension
            self.startPosition = startPosition
            self.musicMode = musicMode
            self.subtitleURLs = subtitleURLs
            self.createdAt = Date()
        }
    }

    private var pendingStandalonePayloads: [URL: StandaloneLaunchPayload] = [:]

    public func registerPendingStandaloneLaunch(_ payload: StandaloneLaunchPayload) {
        let cutoff = Date().addingTimeInterval(-30)
        pendingStandalonePayloads = pendingStandalonePayloads.filter { $0.value.createdAt >= cutoff }
        pendingStandalonePayloads[payload.url] = payload
    }

    public func consumePendingStandaloneLaunch(for url: URL) -> StandaloneLaunchPayload? {
        pendingStandalonePayloads.removeValue(forKey: url)
    }

    public func makeSecurityScopedLocalLaunchRequest(
        url: URL,
        title: String? = nil,
        startPosition: Double = 0
    ) -> PlaybackLaunchRequest {
        let scoped = url.startAccessingSecurityScopedResource()
        let sid = UUID().uuidString
        activePlaybackSessions[sid] = ActivePlaybackSessionEntry(
            headers: nil,
            externalSubtitles: { [] },
            onRelease: {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
        )
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : url.deletingPathExtension().lastPathComponent
        return PlaybackLaunchRequest(
            url: url,
            title: resolvedTitle,
            startPosition: max(0, startPosition.isFinite ? startPosition : 0),
            playbackSessionId: sid
        )
    }

    public func makeDirectStreamLaunchRequest(
        url: URL,
        title: String,
        headers: [String: String]? = nil,
        hintsExtension: String? = nil,
        startPosition: Double = 0,
        subtitleURLs: [(label: String, url: URL)] = []
    ) -> PlaybackLaunchRequest {
        let sessionId: String?
        let hasHeaders = (headers?.isEmpty == false)
        let hasSubs = !subtitleURLs.isEmpty
        if hasHeaders || hasSubs {
            final class TempURLCollector: @unchecked Sendable {
                private let lock = NSLock()
                private var urls: [URL] = []
                func append(_ url: URL) { lock.withLock { urls.append(url) } }
                func drain() -> [URL] {
                    lock.withLock {
                        let copy = urls
                        urls.removeAll()
                        return copy
                    }
                }
            }
            let sid = UUID().uuidString
            let capturedHeaders = headers
            let capturedSubs = subtitleURLs
            let collector = TempURLCollector()
            activePlaybackSessions[sid] = ActivePlaybackSessionEntry(
                headers: capturedHeaders,
                externalSubtitles: {
                    capturedSubs.map { entry in
                        let subURL = entry.url
                        let ext = subURL.pathExtension.isEmpty ? "vtt" : subURL.pathExtension.lowercased()
                        let fileName = "\(entry.label).\(ext)"
                        return SubtitleChoice(name: fileName) {
                            var req = URLRequest(url: subURL)
                            req.timeoutInterval = 15
                            capturedHeaders?.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                            guard let (data, response) = try? await URLSession.shared.data(for: req),
                                  let http = response as? HTTPURLResponse,
                                  (200..<300).contains(http.statusCode),
                                  !data.isEmpty, data.count <= 10 * 1024 * 1024 else {
                                return nil
                            }
                            let tmp = FileManager.default.temporaryDirectory
                                .appendingPathComponent("orbiray-websub-\(UUID().uuidString).\(ext)")
                            guard (try? data.write(to: tmp, options: .atomic)) != nil else { return nil }
                            collector.append(tmp)
                            return tmp
                        }
                    }
                },
                onRelease: {
                    for file in collector.drain() {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
            )
            sessionId = sid
        } else {
            sessionId = nil
        }
        return PlaybackLaunchRequest(
            url: url,
            title: title,
            startPosition: max(0, startPosition.isFinite ? startPosition : 0),
            playbackSessionId: sessionId,
            hintsExtension: hintsExtension
        )
    }

    public func playbackHeaders(for sessionId: String) -> [String: String]? {
        activePlaybackSessions[sessionId]?.headers
    }

    public func playbackExternalSubtitles(for sessionId: String) async -> [SubtitleChoice] {
        await activePlaybackSessions[sessionId]?.externalSubtitles() ?? []
    }

    public func releasePlaybackSession(id sessionId: String) async {
        guard let entry = activePlaybackSessions.removeValue(forKey: sessionId) else { return }
        await entry.onRelease()
    }

    #if DEBUG && os(macOS)
    /// 仅 DEBUG 一次性启动入口：仅当 `ORBIRAY_OPEN_SMB_STDIN=1` 时从 stdin 读取单行 JSON
    /// (`{"host","share","rootPath","user","password"}`)，内存态连接该 SMB 目录并停在媒体源目录页
    /// （默认不保存。仅 remember=true 且目录连接成功后保存到本机，普通启动不读取 stdin）。
    private func checkDebugOpenSMBFromStdinIfRequested() async {
        guard ProcessInfo.processInfo.environment["ORBIRAY_OPEN_SMB_STDIN"] == "1" else {
            return
        }
        struct StdinSMBPayload: Decodable {
            let host: String
            let share: String
            let rootPath: String
            let user: String
            let password: String
            let port: Int?
            let name: String?
            let remember: Bool?
        }

        let lineData: Data? = await Task.detached(priority: .userInitiated) {
            var buffer = Data()
            let handle = FileHandle.standardInput
            while buffer.count < 64 * 1024 {
                guard let chunk = try? handle.read(upToCount: 1), !chunk.isEmpty else {
                    break
                }
                if chunk[0] == 0x0A { // '\n'
                    break
                }
                buffer.append(chunk)
            }
            return buffer.isEmpty ? nil : buffer
        }.value

        guard let lineData,
              let payload = try? JSONDecoder().decode(StdinSMBPayload.self, from: lineData),
              !payload.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !payload.share.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let displayName = (payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(payload.host)/\(payload.share)"
        let ephemeralConfig = NetworkMediaSourceConfig(
            id: "ephemeral-smb-\(UUID().uuidString)",
            name: displayName,
            protocolKind: .smb,
            host: payload.host,
            port: payload.port ?? 445,
            useHTTPS: false,
            shareName: payload.share,
            rootPath: payload.rootPath,
            username: payload.user,
            isSyncedWithBackend: false
        )
        let ephemeralSecret = NetworkSourceSecret(password: payload.password)
        pendingSwitchToSourcesSidebar = true
        await openNetworkSource(ephemeralConfig, ephemeralSecret: ephemeralSecret)
        guard payload.remember == true, activeNetworkSource?.id == ephemeralConfig.id,
              remoteBrowserErrorMessage == nil, !Task.isCancelled else { return }
        let existing = networkSources.first {
            $0.protocolKind == .smb && $0.host.caseInsensitiveCompare(payload.host) == .orderedSame &&
            ($0.port ?? 445) == (payload.port ?? 445) && $0.shareName == payload.share &&
            $0.rootPath == payload.rootPath && $0.username == payload.user && ($0.domain ?? "").isEmpty
        }
        let saved = existing ?? NetworkMediaSourceConfig(
            name: displayName, protocolKind: .smb, host: payload.host, port: payload.port ?? 445,
            shareName: payload.share, rootPath: payload.rootPath, username: payload.user
        )
        await saveNetworkSource(saved, secret: ephemeralSecret)
        if sourcesErrorMessage == nil, activeNetworkSource?.id == ephemeralConfig.id {
            activeNetworkSource = saved
        }
    }
    #endif

    // MARK: - Preferences & Errors

    private func savePreferences() {
        let prefs = PersistedAppPreferences(
            preferNativeDolbyMode: preferNativeDolbyMode,
            iCloudSyncEnabled: iCloudSyncEnabled,
            mediaServerSyncEnabled: mediaServerSyncEnabled
        )
        if let data = try? JSONEncoder().encode(prefs) {
            try? FileManager.default.createDirectory(
                at: preferencesFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: preferencesFileURL, options: .atomic)
            updatePersistentMirrorIfNeeded()
        }
    }

    private func friendlyError(_ error: Error, context: String) -> String {
        if let issue = PlaybackIssue.classify(error) {
            return context + " · " + issue.text(english: AppLanguage.english)
        }
        return "\(context)：\(Self.redactSensitiveTokens(error.localizedDescription))"
    }

    private static func redactSensitiveTokens(_ text: String) -> String {
        let patterns = [
            #"(?i)(api_key|x-plex-token|token|password|passwd)=[^&\s"']+"#,
            #"(?i)(authorization|x-emby-token|x-plex-token)\s*:\s*[^\r\n]+"#
        ]
        var sanitized = text
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(sanitized.startIndex..., in: sanitized)
                sanitized = regex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "[REDACTED]")
            }
        }
        return sanitized
    }
}

// Only cache file metadata from saved file shares. No credentials or streaming URLs.
private actor DirectoryCache {
    let root: URL
    private var memory: [String: [VFSEntry]] = [:]
    private var createdDirs: Set<String> = []
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    init(root: URL) { self.root = root }

    private func digest(_ text: String) -> String {
        let hash = SHA256.hash(data: Data(text.utf8))
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in hash {
            out.append(Self.hexDigits[Int(byte >> 4)])
            out.append(Self.hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func location(_ source: NetworkMediaSourceConfig, _ path: String) -> URL? {
        guard [.smb, .webdav, .http].contains(source.protocolKind), !source.id.hasPrefix("ephemeral-") else { return nil }
        let key = [source.protocolKind.rawValue, source.host, String(source.port ?? 0), String(source.useHTTPS),
                   source.username, source.domain ?? "", source.shareName, source.rootPath, path].joined(separator: "\0")
        return root.appendingPathComponent(digest(source.id)).appendingPathComponent(digest(key))
    }

    func read(source: NetworkMediaSourceConfig, path: String) -> [VFSEntry]? {
        guard let file = location(source, path) else { return nil }
        if let hit = memory[file.path] { return hit }
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([VFSEntry].self, from: data) else { return nil }
        memory[file.path] = decoded
        return decoded
    }

    func store(_ entries: [VFSEntry], source: NetworkMediaSourceConfig, path: String) {
        storeBatch([(path, entries)], source: source)
    }

    func storeBatch(_ items: [(path: String, entries: [VFSEntry])], source: NetworkMediaSourceConfig) {
        guard !items.isEmpty, [.smb, .webdav, .http].contains(source.protocolKind), !source.id.hasPrefix("ephemeral-") else { return }
        let sourceDir = root.appendingPathComponent(digest(source.id))
        let dirPath = sourceDir.path
        if !createdDirs.contains(dirPath) {
            try? FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            createdDirs.insert(dirPath)
        }
        let encoder = JSONEncoder()
        for (path, entries) in items {
            guard let file = location(source, path) else { continue }
            memory[file.path] = entries
            guard let data = try? encoder.encode(entries) else { continue }
            do {
                try data.write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch { /* Cache writes are optional. */ }
        }
    }

    func clear(_ id: String) {
        let dir = root.appendingPathComponent(digest(id))
        let prefix = dir.path
        memory = memory.filter { !$0.key.hasPrefix(prefix) }
        createdDirs.remove(prefix)
        try? FileManager.default.removeItem(at: dir)
    }
}
