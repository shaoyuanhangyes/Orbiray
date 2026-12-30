import CorePlayer
import Foundation
import SharedUI
import SwiftUI

#if canImport(CoreSpotlight) && (os(iOS) || os(macOS))
@preconcurrency import CoreSpotlight
import UniformTypeIdentifiers
#endif

#if os(iOS) && canImport(BackgroundTasks)
import BackgroundTasks
#endif

#if canImport(AppIntents)
import AppIntents
#endif

#if canImport(GroupActivities)
import AVFoundation
import Combine
import GroupActivities
#endif

#if canImport(WidgetKit) && !os(tvOS)
import WidgetKit
#endif

#if os(tvOS) && canImport(TVServices)
import TVServices
#endif

// MARK: - Ecosystem Notification Bridges

public extension Notification.Name {
    static let orbirayEcosystemResumeWatching = Notification.Name("Orbiray.ecosystem.resumeWatching")
    static let orbirayEcosystemOpenSearch = Notification.Name("Orbiray.ecosystem.openSearch")
    static let orbirayEcosystemRefreshLibrary = Notification.Name("Orbiray.ecosystem.refreshLibrary")
    static let orbirayEcosystemOpenTitle = Notification.Name("Orbiray.ecosystem.openTitle")
}

// MARK: - Shared Snapshot Bridge (WidgetKit & tvOS Top Shelf)

public struct OrbiraySharedMediaItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String
    public var progress: Double
    public var isSeries: Bool
    public var season: Int?
    public var deepLinkURL: String
    public var posterFilePath: String?

    public init(
        id: String,
        title: String,
        subtitle: String,
        progress: Double,
        isSeries: Bool,
        season: Int?,
        deepLinkURL: String,
        posterFilePath: String?
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.progress = progress
        self.isSeries = isSeries
        self.season = season
        self.deepLinkURL = deepLinkURL
        self.posterFilePath = posterFilePath
    }
}

public struct OrbiraySharedLibrarySnapshot: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var continueWatching: [OrbiraySharedMediaItem]
    public var recentlyAdded: [OrbiraySharedMediaItem]

    public init(
        updatedAt: Date = Date(),
        continueWatching: [OrbiraySharedMediaItem] = [],
        recentlyAdded: [OrbiraySharedMediaItem] = []
    ) {
        self.updatedAt = updatedAt
        self.continueWatching = continueWatching
        self.recentlyAdded = recentlyAdded
    }
}

/// 跨进程共享快照桥接：
/// - 付费开发者签名并配置 App Group (`group.com.orbiray.player.shared`) 时自动写入 App Group 共享容器，供 WidgetKit 与 tvOS Top Shelf 读取；
/// - 个人证书本地安装时优雅回落至应用沙盒内 `Application Support/Orbiray/SharedSnapshot/snapshot.json`，不影响签名与安装。
@MainActor
public final class OrbiraySharedSnapshotStore {
    public static let shared = OrbiraySharedSnapshotStore()
    public static let appGroupIdentifier = "group.com.orbiray.player.shared"

    private var lastWrittenDigest: Int?

    private init() {}

    public static func snapshotFileURL() -> URL {
        let fm = FileManager.default
        if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return groupURL.appendingPathComponent("orbiray-shared-snapshot.json")
        }
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        return base
            .appendingPathComponent("Orbiray", isDirectory: true)
            .appendingPathComponent("SharedSnapshot", isDirectory: true)
            .appendingPathComponent("orbiray-shared-snapshot.json")
    }

    public func updateSnapshot(
        titles: [GalleryTitle],
        watching: [String: Double],
        watchingUpdatedAt: [String: Date],
        watchingCaptions: [String: String],
        watchingSeasons: [String: Int]
    ) {
        let continueItems: [OrbiraySharedMediaItem] = titles
            .filter { watching[$0.id] != nil }
            .sorted { a, b in
                let da = watchingUpdatedAt[a.id] ?? .distantPast
                let db = watchingUpdatedAt[b.id] ?? .distantPast
                if da != db { return da > db }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
            .prefix(12)
            .map { title in
                let season = watchingSeasons[title.id]
                let encodedID = title.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? title.id
                let query = season.map { "?season=\($0)" } ?? ""
                return OrbiraySharedMediaItem(
                    id: title.id,
                    title: title.title,
                    subtitle: watchingCaptions[title.id] ?? (title.year ?? ""),
                    progress: min(max(watching[title.id] ?? 0, 0), 1),
                    isSeries: title.isSeries,
                    season: season,
                    deepLinkURL: "orbiray://title/\(encodedID)\(query)",
                    posterFilePath: title.backdrop?.path ?? title.poster?.path
                )
            }

        let recentItems: [OrbiraySharedMediaItem] = titles
            .sorted { (a: GalleryTitle, b: GalleryTitle) in a.added > b.added }
            .prefix(16)
            .map { title in
                let encodedID = title.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? title.id
                return OrbiraySharedMediaItem(
                    id: title.id,
                    title: title.title,
                    subtitle: title.year ?? title.genres.first ?? "",
                    progress: min(max(watching[title.id] ?? 0, 0), 1),
                    isSeries: title.isSeries,
                    season: title.seasonNumbers.first,
                    deepLinkURL: "orbiray://title/\(encodedID)",
                    posterFilePath: title.poster?.path
                )
            }

        var hasher = Hasher()
        for item in continueItems {
            hasher.combine(item.id)
            hasher.combine(item.title)
            hasher.combine(item.subtitle)
            hasher.combine(Int((item.progress * 100).rounded()))
        }
        hasher.combine("|")
        for item in recentItems {
            hasher.combine(item.id)
            hasher.combine(item.title)
        }
        let digest = hasher.finalize()
        guard digest != lastWrittenDigest else { return }
        lastWrittenDigest = digest

        let snapshot = OrbiraySharedLibrarySnapshot(
            updatedAt: Date(),
            continueWatching: continueItems,
            recentlyAdded: recentItems
        )
        let targetURL = Self.snapshotFileURL()
        Task.detached(priority: .utility) {
            do {
                let dir = targetURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: targetURL, options: .atomic)
            } catch {
                // Non-fatal snapshot persistence failure
            }
            await MainActor.run {
                #if canImport(WidgetKit) && !os(tvOS)
                WidgetCenter.shared.reloadAllTimelines()
                #endif
                #if os(tvOS) && canImport(TVServices)
                TVTopShelfContentProvider.topShelfContentDidChange()
                #endif
            }
        }
    }

    public static func loadSnapshot() -> OrbiraySharedLibrarySnapshot? {
        let url = snapshotFileURL()
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(OrbiraySharedLibrarySnapshot.self, from: data)
    }
}

// MARK: - CoreSpotlight Library Indexer

@MainActor
public final class OrbiraySpotlightIndexer {
    public static let shared = OrbiraySpotlightIndexer()
    public static let domainIdentifier = "dev.orbiray.library"
    public static let itemPrefix = "orbiray.title:"

    private var lastIndexedDigest: Int?

    private init() {}

    public func indexTitles(_ titles: [GalleryTitle]) {
        #if canImport(CoreSpotlight) && (os(iOS) || os(macOS))
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let limited = Array(titles.prefix(500))
        var hasher = Hasher()
        for t in limited {
            hasher.combine(t.id)
            hasher.combine(t.title)
            hasher.combine(t.year ?? "")
            hasher.combine(t.poster?.path ?? "")
        }
        let digest = hasher.finalize()
        guard digest != lastIndexedDigest else { return }
        lastIndexedDigest = digest

        let items: [CSSearchableItem] = limited.map { title in
            let attrs = CSSearchableItemAttributeSet(contentType: .movie)
            attrs.title = title.title
            attrs.displayName = title.title
            let descParts: [String] = [
                title.year,
                title.contentRating,
                title.genres.isEmpty ? nil : title.genres.joined(separator: " / "),
                title.collectionName
            ].compactMap { $0 }.filter { !$0.isEmpty }
            attrs.contentDescription = descParts.joined(separator: " · ")
            var keywords = title.genres + title.castNames
            if let year = title.year { keywords.append(year) }
            if let orig = title.originalTitle { keywords.append(orig) }
            if let col = title.collectionName { keywords.append(col) }
            attrs.keywords = keywords
            if let poster = title.poster, FileManager.default.fileExists(atPath: poster.path) {
                attrs.thumbnailURL = poster
            }
            let item = CSSearchableItem(
                uniqueIdentifier: Self.itemPrefix + title.id,
                domainIdentifier: Self.domainIdentifier,
                attributeSet: attrs
            )
            item.expirationDate = Date().addingTimeInterval(30 * 24 * 3600)
            return item
        }

        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier]) { _ in
            guard !items.isEmpty else { return }
            index.indexSearchableItems(items, completionHandler: nil)
        }
        #endif
    }

    public static func titleID(from userActivity: NSUserActivity) -> String? {
        #if canImport(CoreSpotlight) && (os(iOS) || os(macOS))
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              identifier.hasPrefix(itemPrefix) else {
            return nil
        }
        return String(identifier.dropFirst(itemPrefix.count))
        #else
        return nil
        #endif
    }
}

// MARK: - iOS Background Refresh (BGTaskScheduler)

#if os(iOS) && canImport(BackgroundTasks)
@MainActor
public final class OrbirayBackgroundRefreshManager {
    public static let shared = OrbirayBackgroundRefreshManager()
    public static let taskIdentifier = "com.orbiray.player.libraryRefresh"

    private var didRegister = false
    private var refreshAction: (@MainActor () async -> Void)?

    private init() {}

    public func registerIfNeeded() {
        guard !didRegister else { return }
        didRegister = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self?.handleAppRefresh(refreshTask)
            }
        }
    }

    public func setRefreshHandler(_ handler: @escaping @MainActor () async -> Void) {
        refreshAction = handler
    }

    public func scheduleNextRefresh(minimumDelaySeconds: TimeInterval = 30 * 60) {
        registerIfNeeded()
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: max(60, minimumDelaySeconds))
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handleAppRefresh(_ task: BGAppRefreshTask) {
        scheduleNextRefresh()
        let work = Task { @MainActor [weak self] in
            if let handler = self?.refreshAction {
                await handler()
            }
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = {
            work.cancel()
        }
    }
}
#endif

// MARK: - Siri & Shortcuts (AppIntents)

#if canImport(AppIntents)
@available(iOS 16.0, macOS 13.0, tvOS 16.0, *)
public struct ResumeWatchingIntent: AppIntent {
    public static var title: LocalizedStringResource = "继续观看影片"
    public static var description = IntentDescription("打开 Orbiray 并从上次观看进度继续播放")
    public static var openAppWhenRun: Bool = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .orbirayEcosystemResumeWatching, object: nil)
        return .result()
    }
}

@available(iOS 16.0, macOS 13.0, tvOS 16.0, *)
public struct SearchOrbirayLibraryIntent: AppIntent {
    public static var title: LocalizedStringResource = "搜索 Orbiray 媒体库"
    public static var description = IntentDescription("按片名、演员或关键词搜索 Orbiray 片库")
    public static var openAppWhenRun: Bool = true

    @Parameter(title: "关键词")
    public var query: String

    public init() {}
    public init(query: String) { self.query = query }

    @MainActor
    public func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .orbirayEcosystemOpenSearch, object: query)
        return .result()
    }
}

@available(iOS 16.0, macOS 13.0, tvOS 16.0, *)
public struct RefreshOrbirayLibraryIntent: AppIntent {
    public static var title: LocalizedStringResource = "刷新 Orbiray 媒体库"
    public static var description = IntentDescription("扫描已添加的媒体源并更新最新影片海报墙")
    public static var openAppWhenRun: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .orbirayEcosystemRefreshLibrary, object: nil)
        return .result()
    }
}

@available(iOS 16.0, macOS 13.0, tvOS 16.0, *)
public struct OrbirayAppShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumeWatchingIntent(),
            phrases: [
                "用 \(.applicationName) 继续观看",
                "Resume watching in \(.applicationName)"
            ],
            shortTitle: "继续观看",
            systemImageName: "play.circle.fill"
        )
        AppShortcut(
            intent: SearchOrbirayLibraryIntent(),
            phrases: [
                "在 \(.applicationName) 中搜索影片",
                "Search movies in \(.applicationName)"
            ],
            shortTitle: "搜索片库",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: RefreshOrbirayLibraryIntent(),
            phrases: [
                "刷新 \(.applicationName) 媒体库",
                "Refresh \(.applicationName) library"
            ],
            shortTitle: "刷新媒体库",
            systemImageName: "arrow.clockwise"
        )
    }
}
#endif

// MARK: - SharePlay (GroupActivities)

#if canImport(GroupActivities)
public struct OrbirayWatchTogetherActivity: GroupActivity, Sendable {
    public static let activityIdentifier = "com.orbiray.player.watchTogether"

    public let mediaTitle: String
    public let itemID: String?
    public let deepLinkURLString: String?

    public init(mediaTitle: String, itemID: String? = nil, deepLinkURLString: String? = nil) {
        self.mediaTitle = mediaTitle
        self.itemID = itemID
        self.deepLinkURLString = deepLinkURLString
    }

    public var metadata: GroupActivityMetadata {
        var meta = GroupActivityMetadata()
        meta.type = .watchTogether
        meta.title = mediaTitle.isEmpty ? "Orbiray SharePlay" : mediaTitle
        if let raw = deepLinkURLString, let url = URL(string: raw) {
            meta.fallbackURL = url
        }
        return meta
    }
}

private struct OrbiraySharePlayMessage: Codable, Sendable {
    enum Action: String, Codable, Sendable {
        case play
        case pause
        case seek
        case rate
    }
    let senderID: String
    let action: Action
    let position: Double
    let rate: Float
}

/// SharePlay 一起看管理器（iOS / macOS / tvOS）：
/// - AVPlayer 后端直接桥接 `AVPlaybackCoordinator.coordinateWithSession(session)`；
/// - MPV 后端通过 `GroupSessionMessenger` 双向同步播放 / 暂停 / 进度 / 倍速，并内置回环抑制避免死循环。
@MainActor
public final class OrbiraySharePlayManager: ObservableObject {
    public static let shared = OrbiraySharePlayManager()

    @Published public private(set) var isSessionActive: Bool = false
    @Published public private(set) var participantCount: Int = 0
    @Published public private(set) var activeMediaTitle: String?

    private let localSenderID = UUID().uuidString
    private var sessionTask: Task<Void, Never>?
    private var messageTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var activeSession: GroupSession<OrbirayWatchTogetherActivity>?
    private var messenger: GroupSessionMessenger?
    private weak var attachedController: PlayerSessionController?
    private var isApplyingRemoteCommand = false

    private init() {
        startListeningForSessions()
    }

    private func startListeningForSessions() {
        guard sessionTask == nil else { return }
        sessionTask = Task { [weak self] in
            for await session in OrbirayWatchTogetherActivity.sessions() {
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    self?.configureSession(session)
                }
            }
        }
    }

    public func attach(controller: PlayerSessionController) {
        attachedController = controller
        if let session = activeSession {
            controller.avBackend.avPlayer.playbackCoordinator.coordinateWithSession(session)
        }
    }

    public func detach(controller: PlayerSessionController) {
        if attachedController === controller {
            attachedController = nil
        }
    }

    /// 发起 SharePlay 一起看活动，并返回给 HUD OSD 的简短中文/英文状态文案。
    public func startWatchTogether(title: String, itemID: String? = nil, deepLinkURL: String? = nil) async -> String {
        if isSessionActive {
            leaveSession()
            return uiText("已退出 SharePlay 一起看", "Left SharePlay session")
        }
        let activity = OrbirayWatchTogetherActivity(
            mediaTitle: title,
            itemID: itemID,
            deepLinkURLString: deepLinkURL
        )
        let result = await activity.prepareForActivation()
        switch result {
        case .activationPreferred:
            do {
                _ = try await activity.activate()
                return uiText("已发起 SharePlay 一起看", "SharePlay started")
            } catch {
                return uiText("SharePlay 发起失败：\(error.localizedDescription)", "SharePlay failed: \(error.localizedDescription)")
            }
        case .activationDisabled:
            return uiText("请先加入 FaceTime 通话再启用 SharePlay", "Join a FaceTime call first to start SharePlay")
        case .cancelled:
            return uiText("已取消 SharePlay", "SharePlay cancelled")
        @unknown default:
            return uiText("SharePlay 暂不可用", "SharePlay unavailable")
        }
    }

    public func leaveSession() {
        activeSession?.leave()
        teardownActiveSession()
    }

    public func broadcastStateIfNeeded(isPlaying: Bool, position: Double, rate: Float) {
        guard isSessionActive, !isApplyingRemoteCommand, let messenger else { return }
        let msg = OrbiraySharePlayMessage(
            senderID: localSenderID,
            action: isPlaying ? .play : .pause,
            position: position,
            rate: rate
        )
        Task {
            try? await messenger.send(msg)
        }
    }

    public func broadcastSeekIfNeeded(position: Double, rate: Float) {
        guard isSessionActive, !isApplyingRemoteCommand, let messenger else { return }
        let msg = OrbiraySharePlayMessage(
            senderID: localSenderID,
            action: .seek,
            position: position,
            rate: rate
        )
        Task {
            try? await messenger.send(msg)
        }
    }

    private func configureSession(_ session: GroupSession<OrbirayWatchTogetherActivity>) {
        teardownActiveSession()
        activeSession = session
        activeMediaTitle = session.activity.mediaTitle
        let messenger = GroupSessionMessenger(session: session)
        self.messenger = messenger

        session.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .joined:
                    self.isSessionActive = true
                case .invalidated:
                    self.teardownActiveSession()
                default:
                    break
                }
            }
            .store(in: &cancellables)

        session.$activeParticipants
            .receive(on: RunLoop.main)
            .sink { [weak self] participants in
                self?.participantCount = participants.count
            }
            .store(in: &cancellables)

        if let controller = attachedController {
            controller.avBackend.avPlayer.playbackCoordinator.coordinateWithSession(session)
        }

        messageTask = Task { [weak self] in
            for await (message, _) in messenger.messages(of: OrbiraySharePlayMessage.self) {
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    self?.applyRemoteMessage(message)
                }
            }
        }

        session.join()
    }

    private func applyRemoteMessage(_ message: OrbiraySharePlayMessage) {
        guard message.senderID != localSenderID, let controller = attachedController else { return }
        // AVPlayer 已由 AVPlaybackCoordinator 接管，MPV 后端走 GroupSessionMessenger 精确同步。
        guard controller.activeBackendType == .mpv else { return }
        isApplyingRemoteCommand = true
        defer { isApplyingRemoteCommand = false }

        if abs(controller.currentTime - message.position) > 1.2 {
            controller.seek(to: message.position, exact: true)
        }
        if abs(controller.playbackRate - message.rate) > 0.05 {
            controller.setRate(message.rate)
        }
        switch message.action {
        case .play:
            if !controller.state.isPlaying { controller.play() }
        case .pause:
            if controller.state.isPlaying { controller.pause() }
        case .seek:
            controller.seek(to: message.position, exact: true)
        case .rate:
            controller.setRate(message.rate)
        }
    }

    private func teardownActiveSession() {
        messageTask?.cancel()
        messageTask = nil
        cancellables.removeAll()
        activeSession = nil
        messenger = nil
        isSessionActive = false
        participantCount = 0
        activeMediaTitle = nil
    }
}
#endif
