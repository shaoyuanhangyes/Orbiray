import Combine
import CorePlayer
import Foundation
import NetworkClient
import PlatformHUD
import SharedUI
import SwiftUI
import VFSKit

/// 运行时路径与环境配置：
/// 仅在 `#if DEBUG` 下支持环境变量覆盖接口基址与隔离配置目录，便于后台自动化验收且不污染真实用户数据。
public struct AppRuntimeEnvironment: Sendable {
    public static let defaultAPIBaseURLString = OrbirayAPIClient.defaultBaseURL.absoluteString

    public let apiBaseURLString: String
    public let isAPIBaseOverriddenByEnv: Bool
    public let profileDirectory: URL
    public let useIsolatedFileTokenStore: Bool
    public let initialMediaDirectory: URL

    public static func current() -> AppRuntimeEnvironment {
        let defaultAppSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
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
        let envBase = env["ORBIRAY_DEBUG_API_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasEnvBase = (envBase != nil && !(envBase?.isEmpty ?? true))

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
            apiBaseURLString: hasEnvBase ? envBase! : defaultAPIBaseURLString,
            isAPIBaseOverriddenByEnv: hasEnvBase,
            profileDirectory: profileDir,
            useIsolatedFileTokenStore: isolatedTokenStore,
            initialMediaDirectory: initialMedia
        )
        #else
        return AppRuntimeEnvironment(
            apiBaseURLString: defaultAPIBaseURLString,
            isAPIBaseOverriddenByEnv: false,
            profileDirectory: defaultAppSupport,
            useIsolatedFileTokenStore: false,
            initialMediaDirectory: fallbackMediaDir
        )
        #endif
    }
}

private struct PersistedAppPreferences: Codable {
    var serverBaseURL: String
    var preferNativeDolbyMode: Bool
}

/// 应用全局状态协调器：
/// - 离线播放零阻塞，未登录可随时直连本地播放
/// - 完整 M2 登录/Keychain 刷新令牌/本地源按账号绑定与扫描/四分区海报墙/详情分集/续播与离线队列/WS 实时同步
/// - macOS 预览包内置 `Contents/Helpers/media-server` 异步托管（仅默认 127.0.0.1:8787 时）
@MainActor
public final class OrbirayAppState: ObservableObject {
    // MARK: - Published State

    @Published public var serverBaseURLString: String {
        didSet { savePreferences() }
    }
    @Published public var preferNativeDolbyMode: Bool {
        didSet { savePreferences() }
    }

    @Published public private(set) var currentUserId: String?
    @Published public private(set) var currentUsername: String?
    @Published public private(set) var isAuthBusy: Bool = false
    @Published public var authErrorMessage: String?
    @Published public var authStatusMessage: String?

    @Published public private(set) var isRealtimeSyncConnected: Bool = false
    @Published public private(set) var isLibraryLoading: Bool = false
    /// 单调递增刷新版本号：本地保存进度、队列同步、目录重绑或 WS 推送变更时递增，
    /// 驱动停留中的 `MediaDetailView` 就地重拉最新进度而不重置导航栈。
    @Published public private(set) var libraryRefreshRevision: UInt64 = 0
    @Published public var libraryStatusBanner: String?
    @Published public var libraryErrorMessage: String?

    @Published public var continueWatching: [LibraryItemViewModel] = []
    @Published public var recentlyAdded: [LibraryItemViewModel] = []
    @Published public var movies: [LibraryItemViewModel] = []
    @Published public var tvShows: [LibraryItemViewModel] = []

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

    @Published public private(set) var pendingOfflineEventsCount: Int = 0
    @Published public private(set) var progressConflicts: [ProgressConflictRecord] = []
    @Published public private(set) var hasSavedTMDBAPIKey: Bool = false
    @Published public private(set) var metadataCacheSummary: String = "尚未缓存影片元数据"

    public var isSignedIn: Bool {
        currentUserId != nil && accessToken != nil
    }

    // MARK: - Services

    public let runtimeEnvironment: AppRuntimeEnvironment
    public let libraryPlayerController: PlayerSessionController
    public let loopbackProxy: LocalHTTPStreamProxy
    public private(set) var offlineQueue: OfflineProgressQueue
    public let bindingStore: SourceDirectoryBindingStore
    public let networkSourceStore: LocalNetworkSourceStore
    public let tmdbMetadataCache: TMDBMetadataCacheService
    private let networkCredentialStore: any NetworkSourceCredentialStoreProtocol
    private static let tmdbCredentialAccountKey = "__orbiray_tmdb_api_key__"

    private struct ActivePlaybackSessionEntry {
        let headers: [String: String]?
        let externalSubtitles: [URL]
        let onRelease: @Sendable () async -> Void
    }

    private var activeNetworkSession: NetworkSourceSession?
    private var activePlaybackSessions: [String: ActivePlaybackSessionEntry] = [:]

    private let tokenStore: any AuthTokenStoreProtocol
    private let preferencesFileURL: URL
    private var accessToken: String?
    private var refreshToken: String?
    private var sessionBoundBaseURL: String?
    private var cachedSources: [MediaSourceDTO] = []
    private var lastScanSummaries: [String: String] = [:]
    private var scanningSourceIDs: Set<String> = []
    /// 当前账号在本地刚保存的进度叠加（仅内存态，退出/换号清空），确保离线暂停后详情页也能立即显示最新进度
    private var localProgressOverrides: [String: (positionSec: Double, durationSec: Double, isWatched: Bool)] = [:]
    private var localVFS: LocalVFS
    private var activeProxyToken: String?
    private var syncClient: SyncWebSocketClient?
    private var reconnectTask: Task<Void, Never>?

    #if os(macOS)
    // 强持有内置预览后端 Process 与 Pipe，App 进程退出时 stdin Pipe 自然 EOF 使后端自行结束
    private var previewServerProcess: Process?
    private var previewServerStdinPipe: Pipe?
    private var previewServerStdoutPipe: Pipe?
    #endif

    public init(
        runtimeEnvironment: AppRuntimeEnvironment = .current(),
        tokenStore: (any AuthTokenStoreProtocol)? = nil,
        skipAutoBootstrap: Bool = false
    ) {
        self.runtimeEnvironment = runtimeEnvironment
        self.libraryPlayerController = PlayerSessionController()
        self.loopbackProxy = LocalHTTPStreamProxy()

        let profileDir = runtimeEnvironment.profileDirectory
        self.preferencesFileURL = profileDir.appendingPathComponent("preferences.json")
        self.offlineQueue = OfflineProgressQueue(storageURL: nil)
        self.bindingStore = SourceDirectoryBindingStore(
            storageURL: profileDir.appendingPathComponent("source-bindings.json")
        )
        self.networkSourceStore = LocalNetworkSourceStore(
            storageURL: profileDir.appendingPathComponent("network-sources.json")
        )
        self.tmdbMetadataCache = TMDBMetadataCacheService(
            cacheDirectory: profileDir.appendingPathComponent("metadata-cache", isDirectory: true)
        )
        if runtimeEnvironment.useIsolatedFileTokenStore {
            self.networkCredentialStore = FileNetworkSourceCredentialStore(
                fileURL: profileDir.appendingPathComponent("network-source-secrets.json")
            )
        } else {
            self.networkCredentialStore = KeychainNetworkSourceCredentialStore()
        }

        if let tokenStore {
            self.tokenStore = tokenStore
        } else if runtimeEnvironment.useIsolatedFileTokenStore {
            self.tokenStore = FileAuthTokenStore(fileURL: profileDir.appendingPathComponent("auth-session.json"))
        } else {
            self.tokenStore = KeychainAuthTokenStore()
        }

        let loadedPrefs: PersistedAppPreferences? = {
            guard let data = try? Data(contentsOf: profileDir.appendingPathComponent("preferences.json")) else {
                return nil
            }
            return try? JSONDecoder().decode(PersistedAppPreferences.self, from: data)
        }()

        // 若 DEBUG 环境变量显式指定了接口基址，优先覆盖；否则读取持久化或默认 127.0.0.1:8787
        if runtimeEnvironment.isAPIBaseOverriddenByEnv {
            self.serverBaseURLString = runtimeEnvironment.apiBaseURLString
        } else {
            self.serverBaseURLString = loadedPrefs?.serverBaseURL ?? runtimeEnvironment.apiBaseURLString
        }
        self.preferNativeDolbyMode = loadedPrefs?.preferNativeDolbyMode ?? false
        self.localVFS = LocalVFS(rootURL: runtimeEnvironment.initialMediaDirectory)

        if !skipAutoBootstrap {
            Task { [weak self] in
                await self?.bootstrapInBackground()
            }
        }
    }

    // MARK: - Background Bootstrap (Non-blocking for Offline Playback)

    private enum PreviewServerBootstrapOutcome {
        case notBundledOrCustomURL
        case startedByApp
        case failedOrPortBusy(String)
    }

    private func bootstrapInBackground() async {
        await reloadNetworkSources()
        await refreshMetadataCacheSummary()
        await refreshOfflineQueueState()
        #if os(macOS)
        let previewOutcome = await startBundledLocalPreviewServerIfNeeded()
        switch previewOutcome {
        case .notBundledOrCustomURL, .startedByApp:
            await restoreSessionIfAvailable()
        case .failedOrPortBusy(let reason):
            // 严禁向占用 8787 端口的未知进程发送 Keychain 中的刷新令牌
            authErrorMessage = reason
        }
        #if DEBUG
        await checkDebugOpenSMBFromStdinIfRequested()
        #endif
        #else
        await restoreSessionIfAvailable()
        #endif
    }

    #if os(macOS)
    /// 按本机预览服务生命周期约定：
    /// - 仅当接口基址为默认 `http://127.0.0.1:8787/api/v1`（未被环境覆盖）且 `Contents/Helpers/media-server` 存在时异步启动
    /// - 传参 `--local-preview`，独立 stdin Pipe 强持有（App 退出自然 EOF）
    /// - 等待 stdout 出现 `Orbiray listening on 127.0.0.1:8787` 后才认为由本 App 掌控的本机服务已就绪；
    ///   若启动失败或端口被其他进程占用，绝不自动向未知进程发送保存的刷新令牌。
    private func startBundledLocalPreviewServerIfNeeded() async -> PreviewServerBootstrapOutcome {
        guard !runtimeEnvironment.isAPIBaseOverriddenByEnv else { return .notBundledOrCustomURL }
        let normalized = serverBaseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard normalized == "http://127.0.0.1:8787/api/v1" else { return .notBundledOrCustomURL }

        let helperURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/media-server")
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { return .notBundledOrCustomURL }
        if previewServerProcess?.isRunning == true {
            return .startedByApp
        }

        let proc = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.executableURL = helperURL
        proc.arguments = ["--local-preview"]
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            self.previewServerProcess = proc
            self.previewServerStdinPipe = stdinPipe
            self.previewServerStdoutPipe = stdoutPipe

            let ready = await Self.waitForPreviewServerReadyLine(
                stdoutHandle: stdoutPipe.fileHandleForReading,
                expectedSubstring: "Orbiray listening on 127.0.0.1:8787",
                timeoutSeconds: 4.0
            )
            if ready && proc.isRunning {
                return .startedByApp
            } else {
                if proc.isRunning {
                    proc.terminate()
                }
                self.previewServerProcess = nil
                self.previewServerStdinPipe = nil
                self.previewServerStdoutPipe = nil
                return .failedOrPortBusy("本机预览服务启动失败或 127.0.0.1:8787 已被其他进程占用。为保护凭据未自动恢复登录，离线本地播放不受影响，可在「设置」修改服务端地址后手动登录。")
            }
        } catch {
            return .failedOrPortBusy("无法启动本机预览服务（\(error.localizedDescription)）。离线本地播放不受影响。")
        }
    }

    private nonisolated static func waitForPreviewServerReadyLine(
        stdoutHandle: FileHandle,
        expectedSubstring: String,
        timeoutSeconds: Double
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            final class ReadyState: @unchecked Sendable {
                let lock = NSLock()
                var buffer = Data()
                var resolved = false
                func resolve(_ value: Bool, on handle: FileHandle, continuation: CheckedContinuation<Bool, Never>) {
                    lock.lock()
                    let shouldResume = !resolved
                    resolved = true
                    lock.unlock()
                    if shouldResume {
                        handle.readabilityHandler = nil
                        continuation.resume(returning: value)
                    }
                }
            }

            let state = ReadyState()

            stdoutHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    state.resolve(false, on: handle, continuation: continuation)
                    return
                }
                state.lock.lock()
                state.buffer.append(chunk)
                let text = String(data: state.buffer, encoding: .utf8) ?? ""
                state.lock.unlock()

                if text.contains(expectedSubstring) {
                    state.resolve(true, on: handle, continuation: continuation)
                }
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                state.resolve(false, on: stdoutHandle, continuation: continuation)
            }
        }
    }
    #endif

    // MARK: - Auth & Keychain Session

    public func resetServerBaseURLToDefault() {
        guard !isSignedIn else {
            authErrorMessage = "请先退出登录后再修改服务端地址。"
            return
        }
        serverBaseURLString = AppRuntimeEnvironment.defaultAPIBaseURLString
        authStatusMessage = "已恢复默认本机服务地址（127.0.0.1:8787）"
        authErrorMessage = nil
    }

    @Published public private(set) var needsSessionAuthorization = false

    public func authorizeSavedSession() async {
        guard needsSessionAuthorization, !isAuthBusy, !isSignedIn else { return }
        isAuthBusy = true
        defer { isAuthBusy = false }
        await restoreSessionIfAvailable(interactive: true)
    }

    public func restoreSessionIfAvailable(interactive: Bool = false) async {
        do {
            let session: StoredAuthSession?
            #if os(macOS)
            if !interactive, let keychain = tokenStore as? KeychainAuthTokenStore {
                session = try keychain.loadSilently()
            } else {
                session = try tokenStore.load()
            }
            #else
            session = try tokenStore.load()
            #endif
            needsSessionAuthorization = false
            guard let stored = session else { return }
            let normalizedCurrent = serverBaseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let boundURL = stored.serverBaseURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
               !boundURL.isEmpty,
               boundURL != normalizedCurrent {
                // 严禁把绑定于其他服务端的刷新令牌发送到当前不同的服务端基址
                authStatusMessage = "当前服务端地址与上次登录不同，请手动登录（未登录仍可直接本地播放）。"
                return
            }
            let client = try makeAPIClient()
            let refreshed = try await client.refresh(refreshToken: stored.refreshToken)
            try applyAuthenticatedSession(refreshed, username: stored.username)
            authStatusMessage = "已从安全存储恢复登录：\(stored.username)"
            await postSignInRefresh()
        } catch AuthTokenStoreError.keychainFailure {
            needsSessionAuthorization = true
            authStatusMessage = "已保存的登录信息需要授权，可手动恢复登录或继续离线使用。"
        } catch APIClientError.unauthorized {
            try? tokenStore.clear()
            authErrorMessage = "登录已过期，请重新登录（未登录仍可直接本地播放）。"
        } catch {
            // 服务暂不可达时保留 Keychain 中的 refresh_token，不清除，允许离线继续播放
            authStatusMessage = "当前离线或服务端未启动，已保持本地直放可用。"
        }
    }

    public func register(username: String, password: String) async {
        await performAuth(username: username, password: password, isRegister: true)
    }

    public func login(username: String, password: String) async {
        await performAuth(username: username, password: password, isRegister: false)
    }

    private func performAuth(username: String, password: String, isRegister: Bool) async {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, password.utf8.count >= 8 else {
            authErrorMessage = "请输入用户名和至少 8 位密码。"
            return
        }

        isAuthBusy = true
        authErrorMessage = nil
        authStatusMessage = nil
        defer { isAuthBusy = false }

        do {
            let client = try makeAPIClient()
            let resp = isRegister
                ? try await client.register(username: trimmed, password: password)
                : try await client.login(username: trimmed, password: password)
            try applyAuthenticatedSession(resp, username: trimmed)
            authStatusMessage = isRegister ? "注册并登录成功：\(trimmed)" : "登录成功：\(trimmed)"
            await postSignInRefresh()
        } catch {
            authErrorMessage = friendlyError(error, context: isRegister ? "注册失败" : "登录失败")
        }
    }

    public func logout() async {
        isAuthBusy = true
        authErrorMessage = nil
        defer { isAuthBusy = false }

        await stopRealtimeSync()
        if let tokenToRevoke = refreshToken, let client = try? makeAPIClient() {
            try? await client.logout(refreshToken: tokenToRevoke)
        }
        try? tokenStore.clear()

        accessToken = nil
        refreshToken = nil
        sessionBoundBaseURL = nil
        currentUserId = nil
        currentUsername = nil
        // 切换为空隔离队列，确保退出后不会显示或回放前一账号的待传队列与冲突
        offlineQueue = OfflineProgressQueue(storageURL: nil)
        localProgressOverrides = [:]
        pendingOfflineEventsCount = 0
        progressConflicts = []
        cachedSources = []
        sourceRows = []
        continueWatching = []
        recentlyAdded = []
        movies = []
        tvShows = []
        lastScanSummaries = [:]
        libraryRefreshRevision &+= 1
        authStatusMessage = "已退出登录，仍可随时打开本地视频播放。"
    }

    private func applyAuthenticatedSession(_ response: AuthTokenResponse, username: String) throws {
        let normalizedBase = serverBaseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let userChanged = (self.currentUserId != response.userId || self.sessionBoundBaseURL != normalizedBase)
        self.accessToken = response.accessToken
        self.refreshToken = response.refreshToken
        self.sessionBoundBaseURL = normalizedBase
        self.currentUserId = response.userId
        self.currentUsername = username

        if userChanged {
            // 按账号隔离离线队列持久化文件，防止切换账号后回放前一账号的队列与冲突
            localProgressOverrides = [:]
            let safeUser = response.userId.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
            let queueURL = runtimeEnvironment.profileDirectory
                .appendingPathComponent("offline-progress-queue-\(safeUser).json")
            self.offlineQueue = OfflineProgressQueue(storageURL: queueURL)
            libraryRefreshRevision &+= 1
        }

        needsSessionAuthorization = false
        try tokenStore.save(
            StoredAuthSession(
                userId: response.userId,
                username: username,
                refreshToken: response.refreshToken,
                serverBaseURL: normalizedBase
            )
        )
    }

    private func postSignInRefresh() async {
        await syncOfflineQueueNow()
        await refreshSources()
        await refreshLibraryHome()
        await startRealtimeSync()
    }

    private func makeAPIClient() throws -> OrbirayAPIClient {
        let effectiveURLString = (sessionBoundBaseURL ?? serverBaseURLString)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: effectiveURLString) else {
            throw APIClientError.invalidURL(effectiveURLString)
        }
        return OrbirayAPIClient(baseURL: url, accessToken: accessToken)
    }

    /// 封装带 401 自动 refresh token 轮换重试的鉴权请求。
    private func withAuthenticatedClient<T>(
        _ operation: (OrbirayAPIClient) async throws -> T
    ) async throws -> T {
        guard accessToken != nil else {
            throw APIClientError.unauthorized
        }
        let client = try makeAPIClient()
        do {
            return try await operation(client)
        } catch APIClientError.unauthorized {
            guard let existingRefresh = refreshToken, let uname = currentUsername else {
                throw APIClientError.unauthorized
            }
            let freshClient = try makeAPIClient()
            let rotated = try await freshClient.refresh(refreshToken: existingRefresh)
            try applyAuthenticatedSession(rotated, username: uname)
            let retryClient = try makeAPIClient()
            return try await operation(retryClient)
        }
    }

    // MARK: - Media Sources & Local Directory Binding (Never Trust Server Path)

    public func refreshSources() async {
        guard let userId = currentUserId else {
            cachedSources = []
            sourceRows = []
            return
        }
        isSourcesBusy = true
        sourcesErrorMessage = nil
        defer { isSourcesBusy = false }

        do {
            let list = try await withAuthenticatedClient { try await $0.listSources() }
            cachedSources = list
            await mergeSyncedNetworkSourcesFromBackend(list)
            await rebuildSourceRows(userId: userId)
        } catch {
            sourcesErrorMessage = friendlyError(error, context: "获取媒体源失败")
        }
    }

    /// 选择本地文件夹作为媒体源：登记到服务端 -> 本地按 (userId, sourceId) 绑定目录 -> 自动触发首次扫描。
    public func addLocalFolderSource(folderURL: URL, customName: String? = nil) async {
        guard let userId = currentUserId else {
            sourcesErrorMessage = "请先登录后再添加同步媒体源。"
            return
        }

        isSourcesBusy = true
        sourcesErrorMessage = nil
        sourcesStatusMessage = nil
        defer { isSourcesBusy = false }

        let displayName = (customName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? folderURL.lastPathComponent
        // 仅上传可读标识，绝不依赖服务端 root_path 作为本机绝对路径
        let serverRootHint = "/\(folderURL.lastPathComponent)"

        do {
            let created = try await withAuthenticatedClient { client in
                try await client.createSource(
                    MediaSourcePayload(
                        name: displayName,
                        protocol: "local",
                        host: "",
                        port: nil,
                        rootPath: serverRootHint
                    )
                )
            }
            _ = try await bindingStore.bind(url: folderURL, userId: userId, sourceId: created.id)
            cachedSources.append(created)
            await rebuildSourceRows(userId: userId)
            sourcesStatusMessage = "已添加并绑定「\(created.name)」，开始扫描…"
            await scanSource(sourceId: created.id)
        } catch {
            sourcesErrorMessage = friendlyError(error, context: "添加本地媒体源失败")
        }
    }

    /// 允许用户在当前设备将已有源重新映射到本机目录（例如跨设备登录或目录移动后）。
    public func rebindLocalFolder(sourceId: String, folderURL: URL) async {
        guard let userId = currentUserId else { return }
        sourcesErrorMessage = nil
        do {
            _ = try await bindingStore.bind(url: folderURL, userId: userId, sourceId: sourceId)
            sourcesStatusMessage = "已重新绑定本机目录：\(folderURL.path)"
            await rebuildSourceRows(userId: userId)
            await refreshLibraryHome()
        } catch {
            sourcesErrorMessage = friendlyError(error, context: "重新绑定目录失败")
        }
    }

    /// 扫描或再次扫描已绑定本机目录的媒体源，并按 <=200 项且 <=4 MiB 分批上报。
    public func scanSource(sourceId: String) async {
        guard let userId = currentUserId else { return }
        sourcesErrorMessage = nil
        libraryErrorMessage = nil

        let resolution = await bindingStore.resolve(userId: userId, sourceId: sourceId)
        guard case .resolved(let folderURL, let isSecurityScoped) = resolution else {
            let msg = "该媒体源尚未在本机绑定有效目录，请点击「重新映射目录…」。"
            sourcesErrorMessage = msg
            libraryErrorMessage = msg
            return
        }

        scanningSourceIDs.insert(sourceId)
        await rebuildSourceRows(userId: userId)
        defer {
            scanningSourceIDs.remove(sourceId)
            Task { await rebuildSourceRows(userId: userId) }
        }

        let accessed = isSecurityScoped ? folderURL.startAccessingSecurityScopedResource() : false
        defer {
            if accessed { folderURL.stopAccessingSecurityScopedResource() }
        }

        do {
            let scanned = try await VFSScanner().scan(fileSystem: LocalVFS(rootURL: folderURL))
            let payloads = scanned.map {
                ScanFilePayload(
                    relativePath: $0.relativePath,
                    sizeBytes: $0.sizeBytes,
                    modifiedAt: $0.modifiedAt,
                    nfoXML: $0.nfoXML,
                    posterPath: $0.posterPath
                )
            }
            let report = try await withAuthenticatedClient { client in
                try await client.scanSourceBatched(id: sourceId, files: payloads)
            }
            let summary = "扫描完成：新增 \(report.added)、更新 \(report.updated)、未变 \(report.unchanged)、跳过 \(report.skipped)、警告 \(report.warnings)"
            lastScanSummaries[sourceId] = summary
            sourcesStatusMessage = summary
            libraryStatusBanner = summary
            await rebuildSourceRows(userId: userId)
            await refreshLibraryHome()
        } catch {
            let msg = friendlyError(error, context: "扫描媒体源失败")
            sourcesErrorMessage = msg
            libraryErrorMessage = msg
        }
    }

    public func deleteSource(sourceId: String) async {
        guard let userId = currentUserId else { return }
        isSourcesBusy = true
        sourcesErrorMessage = nil
        defer { isSourcesBusy = false }

        do {
            try await withAuthenticatedClient { try await $0.deleteSource(id: sourceId) }
            await bindingStore.unbind(userId: userId, sourceId: sourceId)
            cachedSources.removeAll { $0.id == sourceId }
            lastScanSummaries.removeValue(forKey: sourceId)
            await rebuildSourceRows(userId: userId)
            sourcesStatusMessage = "已删除媒体源（未改动本机媒体文件）。"
            await refreshLibraryHome()
        } catch {
            sourcesErrorMessage = friendlyError(error, context: "删除媒体源失败")
        }
    }

    private func rebuildSourceRows(userId: String) async {
        var rows: [MediaSourceRowViewModel] = []
        for src in cachedSources where src.protocol.lowercased() == "local" {
            let res = await bindingStore.resolve(userId: userId, sourceId: src.id)
            let boundPath: String?
            let missing: Bool
            switch res {
            case .resolved(let url, _):
                boundPath = url.path
                missing = false
            case .missingOnDisk(let lastKnown):
                boundPath = lastKnown
                missing = true
            case .unbound:
                boundPath = nil
                missing = false
            }
            rows.append(
                MediaSourceRowViewModel(
                    id: src.id,
                    name: src.name,
                    protocolName: src.protocol,
                    boundLocalPath: boundPath,
                    isBindingMissingOnDisk: missing,
                    lastScanSummary: lastScanSummaries[src.id],
                    isScanning: scanningSourceIDs.contains(src.id)
                )
            )
        }
        self.sourceRows = rows
    }

    // MARK: - Library Home, Detail & Safe Local Resolution

    public func refreshLibraryHome(offset: Int = 0, limit: Int = 60) async {
        guard let userId = currentUserId else { return }
        isLibraryLoading = true
        libraryErrorMessage = nil
        defer { isLibraryLoading = false }

        do {
            let home = try await withAuthenticatedClient { try await $0.getLibraryHome(offset: offset, limit: limit) }
            self.continueWatching = await mapCards(home.continueWatching, userId: userId)
            self.recentlyAdded = await mapCards(home.recentlyAdded, userId: userId)
            self.movies = await mapCards(home.movies, userId: userId)
            self.tvShows = await mapCards(home.tvShows, userId: userId)

            // 记录已知 revision，避免后续保存进度时 base_revision 过旧
            for card in home.continueWatching + home.recentlyAdded + home.movies + home.tvShows {
                if let p = card.progress {
                    await offlineQueue.recordKnownRevision(itemId: card.fileId, revision: p.revision)
                }
            }
            libraryRefreshRevision &+= 1
        } catch {
            libraryErrorMessage = friendlyError(error, context: "拉取媒体库首页失败")
        }
    }

    public func loadLibraryDetail(itemId: String) async -> LibraryItemViewModel? {
        guard let userId = currentUserId else { return nil }
        do {
            let detail = try await withAuthenticatedClient { try await $0.getLibraryItem(id: itemId) }
            let episodes = await mapCards(detail.files, userId: userId)
            for ep in detail.files {
                if let p = ep.progress {
                    await offlineQueue.recordKnownRevision(itemId: ep.fileId, revision: p.revision)
                }
            }
            let (fileURL, posterURL, isBound) = await resolveLocalFiles(
                userId: userId,
                sourceId: detail.sourceId,
                relativePath: detail.relativePath,
                posterPath: detail.posterPath
            )
            let mergedProgress = effectiveProgress(serverProgress: detail.progress, fileId: detail.fileId)
            let asCard = LibraryCardDTO(
                id: detail.id,
                sourceId: detail.sourceId,
                fileId: detail.fileId,
                relativePath: detail.relativePath,
                mediaType: detail.mediaType,
                title: detail.title,
                updatedAt: detail.updatedAt,
                metadataSource: detail.metadataSource,
                originalTitle: detail.originalTitle,
                tmdbId: detail.tmdbId,
                overview: detail.overview,
                releaseYear: detail.releaseYear,
                posterPath: detail.posterPath,
                posterURL: detail.posterURL,
                resolution: detail.resolution,
                hdrType: detail.hdrType,
                videoCodec: detail.videoCodec,
                audioCodec: detail.audioCodec,
                seasonNumber: detail.seasonNumber,
                episodeNumber: detail.episodeNumber,
                episodeTitle: detail.episodeTitle,
                episodeOverview: detail.episodeOverview,
                progress: mergedProgress
            )
            return LibraryItemViewModel.from(
                card: asCard,
                localURL: fileURL,
                posterFileURL: posterURL,
                isSourceBoundLocally: isBound,
                episodes: episodes
            )
        } catch {
            libraryErrorMessage = friendlyError(error, context: "加载影片详情失败")
            return nil
        }
    }

    /// 构造带 `file_id` 与最新 `startPosition` 的播放请求（支持本地绑定目录与网络媒体源，绝不直接信任服务端路径）。
    public func preparePlaybackRequest(for item: LibraryItemViewModel) async -> PlaybackLaunchRequest? {
        var startPos = item.resumePositionSec
        var rev = max(item.baseRevision, await offlineQueue.knownRevision(for: item.fileId))

        // 若在线则尝试拉取该 file_id 的最新云端进度，失败不阻塞起播
        if isSignedIn {
            if let latest = try? await withAuthenticatedClient({ try await $0.getProgress(itemId: item.fileId) }) {
                startPos = latest.isWatched ? 0 : latest.positionSec
                rev = latest.revision
                await offlineQueue.recordKnownRevision(itemId: item.fileId, revision: latest.revision)
            }
        }

        let displayTitle = item.subtitle.isEmpty ? item.title : "\(item.title) · \(item.subtitle)"

        // 1. 若属于已配置的网络媒体源（SMB / WebDAV / HTTP / Emby / Jellyfin / Plex），通过 NetworkSourceSession 起播并在关窗释放
        if let sid = item.sourceId,
           let netSource = networkSources.first(where: { $0.id == sid }),
           let relPath = item.relativePath, !relPath.isEmpty {
            let secret = try? networkCredentialStore.loadSecret(for: netSource.id)
            let session = NetworkSourceSession(config: netSource, secret: secret)
            do {
                let target = try await session.preparePlaybackTarget(relativePath: relPath, title: displayTitle)
                let playbackSessionId = UUID().uuidString
                switch target {
                case .directURL(let url, let headers, let title, let hintsExt, let onRelease):
                    activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
                        headers: headers.isEmpty ? nil : headers,
                        externalSubtitles: [],
                        onRelease: {
                            await onRelease?()
                            await session.disconnect()
                        }
                    )
                    return PlaybackLaunchRequest(
                        url: url,
                        title: title,
                        itemId: item.fileId,
                        startPosition: startPos,
                        baseRevision: rev,
                        playbackSessionId: playbackSessionId,
                        hintsExtension: hintsExt
                    )
                case .proxiedFile(let handle, let filename, let title, let hintsExt, let onRelease):
                    let registration = try await loopbackProxy.register(handle: handle, filename: filename)
                    let proxy = loopbackProxy
                    activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
                        headers: nil,
                        externalSubtitles: [],
                        onRelease: {
                            await proxy.unregister(token: registration.token)
                            await onRelease()
                            await session.disconnect()
                        }
                    )
                    return PlaybackLaunchRequest(
                        url: registration.url,
                        title: title,
                        itemId: item.fileId,
                        startPosition: startPos,
                        baseRevision: rev,
                        playbackSessionId: playbackSessionId,
                        hintsExtension: hintsExt
                    )
                }
            } catch {
                await session.disconnect()
                libraryErrorMessage = friendlyError(error, context: "无法从网络媒体源起播「\(item.title)」")
                return nil
            }
        }

        // 2. 本地绑定目录源起播
        guard item.isSourceBoundLocally, let url = item.localURL else {
            libraryErrorMessage = "无法播放「\(item.title)」：媒体源未在当前设备绑定有效本地目录或配置网络凭据，请前往「媒体源」检查。"
            return nil
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            libraryErrorMessage = "本地文件不存在（可能已移动或删除）：\(url.lastPathComponent)"
            return nil
        }

        return PlaybackLaunchRequest(
            url: url,
            title: displayTitle,
            itemId: item.fileId,
            startPosition: startPos,
            baseRevision: rev
        )
    }

    private func mapCards(_ cards: [LibraryCardDTO], userId: String) async -> [LibraryItemViewModel] {
        var result: [LibraryItemViewModel] = []
        for card in cards {
            let (fileURL, posterURL, isBound) = await resolveLocalFiles(
                userId: userId,
                sourceId: card.sourceId,
                relativePath: card.relativePath,
                posterPath: card.posterPath
            )
            let mergedProgress = effectiveProgress(serverProgress: card.progress, fileId: card.fileId)
            let mergedCard = LibraryCardDTO(
                id: card.id,
                sourceId: card.sourceId,
                fileId: card.fileId,
                relativePath: card.relativePath,
                mediaType: card.mediaType,
                title: card.title,
                updatedAt: card.updatedAt,
                metadataSource: card.metadataSource,
                originalTitle: card.originalTitle,
                tmdbId: card.tmdbId,
                overview: card.overview,
                releaseYear: card.releaseYear,
                posterPath: card.posterPath,
                posterURL: card.posterURL,
                resolution: card.resolution,
                hdrType: card.hdrType,
                videoCodec: card.videoCodec,
                audioCodec: card.audioCodec,
                seasonNumber: card.seasonNumber,
                episodeNumber: card.episodeNumber,
                episodeTitle: card.episodeTitle,
                episodeOverview: card.episodeOverview,
                progress: mergedProgress
            )
            result.append(
                LibraryItemViewModel.from(
                    card: mergedCard,
                    localURL: fileURL,
                    posterFileURL: posterURL,
                    isSourceBoundLocally: isBound
                )
            )
        }
        return result
    }

    private func effectiveProgress(serverProgress: PlaybackProgressDTO?, fileId: String) -> PlaybackProgressDTO? {
        guard let local = localProgressOverrides[fileId] else {
            return serverProgress
        }
        return PlaybackProgressDTO(
            itemId: fileId,
            positionSec: local.positionSec,
            durationSec: local.durationSec,
            isWatched: local.isWatched,
            selectedAudioTrack: serverProgress?.selectedAudioTrack,
            selectedSubTrack: serverProgress?.selectedSubTrack,
            revision: serverProgress?.revision ?? 0,
            updatedAt: Int64(Date().timeIntervalSince1970)
        )
    }

    private func resolveLocalFiles(
        userId: String,
        sourceId: String,
        relativePath: String,
        posterPath: String?
    ) async -> (fileURL: URL?, posterURL: URL?, isBound: Bool) {
        if networkSources.contains(where: { $0.id == sourceId }) {
            let cachedPoster = cachedRemotePosterURL(sourceId: sourceId, posterPath: posterPath)
            return (nil, cachedPoster, true)
        }
        let resolution = await bindingStore.resolve(userId: userId, sourceId: sourceId)
        guard case .resolved(let rootURL, _) = resolution else {
            return (nil, nil, false)
        }
        let vfs = LocalVFS(rootURL: rootURL)
        let mediaURL = try? vfs.resolveURL(for: relativePath)
        let posterURL = posterPath.flatMap { try? vfs.resolveURL(for: $0) }
        return (mediaURL, posterURL, true)
    }

    private func remotePosterCacheFileURL(sourceId: String, posterPath: String) -> URL {
        let safeSource = sourceId.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        let normalizedRel = posterPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let safeRel = normalizedRel.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
        return runtimeEnvironment.profileDirectory
            .appendingPathComponent("poster-cache", isDirectory: true)
            .appendingPathComponent(safeSource, isDirectory: true)
            .appendingPathComponent(safeRel)
    }

    private func cachedRemotePosterURL(sourceId: String, posterPath: String?) -> URL? {
        guard let posterPath, !posterPath.isEmpty else { return nil }
        let fileURL = remotePosterCacheFileURL(sourceId: sourceId, posterPath: posterPath)
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    // MARK: - Playback Progress Persistence, Offline Queue & Conflicts

    public func savePlaybackProgress(
        itemId: String,
        positionSec: Double,
        durationSec: Double,
        selectedAudioTrack: Int? = nil,
        selectedSubTrack: Int? = nil
    ) async {
        guard durationSec > 0 else { return }
        let clampedPos = max(0, min(positionSec, durationSec))
        let baseRev = await offlineQueue.knownRevision(for: itemId)
        let isWatched = clampedPos >= durationSec * 0.95

        let event = PendingProgressEvent(
            itemId: itemId,
            positionSec: clampedPos,
            durationSec: durationSec,
            isWatched: isWatched,
            selectedAudioTrack: selectedAudioTrack,
            selectedSubTrack: selectedSubTrack,
            baseRevision: baseRev
        )
        localProgressOverrides[itemId] = (clampedPos, durationSec, isWatched)
        await offlineQueue.enqueue(event)
        await refreshOfflineQueueState()
        libraryRefreshRevision &+= 1

        if isSignedIn {
            await syncOfflineQueueNow()
        }
    }

    public func syncOfflineQueueNow() async {
        guard isSignedIn else {
            await refreshOfflineQueueState()
            return
        }
        do {
            // 若 flush 遇到 401（如观看长片超过 15 分钟 access_token 过期），抛出 unauthorized 让 withAuthenticatedClient 自动轮换 refresh_token 后重放
            let summary = try await withAuthenticatedClient { client -> ProgressSyncSummary in
                let result = await offlineQueue.flush(using: client)
                if result.encounteredUnauthorized {
                    throw APIClientError.unauthorized
                }
                return result
            }
            let remainingItemIds = Set(await offlineQueue.allPendingEvents().map(\.itemId))
            for key in Array(localProgressOverrides.keys) where !remainingItemIds.contains(key) {
                localProgressOverrides.removeValue(forKey: key)
            }
            await refreshOfflineQueueState()
            if summary.conflictCount > 0 {
                libraryErrorMessage = "检测到 \(summary.conflictCount) 条播放进度冲突，请前往「设置」选择保留云端或本地覆盖。"
                libraryRefreshRevision &+= 1
            } else if summary.syncedCount > 0 {
                await refreshLibraryHome()
            }
        } catch APIClientError.unauthorized {
            authErrorMessage = "登录已过期，待同步进度已安全保留在本地队列中，重新登录后会自动补传。"
            await refreshOfflineQueueState()
        } catch {
            await refreshOfflineQueueState()
        }
    }

    public func resolveConflictUseServer(eventId: String) async {
        await offlineQueue.clearConflict(eventId: eventId)
        await refreshOfflineQueueState()
        await refreshLibraryHome()
    }

    public func resolveConflictForceLocal(_ conflict: ProgressConflictRecord) async {
        let serverRev = conflict.serverProgress?.revision ?? conflict.localEvent.baseRevision
        await offlineQueue.recordKnownRevision(itemId: conflict.localEvent.itemId, revision: serverRev)
        await offlineQueue.clearConflict(eventId: conflict.localEvent.eventId)
        let overrideEvent = PendingProgressEvent(
            itemId: conflict.localEvent.itemId,
            positionSec: conflict.localEvent.positionSec,
            durationSec: conflict.localEvent.durationSec,
            isWatched: conflict.localEvent.isWatched,
            selectedAudioTrack: conflict.localEvent.selectedAudioTrack,
            selectedSubTrack: conflict.localEvent.selectedSubTrack,
            baseRevision: serverRev
        )
        await offlineQueue.enqueue(overrideEvent)
        await syncOfflineQueueNow()
    }

    public func refreshOfflineQueueState() async {
        pendingOfflineEventsCount = await offlineQueue.allPendingEvents().count
        progressConflicts = await offlineQueue.allConflicts()
    }

    // MARK: - Realtime WebSocket Sync (GET /api/v1/ws/sync)

    public func startRealtimeSync() async {
        guard let token = accessToken, let url = URL(string: serverBaseURLString) else { return }
        reconnectTask?.cancel()
        reconnectTask = nil

        let ws = syncClient ?? SyncWebSocketClient(baseURL: url)
        self.syncClient = ws

        do {
            try await ws.connect(
                accessToken: token,
                onEvent: { [weak self] event in
                    await self?.onRealtimeSyncEvent(event)
                },
                onDisconnect: { [weak self] _ in
                    await self?.onRealtimeSyncDisconnected()
                }
            )
            isRealtimeSyncConnected = true
        } catch {
            isRealtimeSyncConnected = false
            scheduleRealtimeReconnect()
        }
    }

    private func onRealtimeSyncEvent(_ event: SyncEventMessage) async {
        isRealtimeSyncConnected = true
        await handleSyncEvent(event)
    }

    private func onRealtimeSyncDisconnected() {
        isRealtimeSyncConnected = false
        scheduleRealtimeReconnect()
    }

    public func stopRealtimeSync() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        await syncClient?.disconnect()
        syncClient = nil
        isRealtimeSyncConnected = false
    }

    private func handleSyncEvent(_ event: SyncEventMessage) async {
        switch event.type {
        case .ready, .reset:
            await refreshSources()
            await refreshLibraryHome()
        case .libraryChanged, .sourceDeleted:
            await refreshSources()
            await refreshLibraryHome()
        case .progressChanged:
            if let itemId = event.itemId, let rev = event.revision {
                await offlineQueue.recordKnownRevision(itemId: itemId, revision: rev)
                localProgressOverrides.removeValue(forKey: itemId)
            }
            await refreshLibraryHome()
        }
    }

    private func scheduleRealtimeReconnect() {
        guard isSignedIn else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.startRealtimeSync()
        }
    }

    // MARK: - Offline Direct File Browser

    public func setLocalRoot(_ url: URL) {
        self.localVFS = LocalVFS(rootURL: url)
        self.currentBrowserPath = ""
        Task { await reloadBrowser() }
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
        currentBrowserPath = entry.relativePath
        Task { await reloadBrowser() }
    }

    public func navigateBrowserUp() {
        guard !currentBrowserPath.isEmpty else { return }
        let parts = currentBrowserPath.split(separator: "/").dropLast()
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
        authStatusMessage = "已保存 TMDB API Key 至本机 Keychain。"
    }

    public func clearTMDBAPIKey() {
        try? networkCredentialStore.deleteSecret(for: Self.tmdbCredentialAccountKey)
        hasSavedTMDBAPIKey = false
        authStatusMessage = "已清除本机保存的 TMDB API Key。"
    }

    public func refreshMetadataCacheSummary() async {
        let stats = await tmdbMetadataCache.cacheStats()
        if stats.itemCount == 0 {
            metadataCacheSummary = "尚未缓存影片元数据（用户数据目录）"
        } else {
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(min(stats.totalBytes, UInt64(Int64.max))), countStyle: .file)
            metadataCacheSummary = "已缓存 \(stats.itemCount) 部影片（\(sizeText)）"
        }
    }

    public func clearMetadataCache() async {
        await tmdbMetadataCache.clearCache()
        await refreshMetadataCacheSummary()
    }

    private func currentTMDBAPIKey() -> String? {
        if let stored = try? networkCredentialStore.loadSecret(for: Self.tmdbCredentialAccountKey)?.apiToken,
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
        if !entry.isDirectory {
            let info = await tmdbMetadataCache.resolveCardInfo(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
            )
            await refreshMetadataCacheSummary()
            return info
        }
        guard let children = try? await localVFS.listDirectory(at: entry.relativePath) else {
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: "文件夹")
        }
        return await resolveDirectoryCardInfo(entry: entry, children: children)
    }

    /// 远端网络媒体源卡片信息加载：仅对单个视频文件、或仅含 1 部影片/一整季电视剧的文件夹执行刮削；
    /// 装有多个子目录或多部独立电影的分类文件夹（如 MCU、TV series）绝不触发在线刮削。
    public func loadRemoteFolderCardInfo(for entry: VFSEntry) async -> FolderPosterCardInfo {
        let source = activeNetworkSource
        if !entry.isDirectory {
            let info = await tmdbMetadataCache.resolveCardInfo(
                for: VideoFilenameMetadataParser.metadataFilename(for: entry),
                apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
            )
            await refreshMetadataCacheSummary()
            return info
        }
        guard let session = activeNetworkSession,
              let children = try? await session.listDirectory(at: entry.relativePath) else {
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: "文件夹")
        }
        if let source { try? await tmdbMetadataCache.rememberGallery(source: source, files: children, replacingDirectory: entry.relativePath) }
        return await resolveDirectoryCardInfo(entry: entry, children: children)
    }

    private func resolveDirectoryCardInfo(entry: VFSEntry, children: [VFSEntry]) async -> FolderPosterCardInfo {
        guard let primaryVideo = FolderPosterGridHelper.autoDetailPrimaryVideo(in: children) else {
            let visibleCount = children.filter { $0.isDirectory || $0.isPlayableVideo }.count
            let sub = visibleCount > 0 ? "\(visibleCount) 项" : "文件夹"
            return FolderPosterCardInfo(posterData: nil, isCollectionFolder: true, subtitleOverride: sub)
        }
        // 卡片与进入文件夹后的详情页统一使用同一个主视频文件名刮削，保证内外命中同一条缓存（避免文件夹名缺少 SxxExx 被误判为电影）
        let scrapeTargetName = VideoFilenameMetadataParser.metadataFilename(for: primaryVideo)
        let info = await tmdbMetadataCache.resolveCardInfo(
            for: scrapeTargetName, apiKey: currentTMDBAPIKey(),
            folderSeason: TMDBMetadataCacheService.explicitSeason(in: entry.name)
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

    public func searchMetadataCandidates(keyword: String, mediaTypeFilter: String) async -> [MetadataSearchCandidate] {
        await tmdbMetadataCache.searchCandidates(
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
        guard let entry = await matchTarget(target, remote: remote) else { return nil }
        let updated = await tmdbMetadataCache.applyCandidate(
            candidate,
            forFilename: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(),
            folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry)
        )
        await refreshMetadataCacheSummary()
        return updated
    }

    public func invalidateMetadataCache(for target: VFSEntry, remote: Bool) async {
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
            episodes: mergedEpisodes
        )
    }

    // MARK: - Network Media Sources (SMB / WebDAV / HTTP(HLS) / Emby / Jellyfin / Plex)

    @Published public private(set) var galleryTitles: [GalleryTitle] = []

    public func refreshGallery() async {
        let sources = networkSources
        let titles = await tmdbMetadataCache.gallery(sources: sources)
        guard sources == networkSources, !Task.isCancelled else { return }
        galleryTitles = titles
    }

    public func galleryMetadata(_ entry: VFSEntry) async -> VideoEntryDetailMetadata? {
        await tmdbMetadataCache.resolveMetadata(
            for: VideoFilenameMetadataParser.metadataFilename(for: entry),
            apiKey: currentTMDBAPIKey(), folderSeason: VideoFilenameMetadataParser.folderSeason(for: entry))
    }

    public func reloadNetworkSources() async {
        networkSources = await networkSourceStore.all()
        let keys = Set(networkSources.map(GalleryTitle.key))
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

    /// 新增或编辑网络媒体源：元数据写本地配置文件（登录态同时同步后端 `/sources`，绝不传密码/Token），
    /// 敏感凭据仅写入本机 Keychain（或 DEBUG 隔离凭据文件）。
    public func saveNetworkSource(
        _ draft: NetworkMediaSourceConfig,
        secret: NetworkSourceSecret?,
        keepExistingSecretIfEmpty: Bool = true,
        localOnly: Bool = false
    ) async {
        isSourcesBusy = true
        sourcesErrorMessage = nil
        sourcesStatusMessage = nil
        defer { isSourcesBusy = false }

        var config = draft
        let isEditing = networkSources.contains { $0.id == draft.id }

        do {
            // 登录态下同步非敏感元数据到后端 `/sources`（不传密码、Token 或认证请求头）
            if isSignedIn && !localOnly {
                let backendRoot: String
                if config.protocolKind == .smb {
                    let share = config.shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    let sub = config.rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    backendRoot = sub.isEmpty ? "/\(share)" : "/\(share)/\(sub)"
                } else {
                    backendRoot = config.rootPath.isEmpty ? "/" : config.rootPath
                }
                let payload = MediaSourcePayload(
                    name: config.name,
                    protocol: config.protocolKind.rawValue,
                    host: config.host,
                    port: config.port,
                    rootPath: backendRoot
                )
                if isEditing && config.isSyncedWithBackend {
                    _ = try? await withAuthenticatedClient { try await $0.updateSource(id: config.id, payload: payload) }
                } else if !isEditing {
                    if let created = try? await withAuthenticatedClient({ try await $0.createSource(payload) }) {
                        config = NetworkMediaSourceConfig(
                            id: created.id,
                            name: config.name,
                            protocolKind: config.protocolKind,
                            host: config.host,
                            port: config.port,
                            useHTTPS: config.useHTTPS,
                            shareName: config.shareName,
                            rootPath: config.rootPath,
                            username: config.username,
                            domain: config.domain,
                            remoteUserId: config.remoteUserId,
                            isSyncedWithBackend: true,
                            createdAt: config.createdAt
                        )
                    }
                }
            }

            try await networkSourceStore.upsert(config)
            if let secret, !secret.isEmpty {
                try networkCredentialStore.saveSecret(secret, for: config.id)
            } else if !keepExistingSecretIfEmpty {
                try networkCredentialStore.deleteSecret(for: config.id)
            }

            await reloadNetworkSources()
            if activeNetworkSource?.id == config.id {
                activeNetworkSource = config
            }
            sourcesStatusMessage = isEditing ? "已更新网络媒体源「\(config.name)」。" : "已添加网络媒体源「\(config.name)」。"
        } catch {
            sourcesErrorMessage = friendlyError(error, context: "保存网络媒体源失败")
        }
    }

    public func deleteNetworkSource(id: String) async {
        isSourcesBusy = true
        sourcesErrorMessage = nil
        defer { isSourcesBusy = false }

        if activeNetworkSource?.id == id {
            await closeRemoteBrowser()
        }
        let target = networkSources.first { $0.id == id }
        do {
            try networkCredentialStore.deleteSecret(for: id)
            try await networkSourceStore.delete(id: id)
            networkScanSummaries.removeValue(forKey: id)
            if isSignedIn, target?.isSyncedWithBackend == true {
                try? await withAuthenticatedClient { try await $0.deleteSource(id: id) }
                await refreshLibraryHome()
            }
            await reloadNetworkSources()
            sourcesStatusMessage = "已删除网络媒体源并清理本机凭据。"
        } catch {
            sourcesErrorMessage = friendlyError(error, context: "删除网络媒体源失败")
        }
    }

    /// 扫描网络媒体源（SMB / WebDAV / HTTP / Emby / Jellyfin / Plex）并入库海报墙与跨设备续播体系。
    public func scanNetworkSource(id: String) async {
        guard isSignedIn else {
            sourcesErrorMessage = "请先登录后再扫描网络媒体源入库海报墙；未登录可直接点击「连接浏览」点播。"
            return
        }
        guard var source = networkSources.first(where: { $0.id == id }) else {
            sourcesErrorMessage = "未找到该网络媒体源。"
            return
        }

        sourcesErrorMessage = nil
        libraryErrorMessage = nil
        scanningNetworkSourceIDs.insert(source.id)
        defer {
            scanningNetworkSourceIDs.remove(source.id)
        }

        do {
            // 若该网络源在离线时添加、尚未登记到后端 `/sources`，先登记非敏感元数据并迁移 Keychain 凭据到服务端 sourceId
            if !source.isSyncedWithBackend {
                let backendRoot: String
                if source.protocolKind == .smb {
                    let share = source.shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    let sub = source.rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    backendRoot = sub.isEmpty ? "/\(share)" : "/\(share)/\(sub)"
                } else {
                    backendRoot = source.rootPath.isEmpty ? "/" : source.rootPath
                }
                let created = try await withAuthenticatedClient { client in
                    try await client.createSource(
                        MediaSourcePayload(
                            name: source.name,
                            protocol: source.protocolKind.rawValue,
                            host: source.host,
                            port: source.port,
                            rootPath: backendRoot
                        )
                    )
                }
                let oldId = source.id
                let existingSecret = try? networkCredentialStore.loadSecret(for: oldId)
                let migrated = NetworkMediaSourceConfig(
                    id: created.id,
                    name: source.name,
                    protocolKind: source.protocolKind,
                    host: source.host,
                    port: source.port,
                    useHTTPS: source.useHTTPS,
                    shareName: source.shareName,
                    rootPath: source.rootPath,
                    username: source.username,
                    domain: source.domain,
                    remoteUserId: source.remoteUserId,
                    isSyncedWithBackend: true,
                    createdAt: source.createdAt
                )
                try await networkSourceStore.upsert(migrated)
                if let existingSecret, !existingSecret.isEmpty {
                    try networkCredentialStore.saveSecret(existingSecret, for: migrated.id)
                    try? networkCredentialStore.deleteSecret(for: oldId)
                }
                try? await networkSourceStore.delete(id: oldId)
                scanningNetworkSourceIDs.remove(oldId)
                scanningNetworkSourceIDs.insert(migrated.id)
                source = migrated
                await reloadNetworkSources()
            }

            let secret = try? networkCredentialStore.loadSecret(for: source.id)
            let session = NetworkSourceSession(config: source, secret: secret)
            defer { Task { await session.disconnect() } }

            let scanned = try await session.scan(maxDepth: 6)
            if source.protocolKind == .smb {
                let entries = scanned.map {
                    VFSEntry(name: ($0.relativePath as NSString).lastPathComponent,
                             relativePath: $0.relativePath, isDirectory: false, size: $0.sizeBytes ?? 0)
                }
                try? await tmdbMetadataCache.rememberGallery(source: source, files: entries)
            }

            // 将远端同目录 poster.jpg/png 离线缓存至本机 poster-cache（按路径去重，失败不阻塞扫描）
            var cachedPosters = Set<String>()
            for file in scanned {
                guard let posterRel = file.posterPath, !posterRel.isEmpty else { continue }
                guard cachedPosters.insert(posterRel).inserted else { continue }
                let cacheURL = remotePosterCacheFileURL(sourceId: source.id, posterPath: posterRel)
                if !FileManager.default.fileExists(atPath: cacheURL.path),
                   let data = await session.fetchFileData(relativePath: posterRel) {
                    try? FileManager.default.createDirectory(
                        at: cacheURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try? data.write(to: cacheURL, options: .atomic)
                }
            }

            let payloads = scanned.map {
                ScanFilePayload(
                    relativePath: $0.relativePath,
                    sizeBytes: $0.sizeBytes,
                    modifiedAt: $0.modifiedAt,
                    nfoXML: $0.nfoXML,
                    posterPath: $0.posterPath
                )
            }
            let report = try await withAuthenticatedClient { client in
                try await client.scanSourceBatched(id: source.id, files: payloads)
            }
            let summary = "入库完成：新增 \(report.added)、更新 \(report.updated)、未变 \(report.unchanged)、跳过 \(report.skipped)、警告 \(report.warnings)"
            networkScanSummaries[source.id] = summary
            sourcesStatusMessage = "「\(source.name)」\(summary)"
            libraryStatusBanner = "「\(source.name)」\(summary)"
            await refreshLibraryHome()
        } catch {
            let msg = friendlyError(error, context: "扫描网络媒体源失败")
            sourcesErrorMessage = msg
            libraryErrorMessage = msg
        }
    }

    /// 跨设备登录时，将后端已登记的网络媒体源非敏感元数据合入本机列表（密码仍仅存各设备 Keychain）。
    private func mergeSyncedNetworkSourcesFromBackend(_ backendSources: [MediaSourceDTO]) async {
        var didAdd = false
        for dto in backendSources {
            let protoStr = dto.protocol.lowercased()
            guard protoStr != "local", let kind = VFSProtocolKind(rawValue: protoStr) else { continue }
            if await networkSourceStore.source(id: dto.id) != nil { continue }

            let trimmedRoot = dto.rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let shareName: String
            let subRoot: String
            if kind == .smb {
                let parts = trimmedRoot.split(separator: "/", maxSplits: 1).map(String.init)
                shareName = parts.first ?? ""
                subRoot = parts.count > 1 ? parts[1] : ""
            } else {
                shareName = ""
                subRoot = trimmedRoot
            }
            let imported = NetworkMediaSourceConfig(
                id: dto.id,
                name: dto.name,
                protocolKind: kind,
                host: dto.host,
                port: dto.port,
                useHTTPS: dto.host.lowercased().hasPrefix("https://") || dto.port == 443 || dto.port == 8920,
                shareName: shareName,
                rootPath: subRoot,
                username: "",
                isSyncedWithBackend: true
            )
            try? await networkSourceStore.upsert(imported)
            didAdd = true
        }
        if didAdd {
            await reloadNetworkSources()
        }
    }

    /// 连接并浏览网络媒体源根目录；`ephemeralSecret` 仅用于临时内存连接（绝不落盘或写 Keychain）。
    public func openNetworkSource(
        _ source: NetworkMediaSourceConfig,
        ephemeralSecret: NetworkSourceSecret? = nil
    ) async {
        if let existing = activeNetworkSession {
            await existing.disconnect()
            activeNetworkSession = nil
        }
        activeNetworkSource = source
        remoteBrowserBreadcrumbs = [(title: source.name, path: "")]
        remoteBrowserEntries = []
        remoteBrowserErrorMessage = nil

        let secret: NetworkSourceSecret?
        do {
            secret = try ephemeralSecret ?? networkCredentialStore.loadSecret(for: source.id)
        } catch {
            activeNetworkSource = nil
            sourcesErrorMessage = friendlyError(error, context: "无法读取已存凭据，请允许访问钥匙串后再试")
            return
        }
        let session = NetworkSourceSession(config: source, secret: secret)
        activeNetworkSession = session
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
        await loadRemoteDirectory(path: path)
    }

    public func closeRemoteBrowser() async {
        if let session = activeNetworkSession {
            await session.disconnect()
            activeNetworkSession = nil
        }
        activeNetworkSource = nil
        remoteBrowserBreadcrumbs = []
        remoteBrowserEntries = []
        remoteBrowserErrorMessage = nil
    }

    private func loadRemoteDirectory(path: String) async {
        guard let session = activeNetworkSession else { return }
        isRemoteBrowserLoading = true
        remoteBrowserErrorMessage = nil
        defer {
            if activeNetworkSession === session { isRemoteBrowserLoading = false }
        }

        do {
            let entries = try await session.listDirectory(at: path)
            guard activeNetworkSession === session else { return }
            remoteBrowserEntries = entries
            if let source = activeNetworkSource { try? await tmdbMetadataCache.rememberGallery(source: source, files: entries, replacingDirectory: path) }
        } catch {
            guard activeNetworkSession === session, !(error is CancellationError) else { return }
            remoteBrowserEntries = []
            remoteBrowserErrorMessage = friendlyError(error, context: "连接或读取远端目录失败")
        }
    }

    /// 构造本地文件直连播放请求，并自动扫描同级文件夹下的外挂字幕。
    public func prepareLocalPlaybackRequest(for entry: VFSEntry) -> PlaybackLaunchRequest? {
        guard let fileURL = try? localVFS.resolveURL(for: entry.relativePath) else { return nil }
        let matchedSubs = VideoFilenameMetadataParser.findSubtitleEntries(for: entry, in: browserEntries)
        let subURLs = matchedSubs.compactMap { try? localVFS.resolveURL(for: $0.relativePath) }
        guard !subURLs.isEmpty else {
            return PlaybackLaunchRequest(url: fileURL)
        }
        let playbackSessionId = UUID().uuidString
        activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
            headers: nil,
            externalSubtitles: subURLs,
            onRelease: {}
        )
        return PlaybackLaunchRequest(
            url: fileURL,
            title: entry.name,
            playbackSessionId: playbackSessionId
        )
    }

    /// 构造网络媒体源点播请求，自动扫描并预取同级文件夹下的外挂字幕，在关窗时统一释放代理/连接与临时字幕。
    public func prepareRemotePlaybackRequest(for entry: VFSEntry) async -> PlaybackLaunchRequest? {
        guard let session = activeNetworkSession else {
            remoteBrowserErrorMessage = "当前未连接到网络媒体源。"
            return nil
        }
        return await prepareRemotePlaybackRequest(for: entry, session: session, siblings: remoteBrowserEntries)
    }

    public func prepareGalleryPlayback(_ entry: VFSEntry, sourceKey: String) async -> PlaybackLaunchRequest? {
        guard let source = networkSources.first(where: { GalleryTitle.key($0) == sourceKey }),
              source.protocolKind == .smb else { return nil }
        let secret = try? networkCredentialStore.loadSecret(for: source.id)
        let session = NetworkSourceSession(config: source, secret: secret)
        let parent = (entry.relativePath as NSString).deletingLastPathComponent
        guard let siblings = try? await session.listDirectory(at: parent),
              let current = siblings.first(where: { !$0.isDirectory && $0.relativePath == entry.relativePath }) else {
            await session.disconnect()
            return nil
        }
        let request = await prepareRemotePlaybackRequest(for: current, session: session, siblings: siblings)
        await session.disconnect()
        return request
    }

    private func prepareRemotePlaybackRequest(for entry: VFSEntry, session: NetworkSourceSession,
                                              siblings: [VFSEntry]) async -> PlaybackLaunchRequest? {
        remoteBrowserErrorMessage = nil
        do {
            let target = try await session.preparePlaybackTarget(for: entry)
            let playbackSessionId = UUID().uuidString

            // 扫描同级文件夹下的外挂字幕并缓存至本机会话临时目录（只选一条、 <= 10 MiB）
            let subtitleEntries = Array(
                VideoFilenameMetadataParser.findSubtitleEntries(for: entry, in: siblings).prefix(1)
            )
            var stagedSubtitleURLs: [URL] = []
            var tempSubDir: URL?
            if !subtitleEntries.isEmpty {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("orbiray-remote-subs", isDirectory: true)
                    .appendingPathComponent(playbackSessionId, isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                tempSubDir = dir
                for subEntry in subtitleEntries {
                    if let data = await session.fetchFileData(relativePath: subEntry.relativePath, maxBytes: 10 * 1024 * 1024) {
                        let safeName = subEntry.name.replacingOccurrences(of: "/", with: "_")
                        let localSubURL = dir.appendingPathComponent(safeName)
                        if (try? data.write(to: localSubURL, options: .atomic)) != nil {
                            stagedSubtitleURLs.append(localSubURL)
                        }
                    }
                }
            }
            let cleanupTempDir = tempSubDir

            switch target {
            case .directURL(let url, let headers, let title, let hintsExt, let onRelease):
                activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
                    headers: headers.isEmpty ? nil : headers,
                    externalSubtitles: stagedSubtitleURLs,
                    onRelease: {
                        await onRelease?()
                        if let cleanupTempDir {
                            try? FileManager.default.removeItem(at: cleanupTempDir)
                        }
                    }
                )
                return PlaybackLaunchRequest(
                    url: url,
                    title: title,
                    playbackSessionId: playbackSessionId,
                    hintsExtension: hintsExt
                )

            case .proxiedFile(let handle, let filename, let title, let hintsExt, let onRelease):
                let registration = try await loopbackProxy.register(handle: handle, filename: filename)
                let proxy = loopbackProxy
                activePlaybackSessions[playbackSessionId] = ActivePlaybackSessionEntry(
                    headers: nil,
                    externalSubtitles: stagedSubtitleURLs,
                    onRelease: {
                        await proxy.unregister(token: registration.token)
                        await onRelease()
                        if let cleanupTempDir {
                            try? FileManager.default.removeItem(at: cleanupTempDir)
                        }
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
            remoteBrowserErrorMessage = friendlyError(error, context: "准备远端播放流失败")
            return nil
        }
    }

    public func playbackHeaders(for sessionId: String) -> [String: String]? {
        activePlaybackSessions[sessionId]?.headers
    }

    public func playbackExternalSubtitles(for sessionId: String) -> [URL] {
        activePlaybackSessions[sessionId]?.externalSubtitles ?? []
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
        await saveNetworkSource(saved, secret: ephemeralSecret, localOnly: true)
        if sourcesErrorMessage == nil, activeNetworkSource?.id == ephemeralConfig.id {
            activeNetworkSource = saved
        }
    }
    #endif

    // MARK: - Preferences & Errors

    private func savePreferences() {
        // DEBUG 环境覆盖基址时不把临时测试端口写回持久化配置
        let persistedURL = runtimeEnvironment.isAPIBaseOverriddenByEnv
            ? AppRuntimeEnvironment.defaultAPIBaseURLString
            : serverBaseURLString
        let prefs = PersistedAppPreferences(
            serverBaseURL: persistedURL,
            preferNativeDolbyMode: preferNativeDolbyMode
        )
        if let data = try? JSONEncoder().encode(prefs) {
            try? FileManager.default.createDirectory(
                at: preferencesFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: preferencesFileURL, options: .atomic)
        }
    }

    private func friendlyError(_ error: Error, context: String) -> String {
        if let apiErr = error as? APIClientError {
            switch apiErr {
            case .unauthorized:
                return "\(context)：账号凭据无效或已过期，请检查用户名/密码或重新登录。"
            case .conflict:
                return "\(context)：数据冲突（用户名已存在或版本已更新）。"
            case .transportError:
                return "\(context)：无法连接服务端（\(serverBaseURLString)），请确认后端已启动。离线本地播放不受影响。"
            case .httpError(let code, let body):
                return "\(context)（HTTP \(code)）：\(body)"
            default:
                return "\(context)：\(apiErr.localizedDescription)"
            }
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
