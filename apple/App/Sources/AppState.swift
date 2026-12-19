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
}

@MainActor
public final class OrbirayAppState: ObservableObject {
    // MARK: - Published State

    @Published public var preferNativeDolbyMode: Bool {
        didSet { savePreferences() }
    }

    @Published public var libraryErrorMessage: String?

    @Published public private(set) var sourceRows: [MediaSourceRowViewModel] = []
    @Published public private(set) var networkSources: [NetworkMediaSourceConfig] = []
    @Published public private(set) var networkScanSummaries: [String: String] = [:]
    @Published public private(set) var scanningNetworkSourceIDs: Set<String> = []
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
    @Published public var browserEntries: [VFSEntry] = []
    @Published public var isLoadingBrowser: Bool = false
    @Published public var browserErrorMessage: String?

    @Published public private(set) var hasSavedTMDBAPIKey: Bool = false
    @Published public private(set) var metadataCacheSummary: String = uiText("尚未缓存影片元数据")

    // MARK: - Services

    public let runtimeEnvironment: AppRuntimeEnvironment
    public let libraryPlayerController: PlayerSessionController
    public let loopbackProxy: LocalHTTPStreamProxy
    public let bindingStore: SourceDirectoryBindingStore
    public let networkSourceStore: LocalNetworkSourceStore
    public let tmdbMetadataCache: TMDBMetadataCacheService
    private var authorizedSecrets: [String: NetworkSourceSecret] = [:]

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
        skipAutoBootstrap: Bool = false
    ) {
        self.sessionConfiguration = sessionConfiguration
        self.runtimeEnvironment = runtimeEnvironment
        self.libraryPlayerController = PlayerSessionController()
        self.loopbackProxy = LocalHTTPStreamProxy()

        let profileDir = runtimeEnvironment.profileDirectory
        let base = runtimeEnvironment.useIsolatedFileTokenStore ? profileDir :
            (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? profileDir)
        directoryCache = DirectoryCache(root: base.appendingPathComponent("Orbiray/RemoteDirectories"))
        self.preferencesFileURL = profileDir.appendingPathComponent("preferences.json")
        self.bindingStore = SourceDirectoryBindingStore(
            storageURL: profileDir.appendingPathComponent("source-bindings.json")
        )
        self.networkSourceStore = LocalNetworkSourceStore(
            storageURL: profileDir.appendingPathComponent("network-sources.json")
        )
        self.tmdbMetadataCache = TMDBMetadataCacheService(
            cacheDirectory: profileDir.appendingPathComponent("metadata-cache", isDirectory: true), urlSession: URLSession(configuration: sessionConfiguration)
        )
        if runtimeEnvironment.useIsolatedFileTokenStore {
            self.networkCredentialStore = FileNetworkSourceCredentialStore(
                fileURL: profileDir.appendingPathComponent("network-source-secrets.json")
            )
        } else {
            self.networkCredentialStore = KeychainNetworkSourceCredentialStore()
        }

        let loadedPrefs: PersistedAppPreferences? = {
            guard let data = try? Data(contentsOf: profileDir.appendingPathComponent("preferences.json")) else {
                return nil
            }
            return try? JSONDecoder().decode(PersistedAppPreferences.self, from: data)
        }()

        self.preferNativeDolbyMode = loadedPrefs?.preferNativeDolbyMode ?? false
        self.localVFS = LocalVFS(rootURL: runtimeEnvironment.initialMediaDirectory)
        if let data = try? Data(contentsOf: progressURL) {
            progress = (try? JSONDecoder().decode([String: Position].self, from: data)) ?? [:]
        }
        if !skipAutoBootstrap {
            Task { [weak self] in
                await self?.bootstrapInBackground()
            }
        }
    }

    private let device = "local-device"
    private var localSources: [NetworkMediaSourceConfig] = []
    private var allSources: [NetworkMediaSourceConfig] { networkSources + localSources }
    private var scans: [String: Task<Void, Never>] = [:]
    private struct Position: Codable {
        let seconds: Double
        let duration: Double
        let updated: Date
    }
    private var progress = [String: Position]()
    @Published public private(set) var watching: [String: Double] = [:]
    private func updateWatching() {
        var values = [String: Double]()
        for title in galleryTitles where !progress.isEmpty {
            let latest = title.seasons.values.joined().compactMap { progress[playbackID(title.sourceKey, $0)] }
                .max { $0.updated < $1.updated }
            if let latest { values[title.id] = latest.seconds / latest.duration }
        }
        watching = values
    }
    private var progressURL: URL { runtimeEnvironment.profileDirectory.appendingPathComponent("local-progress.json") }

    private func bootstrapInBackground() async {
        await reloadNetworkSources()
        await refreshSources()
        await refreshGallery()
        await refreshMetadataCacheSummary()
        #if os(macOS) && DEBUG
        await checkDebugOpenSMBFromStdinIfRequested()
        #endif
        await configureTranslations()
        rescanAll()
        // Previously indexed sources may be offline. Repair using the saved media IDs.
        for title in galleryTitles where title.poster == nil {
            guard !Task.isCancelled else { return }
            if let first = title.seasonNumbers.first, let file = title.seasons[first]?.first,
               await tmdbMetadataCache.repairIndexedPoster(for: file, apiKey: currentTMDBAPIKey()) {
                await refreshGallery()
            }
        }
    }

    public func refreshSources() async {
        await bindingStore.adoptSingleProfile(on: device)
        let bindings = await bindingStore.allBindings(forUserId: device)
        localSources = bindings.values.sorted { $0.updatedAt < $1.updatedAt }.map {
            NetworkMediaSourceConfig(id: $0.sourceId, name: URL(fileURLWithPath: $0.displayPath).lastPathComponent,
                                     protocolKind: .local, host: "", rootPath: $0.displayPath)
        }
        updateRows()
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
        await bindingStore.unbind(userId: device, sourceId: sourceId)
        await refreshSources()
        await refreshGallery()
    }

    public func savePlaybackProgress(itemId: String, positionSec: Double, durationSec: Double,
                                     selectedAudioTrack: Int? = nil, selectedSubTrack: Int? = nil) async {
        guard durationSec.isFinite, durationSec > 0, positionSec.isFinite else { return }
        progress[itemId] = positionSec >= durationSec * 0.95 || positionSec <= 0 ? nil :
            Position(seconds: positionSec, duration: durationSec, updated: Date())
        updateWatching()
        do {
            try FileManager.default.createDirectory(at: progressURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(progress).write(to: progressURL, options: .atomic)
        } catch { libraryErrorMessage = uiText("无法保存本机播放进度") }
    }

    private func playbackID(_ key: String, _ entry: VFSEntry) -> String {
        SHA256.hash(data: Data((key + "\0" + entry.relativePath).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func resumed(_ request: PlaybackLaunchRequest, key: String, entry: VFSEntry) -> PlaybackLaunchRequest {
        let id = playbackID(key, entry)
        return PlaybackLaunchRequest(url: request.url, title: request.title, itemId: id, startPosition: progress[id]?.seconds ?? 0,
                                     playbackSessionId: request.playbackSessionId, hintsExtension: request.hintsExtension)
    }

    public func rescanAll() {
        for source in allSources { scheduleScan(source.id) }
    }

    private func cancelScan(_ id: String) {
        scans.removeValue(forKey: id)?.cancel()
        scanningNetworkSourceIDs.remove(id)
        networkScanSummaries[id] = nil
    }

    // Keep the metadata pipeline bounded; never enqueue the entire NAS at once.
    private func matchArtwork(_ files: [VFSEntry], apiKey: String?, concurrency: Int = 5) async {
        let cache = tmdbMetadataCache
        var next = files.makeIterator()
        var lastUpdate = ContinuousClock.now
        await withTaskGroup(of: Bool.self) { group in
            func submit(_ file: VFSEntry) {
                group.addTask {
                    guard !Task.isCancelled else { return false }
                    let info = await cache.resolveMetadata(for: VideoFilenameMetadataParser.metadataFilename(for: file),
                        apiKey: apiKey, folderSeason: VideoFilenameMetadataParser.folderSeason(for: file))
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
                if dirty && ContinuousClock.now - lastUpdate > .seconds(1) {
                    await refreshGallery()
                    lastUpdate = .now
                    dirty = false
                }
            }
            if dirty && !Task.isCancelled { await refreshGallery() }
        }
    }

    public func scheduleScan(_ id: String, restart: Bool = false) {
        if restart { cancelScan(id) }
        guard scans[id] == nil, let source = allSources.first(where: { $0.id == id }) else { return }
        scanningNetworkSourceIDs.insert(id)
        sourcesErrorMessage = nil
        libraryErrorMessage = nil
        updateRows()
        scans[id] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    scans[id] = nil
                    scanningNetworkSourceIDs.remove(id)
                    updateRows()
                }
            }
            do {
                let apiKey = currentTMDBAPIKey()
                let key = GalleryTitle.key(source)
                // Start a small sample during discovery, rotating past repeatedly unmatchable titles.
                let early = galleryTitles.filter { $0.sourceKey == key && $0.id.contains(":pending:") }
                    .shuffled().prefix(12).compactMap { $0.seasons[$0.seasonNumbers.first ?? -1]?.first }
                async let warmup: Void = matchArtwork(early, apiKey: apiKey, concurrency: 2)
                let (files, skipped) = try await discover(source)
                try Task.checkCancellation()
                try await tmdbMetadataCache.rememberGallery(source: source, files: files, replaceAll: true, preservingFolders: skipped)
                await refreshGallery()
                let attempted = Set(early)
                let titles = galleryTitles.filter { $0.sourceKey == key }
                let representatives = titles.shuffled().flatMap { title in
                    title.seasonNumbers.compactMap { title.seasons[$0]?.first }
                }.filter { !attempted.contains($0) }
                await matchArtwork(representatives, apiKey: apiKey, concurrency: early.isEmpty ? 5 : 3)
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
    }

    private func localRoot(_ id: String) async throws -> URL {
        guard case .resolved(let url, _) = await bindingStore.resolve(userId: device, sourceId: id) else {
            throw VFSError.invalidPath(uiText("请重新选择文件夹"))
        }
        return url
    }

    // Keep original names and opaque item IDs for Plex, Jellyfin and Emby.
    private func discover(_ source: NetworkMediaSourceConfig) async throws -> ([VFSEntry], [String]) {
        let root = source.protocolKind == .local ? try await localRoot(source.id) : nil
        let scoped = root?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { root?.stopAccessingSecurityScopedResource() } }
        let local = root.map { LocalVFS(rootURL: $0) }
        let session = local == nil ? NetworkSourceSession(config: source, secret: try credential(source.id), urlSession: URLSession(configuration: sessionConfiguration)) : nil
        defer { if let session { Task { await session.disconnect() } } }
        var folders = [("", 0)], seen = Set<String>(), files = [VFSEntry]()
        var skipped = [String]()
        func read(_ path: String) async throws -> [VFSEntry] {
            if let local { return try await local.listDirectory(at: path) }
            guard let session else { throw VFSError.closed }
            return try await session.listDirectory(at: path)
        }
        while let (path, depth) = folders.popLast() {
            try Task.checkCancellation()
            guard seen.insert(path).inserted else { continue }
            let entries: [VFSEntry]
            do { entries = try await read(path) }
            catch {
                try Task.checkCancellation()
                guard !path.isEmpty else { throw error }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    entries = try await read(path)
                } catch {
                    try Task.checkCancellation()
                    skipped.append(path)
                    continue
                }
            }
            if local == nil, !Task.isCancelled {
                await directoryCache.store(entries, source: source, path: path)
            }
            for entry in entries where !entry.name.hasPrefix(".") && !["@eaDir", "#recycle", "#snapshot"].contains(entry.name) {
                if entry.isDirectory {
                    if depth < 32 { folders.append((entry.relativePath, depth + 1)) }
                } else if entry.isPlayableVideo { files.append(entry) }
            }
        }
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
            browsingFolder = source
        } catch { sourcesErrorMessage = friendlyError(error, context: uiText("无法打开文件夹")) }
    }

    public func closeFolder() {
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
        browsingFolder = nil
        browserEntries = []
    }

    public func preferredFile(_ title: GalleryTitle) -> VFSEntry? {
        let files = title.seasonNumbers.flatMap { title.seasons[$0] ?? [] }
        return files.compactMap { file in
            progress[playbackID(title.sourceKey, file)].map { (file, $0.updated) }
        }.max { $0.1 < $1.1 }?.0 ?? files.first
    }

    public func reloadBrowser() async {
        isLoadingBrowser = true
        browserErrorMessage = nil
        do {
            browserEntries = try await localVFS.listDirectory(at: currentBrowserPath)
        } catch {
            browserErrorMessage = error.localizedDescription
            browserEntries = []
        }
        isLoadingBrowser = false
    }

    public func openBrowserDirectory(_ entry: VFSEntry) {
        guard entry.isDirectory else { return }
        isLoadingBrowser = true
        currentBrowserPath = entry.relativePath
        Task { await reloadBrowser() }
    }

    public func navigateBrowserUp() {
        guard !currentBrowserPath.isEmpty else { return }
        let parts = currentBrowserPath.split(separator: "/").dropLast()
        isLoadingBrowser = true
        currentBrowserPath = parts.joined(separator: "/")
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
        try? networkCredentialStore.saveSecret(NetworkSourceSecret(apiToken: trimmed), for: Self.tmdbCredentialAccountKey)
        hasSavedTMDBAPIKey = true
        Task { await configureTranslations() }
    }

    public func clearTMDBAPIKey() {
        try? networkCredentialStore.deleteSecret(for: Self.tmdbCredentialAccountKey)
        hasSavedTMDBAPIKey = false
        Task { await configureTranslations() }
    }

    public func refreshMetadataCacheSummary() async {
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
        await tmdbMetadataCache.clearCache()
        await refreshGallery()
        rescanAll()
        await refreshMetadataCacheSummary()
    }

    private func currentTMDBAPIKey() -> String? {
        if let stored = try? credential(Self.tmdbCredentialAccountKey)?.apiToken,
           !stored.isEmpty {
            return stored
        }
        if let envKey = ProcessInfo.processInfo.environment["TMDB_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return envKey
        }
        return nil
    }

    public func loadSiblingPosterData(for entry: VFSEntry) async -> Data? {
        await tmdbMetadataCache.resolvePosterData(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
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
            let info = await tmdbMetadataCache.resolveCardInfo(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
            )
            await refreshMetadataCacheSummary()
            return info
        }
        guard let children = try? await localVFS.listDirectory(at: entry.relativePath) else {
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: uiText("文件夹"))
        }
        return await resolveDirectoryCardInfo(entry: entry, children: children)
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
            let info = await tmdbMetadataCache.resolveCardInfo(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
            )
            await refreshMetadataCacheSummary()
            return info
        }
        // Never enqueue speculative opendir calls on the interactive SMB connection.
        // The library scanner and explicit navigation populate this cache.
        guard cacheBrowser, let source,
              let children = await directoryCache.read(source: source, path: entry.relativePath),
              !Task.isCancelled else {
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: uiText("文件夹"))
        }
        return await resolveDirectoryCardInfo(entry: entry, children: children)
    }

    private func resolveDirectoryCardInfo(entry: VFSEntry, children: [VFSEntry]) async -> FolderPosterCardInfo {
        guard let primaryVideo = FolderPosterGridHelper.autoDetailPrimaryVideo(in: children) else {
            let visibleCount = children.filter { $0.isDirectory || $0.isPlayableVideo }.count
            let sub = visibleCount > 0 ? uiText("\(visibleCount) 项", "\(visibleCount) items") : uiText("文件夹")
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: sub)
        }
        // 卡片与进入文件夹后的详情页统一使用同一个主视频文件名刮削，保证内外命中同一条缓存（避免文件夹名缺少 SxxExx 被误判为电影）
        let scrapeTargetName = VideoFilenameMetadataParser.metadataFilename(for: primaryVideo)
        let info = await tmdbMetadataCache.resolveCardInfo(
            for: scrapeTargetName, apiKey: currentTMDBAPIKey(),
            folderSeason: VideoFilenameMetadataParser.folderSeason(for: primaryVideo)
        )
        await refreshMetadataCacheSummary()
        return info
    }

    public func loadFolderCardInfo(for entry: VFSEntry) async -> FolderPosterCardInfo {
        let info = await tmdbMetadataCache.resolveCardInfo(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
        )
        await refreshMetadataCacheSummary()
        return info
    }

    public func loadEpisodeStillData(for entry: VFSEntry, season: Int, episode: Int, stillURLString: String?) async -> Data? {
        await tmdbMetadataCache.resolveEpisodeStillData(
            forShowFilename: VideoFilenameMetadataParser.metadataFilename(for: entry),
            season: season,
            episode: episode,
            stillURLString: stillURLString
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
        let children: [VFSEntry]?
        if remote {
            children = try? await activeNetworkSession?.listDirectory(at: entry.relativePath)
        } else {
            children = try? await localVFS.listDirectory(at: entry.relativePath)
        }
        guard let children else { return nil }
        return FolderPosterGridHelper.autoDetailPrimaryVideo(in: children)
    }

    public func applyMetadataCandidate(_ candidate: MetadataSearchCandidate, for target: VFSEntry, remote: Bool) async -> VideoEntryDetailMetadata? {
        let source = remote ? activeNetworkSource : browsingFolder
        let primary: VFSEntry?
        if target.isDirectory, let source, await tmdbMetadataCache.hasFolderOverride(source: source, path: target.relativePath) {
            primary = nil
        } else {
            primary = await matchTarget(target, remote: remote)
        }
        let entry = primary ?? target
        let folder = primary == nil && target.isDirectory ? source.map { (source: $0, path: target.relativePath) } : nil
        guard primary != nil || folder != nil else { return nil }
        let updated = await tmdbMetadataCache.applyCandidate(
            candidate,
            forFilename: entry.isDirectory ? entry.name + ".mkv" : VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(),
            folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry), folder: folder
        )
        if updated != nil { await refreshGallery() }
        await refreshMetadataCacheSummary()
        return updated
    }

    public func invalidateMetadataCache(for target: VFSEntry, remote: Bool) async {
        if target.isDirectory, let source = remote ? activeNetworkSource : browsingFolder,
           await tmdbMetadataCache.hasFolderOverride(source: source, path: target.relativePath) {
            do { try await tmdbMetadataCache.clearFolderOverride(source: source, path: target.relativePath) }
            catch { sourcesErrorMessage = error.localizedDescription }
            return
        }
        guard let entry = await matchTarget(target, remote: remote) else { return }
        await tmdbMetadataCache.invalidateCache(for: VideoFilenameMetadataParser.metadataFilename(for: entry))
        await refreshMetadataCacheSummary()
    }

    /// 读取本地文件夹同目录 `.nfo` 与 `fanart/clearlogo/poster`，缺失字段自动由用户数据目录 TMDB 二级缓存补全。
    public func loadLocalEntryDetailMetadata(for entry: VFSEntry, siblings: [VFSEntry]) async -> VideoEntryDetailMetadata? {
        let companion = VideoFilenameMetadataParser.findCompanionEntries(for: entry, in: siblings)
        let fallbackTitle = VideoFilenameMetadataParser.parse(filename: entry.name).cleanTitle

        var parsedNFO: VideoEntryDetailMetadata?
        if let nfo = companion.nfo,
           let url = try? localVFS.resolveURL(for: nfo.relativePath),
           let data = try? Data(contentsOf: url),
           let xml = String(data: data, encoding: .utf8) {
            parsedNFO = VideoFilenameMetadataParser.parseNFO(xml: xml, fallbackTitle: fallbackTitle)
        }

        func readLocalImage(_ item: VFSEntry?, maxBytes: Int) -> Data? {
            guard let item,
                  let url = try? localVFS.resolveURL(for: item.relativePath),
                  let data = try? Data(contentsOf: url),
                  data.count <= maxBytes else { return nil }
            return data
        }

        let backdropData = readLocalImage(companion.backdrop, maxBytes: 8 * 1024 * 1024)
        let logoData = readLocalImage(companion.logo, maxBytes: 4 * 1024 * 1024)
        let posterData = companion.poster?.relativePath == companion.backdrop?.relativePath
            ? backdropData
            : readLocalImage(companion.poster, maxBytes: 6 * 1024 * 1024)

        let isTVEpisode = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) != nil
        let tmdbMeta: VideoEntryDetailMetadata?
        if parsedNFO == nil || backdropData == nil || (parsedNFO?.cast.isEmpty ?? true) || isTVEpisode {
            tmdbMeta = await tmdbMetadataCache.resolveMetadata(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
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
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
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
            episodes: mergedEpisodes, matchedSeason: tmdb?.matchedSeason
        )
    }

    // MARK: - Network Media Sources (SMB / WebDAV / HTTP(HLS) / Emby / Jellyfin / Plex)

    @Published public private(set) var galleryTitles: [GalleryTitle] = []

    private func configureTranslations() async {
        await tmdbMetadataCache.configureTranslations(apiKey: currentTMDBAPIKey()) { [weak self] in
            guard MediaLanguage.metadata.selection.hasPrefix("en") || MediaLanguage.artwork.selection.hasPrefix("en") else { return }
            await self?.refreshGallery()
        }
    }

    func refreshMediaLanguages() async {
        await refreshGallery()
        let choices = [MediaLanguage.metadata.selection, MediaLanguage.artwork.selection]
        guard choices.contains(where: { !["auto", "zh-CN", "en", "en-CN", "en-US", "en-GB"].contains($0) }),
              let key = currentTMDBAPIKey(), !key.isEmpty else { return }
        let files = galleryTitles.compactMap { $0.seasons.values.first?.first }
        await matchArtwork(files, apiKey: key)
    }

    public func refreshGallery() async {
        let sources = allSources
        let titles = await tmdbMetadataCache.gallery(sources: sources)
        guard sources == allSources, !Task.isCancelled else { return }
        galleryTitles = titles
        updateWatching()
    }

    public func galleryMetadata(_ entry: VFSEntry) async -> VideoEntryDetailMetadata? {
        await tmdbMetadataCache.resolveMetadata(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry))
    }

    public func reloadNetworkSources() async {
        networkSources = await networkSourceStore.all()
        let keys = Set(allSources.map(GalleryTitle.key))
        galleryTitles.removeAll { !keys.contains($0.sourceKey) }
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
                if activeNetworkSource?.id == config.id { cancelDirectoryRead() }
                await directoryCache.clear(config.id)
            }
            try await networkSourceStore.upsert(config)
            if let secret, !secret.isEmpty {
                try networkCredentialStore.saveSecret(secret, for: config.id)
                authorizedSecrets[config.id] = nil
            } else if !keepExistingSecretIfEmpty {
                try networkCredentialStore.deleteSecret(for: config.id)
                authorizedSecrets[config.id] = nil
            }

            await reloadNetworkSources()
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
        do {
            try networkCredentialStore.deleteSecret(for: id)
            authorizedSecrets[id] = nil
            try await networkSourceStore.delete(id: id)
            await directoryCache.clear(id)
            networkScanSummaries.removeValue(forKey: id)
            await reloadNetworkSources()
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
        remoteBrowserErrorMessage = nil

        let secret: NetworkSourceSecret?
        do {
            secret = try ephemeralSecret ?? credential(source.id, interactive: true)
        } catch {
            activeNetworkSource = nil
            sourcesErrorMessage = friendlyError(error, context: uiText("无法读取已存凭据，请允许访问钥匙串后再试"))
            return
        }
        makeBrowserSession = { [sessionConfiguration] in
            NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: sessionConfiguration))
        }
        activeNetworkSession = makeBrowserSession?()
        await loadRemoteDirectory(path: "")
    }

    public func openRemoteSubdirectory(_ entry: VFSEntry) async {
        guard entry.isDirectory else { return }
        remoteBrowserBreadcrumbs.append((title: entry.name, path: entry.relativePath))
        await loadRemoteDirectory(path: entry.relativePath)
    }

    public func navigateRemoteUp() async {
        guard remoteBrowserBreadcrumbs.count > 1 else { return }
        remoteBrowserBreadcrumbs.removeLast()
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        await loadRemoteDirectory(path: path)
    }

    public func navigateRemoteBreadcrumb(index: Int) async {
        guard index >= 0, index < remoteBrowserBreadcrumbs.count else { return }
        remoteBrowserBreadcrumbs = Array(remoteBrowserBreadcrumbs.prefix(index + 1))
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        await loadRemoteDirectory(path: path)
    }

    public func refreshRemoteDirectory() async {
        let path = remoteBrowserBreadcrumbs.last?.path ?? ""
        await loadRemoteDirectory(path: path, refreshing: true)
    }

    private func cancelDirectoryRead() {
        directoryRequest = UUID()
        directoryRead?.cancel()
        directoryRead = nil
        directoryTimeout?.cancel()
        directoryTimeout = nil
        isRemoteBrowserLoading = false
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
    }

    private func loadRemoteDirectory(path: String, refreshing: Bool = false) async {
        // A cancelled synchronous SMB read still owns its actor until libsmb2 returns.
        if directoryRead != nil { replaceBlockedSMBSession() }
        guard let session = activeNetworkSession, let source = activeNetworkSource else { return }
        cancelDirectoryRead()
        let request = directoryRequest
        remoteBrowserErrorMessage = nil
        let visible = refreshing && !remoteBrowserEntries.isEmpty ? remoteBrowserEntries : nil
        if !refreshing { remoteBrowserEntries = [] }
        isRemoteBrowserLoading = false
        let cached = visible != nil ? visible : (cacheBrowser ? await directoryCache.read(source: source, path: path) : nil)
        guard request == directoryRequest else { return }
        if let cached { remoteBrowserEntries = cached }
        else { isRemoteBrowserLoading = true }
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
            remoteBrowserEntries = entries
            isRemoteBrowserLoading = false
            if cacheBrowser { await directoryCache.store(entries, source: source, path: path) }
            guard request == directoryRequest else { return }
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
                if cacheBrowser { await directoryCache.clear(source.id) }
                guard directoryRequest == request else { return }
            }
            remoteBrowserErrorMessage = friendlyError(error, context: remoteBrowserEntries.isEmpty ? uiText("连接或读取远端目录失败") : uiText("刷新失败，已保留上次内容"))
        }
    }

    /// 构造本地文件直连播放请求，并自动扫描同级文件夹下的外挂字幕。
    /// 构造网络媒体源点播请求，自动扫描并预取同级文件夹下的外挂字幕，在关窗时统一释放代理/连接与临时字幕。
    public func prepareRemotePlaybackRequest(for entry: VFSEntry) async -> PlaybackLaunchRequest? {
        guard let session = activeNetworkSession else {
            remoteBrowserErrorMessage = uiText("当前未连接到网络媒体源。")
            return nil
        }
        guard let source = activeNetworkSource,
              let request = await prepareRemotePlaybackRequest(for: entry, session: session, siblings: remoteBrowserEntries) else { return nil }
        return resumed(request, key: GalleryTitle.key(source), entry: entry)
    }

    public func prepareGalleryPlayback(_ entry: VFSEntry, sourceKey: String) async -> PlaybackLaunchRequest? {
        guard let source = allSources.first(where: { GalleryTitle.key($0) == sourceKey }) else { return nil }
        if source.protocolKind == .local {
            do {
                let root = try await localRoot(source.id)
                let scoped = root.startAccessingSecurityScopedResource()
                let fs = LocalVFS(rootURL: root)
                guard let file = try? fs.resolveURL(for: entry.relativePath), FileManager.default.fileExists(atPath: file.path) else {
                    if scoped { root.stopAccessingSecurityScopedResource() }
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
                return resumed(PlaybackLaunchRequest(url: file, title: entry.name, playbackSessionId: id), key: sourceKey, entry: entry)
            } catch { remoteBrowserErrorMessage = friendlyError(error, context: uiText("打开文件失败")); return nil }
        }
        let secret: NetworkSourceSecret?
        do { secret = try credential(source.id, interactive: true) }
        catch {
            remoteBrowserErrorMessage = uiText("未能读取钥匙串，请在文件中打开共享并授权。")
            return nil
        }
        let session = NetworkSourceSession(config: source, secret: secret, urlSession: URLSession(configuration: sessionConfiguration))
        // The indexed entry already contains the path (or server ID) needed to start.
        // A directory listing is optional and must never gate video access.
        let request = await prepareRemotePlaybackRequest(for: entry, session: session, siblings: nil)
        await session.disconnect()
        return request.map { resumed($0, key: sourceKey, entry: entry) }
    }

    private func prepareRemotePlaybackRequest(for entry: VFSEntry, session: NetworkSourceSession,
                                              siblings knownEntries: [VFSEntry]?) async -> PlaybackLaunchRequest? {
        remoteBrowserErrorMessage = nil
        do {
            let target = try await session.preparePlaybackTarget(for: entry)
            let playbackSessionId = UUID().uuidString

            let cleanupTempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("orbiray-remote-subs", isDirectory: true)
                .appendingPathComponent(playbackSessionId, isDirectory: true)
            let subtitles: @Sendable () async -> [SubtitleChoice] = {
                let siblings: [VFSEntry]
                if let knownEntries {
                    siblings = knownEntries
                } else {
                    guard [.smb, .webdav, .http].contains(await session.config.protocolKind) else { return [] }
                    let reader = await session.subtitleReader()
                    let parent = (entry.relativePath as NSString).deletingLastPathComponent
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
                    hintsExtension: hintsExt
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
                    hintsExtension: hintsExt
                )
            }
        } catch {
            if !Task.isCancelled { remoteBrowserErrorMessage = friendlyError(error, context: uiText("准备远端播放流失败")) }
            return nil
        }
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
        let prefs = PersistedAppPreferences(preferNativeDolbyMode: preferNativeDolbyMode)
        if let data = try? JSONEncoder().encode(prefs) {
            try? FileManager.default.createDirectory(
                at: preferencesFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: preferencesFileURL, options: .atomic)
        }
    }

    private func friendlyError(_ error: Error, context: String) -> String {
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
    init(root: URL) { self.root = root }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func location(_ source: NetworkMediaSourceConfig, _ path: String) -> URL? {
        guard [.smb, .webdav, .http].contains(source.protocolKind), !source.id.hasPrefix("ephemeral-") else { return nil }
        let key = [source.protocolKind.rawValue, source.host, String(source.port ?? 0), String(source.useHTTPS),
                   source.username, source.domain ?? "", source.shareName, source.rootPath, path].joined(separator: "\0")
        return root.appendingPathComponent(digest(source.id)).appendingPathComponent(digest(key))
    }

    func read(source: NetworkMediaSourceConfig, path: String) -> [VFSEntry]? {
        guard let file = location(source, path), let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([VFSEntry].self, from: data)
    }

    func store(_ entries: [VFSEntry], source: NetworkMediaSourceConfig, path: String) {
        guard let file = location(source, path), let data = try? JSONEncoder().encode(entries) else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { /* Cache writes are optional. */ }
    }

    func clear(_ id: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(digest(id)))
    }
}
