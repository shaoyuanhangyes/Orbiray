import Foundation

/// 时间点书签（支持按影片键持久化、添加、重命名、删除与在进度条打点跳转）。
public struct PlaybackBookmark: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var mediaKey: String
    public var timestamp: Double
    public var label: String
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        mediaKey: String,
        timestamp: Double,
        label: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.mediaKey = mediaKey
        self.timestamp = max(0, timestamp.isFinite ? timestamp : 0)
        self.label = label
        self.createdAt = createdAt
    }
}

@MainActor
public final class PlaybackBookmarkStore: ObservableObject {
    public static let shared = PlaybackBookmarkStore()

    @Published public private(set) var allBookmarks: [PlaybackBookmark] {
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private static let storageKey = "Orbiray.timeBookmarks.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([PlaybackBookmark].self, from: data) {
            self.allBookmarks = decoded
        } else {
            self.allBookmarks = []
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(allBookmarks) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    public func bookmarks(for mediaKey: String) -> [PlaybackBookmark] {
        allBookmarks
            .filter { $0.mediaKey == mediaKey }
            .sorted { $0.timestamp < $1.timestamp }
    }

    @discardableResult
    public func add(mediaKey: String, timestamp: Double, label: String? = nil) -> PlaybackBookmark {
        let clamped = timestamp.isFinite ? min(max(0, timestamp), Double(Int.max / 2)) : 0
        let total = Int(clamped)
        let formatted = total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
        let resolvedLabel = (label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? label!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "\(uiText("书签", "Bookmark")) \(formatted)"
        let item = PlaybackBookmark(mediaKey: mediaKey, timestamp: clamped, label: resolvedLabel)
        allBookmarks.append(item)
        return item
    }

    public func rename(id: String, to newLabel: String) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = allBookmarks.firstIndex(where: { $0.id == id }) else { return }
        allBookmarks[idx].label = trimmed
    }

    public func remove(id: String) {
        allBookmarks.removeAll { $0.id == id }
    }

    public func clear(for mediaKey: String) {
        allBookmarks.removeAll { $0.mediaKey == mediaKey }
    }
}

/// 最近播放历史记录（用于 macOS 「文件 → 最近打开」菜单与快速回放）。
public struct PlaybackHistoryItem: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var urlString: String
    public var title: String
    public var lastPlayedAt: Date
    public var lastPosition: Double
    public var duration: Double
    public var isRemoteURL: Bool

    public var url: URL? { URL(string: urlString) }

    public init(
        id: String = UUID().uuidString,
        url: URL,
        title: String,
        lastPlayedAt: Date = Date(),
        lastPosition: Double = 0,
        duration: Double = 0
    ) {
        self.id = id
        self.urlString = url.absoluteString
        self.title = title
        self.lastPlayedAt = lastPlayedAt
        self.lastPosition = max(0, lastPosition.isFinite ? lastPosition : 0)
        self.duration = max(0, duration.isFinite ? duration : 0)
        self.isRemoteURL = !url.isFileURL
    }
}

@MainActor
public final class PlaybackHistoryStore: ObservableObject {
    public static let shared = PlaybackHistoryStore()

    @Published public private(set) var items: [PlaybackHistoryItem] {
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private let maxItems: Int
    private static let storageKey = "Orbiray.recentHistory.v1"

    public init(defaults: UserDefaults = .standard, maxItems: Int = 50) {
        self.defaults = defaults
        self.maxItems = max(1, maxItems)
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([PlaybackHistoryItem].self, from: data) {
            self.items = decoded
        } else {
            self.items = []
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    public func record(url: URL, title: String, position: Double = 0, duration: Double = 0) {
        // 跳过本地临时 loopback 代理流（含 IPv6 ::1）及内嵌明文账号密码的 URL，防止凭据泄漏或记录重启失效条目。
        if let host = url.host?.lowercased(),
           host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]" {
            return
        }
        if url.user != nil || url.password != nil {
            return
        }
        let key = url.absoluteString
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName: String = {
            let last = url.lastPathComponent
            return (last.isEmpty || last == "/") ? (url.host ?? url.absoluteString) : last
        }()
        let cleanTitle = trimmedTitle.isEmpty ? fallbackName : trimmedTitle
        let safePos = position.isFinite ? max(0, position) : 0
        let safeDur = duration.isFinite ? max(0, duration) : 0
        items.removeAll { $0.urlString == key }
        items.insert(
            PlaybackHistoryItem(url: url, title: cleanTitle, lastPlayedAt: Date(), lastPosition: safePos, duration: safeDur),
            at: 0
        )
        if items.count > maxItems {
            items = Array(items.prefix(maxItems))
        }
    }

    public func remove(id: String) {
        items.removeAll { $0.id == id }
    }

    public func clearAll() {
        items.removeAll()
    }
}
