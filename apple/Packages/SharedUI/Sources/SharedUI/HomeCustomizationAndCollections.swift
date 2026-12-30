import CorePlayer
import Foundation
import SwiftUI

// MARK: - Home Screen Layout Customization, Custom Collections, Library Playlists & Smart Filters

public enum HomeSectionKind: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case continueWatching
    case libraryShortcuts
    case pinnedShortcuts
    case customPlaylists
    case watchlist
    case favorites
    case recentlyAdded
    case featured
    case collections
    case genres
    case movies
    case shows
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .continueWatching: return uiText("继续观看", "Continue Watching")
        case .libraryShortcuts: return uiText("媒体库入口", "Library Categories")
        case .pinnedShortcuts: return uiText("已固定筛选与目录", "Pinned Filters & Folders")
        case .customPlaylists: return uiText("自定义片单", "Custom Playlists")
        case .watchlist: return uiText("待看清单", "Watchlist")
        case .favorites: return uiText("我的收藏", "Favorites")
        case .recentlyAdded: return uiText("最近添加", "Recently Added")
        case .featured: return uiText("今日推荐与精选", "Featured & Picks")
        case .collections: return uiText("合集（TMDB + 自建）", "Collections")
        case .genres: return uiText("影视类型", "Genres")
        case .movies: return uiText("电影", "Movies")
        case .shows: return uiText("电视剧", "TV Shows")
        case .other: return uiText("其他 / 未匹配", "Other / Unmatched")
        }
    }

    public var systemImage: String {
        switch self {
        case .continueWatching: return "play.circle.fill"
        case .libraryShortcuts: return "rectangle.stack.fill"
        case .pinnedShortcuts: return "pin.fill"
        case .customPlaylists: return "list.bullet.rectangle.portrait"
        case .watchlist: return "bookmark.fill"
        case .favorites: return "star.fill"
        case .recentlyAdded: return "clock.fill"
        case .featured: return "sparkles"
        case .collections: return "square.stack.3d.up.fill"
        case .genres: return "theatermasks.fill"
        case .movies: return "movieclapper.fill"
        case .shows: return "tv.fill"
        case .other: return "questionmark.folder.fill"
        }
    }
}

public enum ContinueWatchingStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case wide
    case poster
    case compact

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .wide: return uiText("横幅大图（剧照）", "Wide Fanart")
        case .poster: return uiText("竖版海报", "Vertical Posters")
        case .compact: return uiText("紧凑卡片", "Compact Cards")
        }
    }
}

public enum ContinueWatchingScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case watchingOnly
    case watchingAndRecent
    case off

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .watchingOnly: return uiText("仅在看影片", "Watching Only")
        case .watchingAndRecent: return uiText("在看 + 最近添加", "Watching & Recently Added")
        case .off: return uiText("隐藏继续观看", "Off")
        }
    }
}

public enum SmartFilterMediaKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case all, movies, shows
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .all: return uiText("全部", "All")
        case .movies: return uiText("电影", "Movies")
        case .shows: return uiText("电视剧", "TV Shows")
        }
    }
}

public enum SmartFilterWatchStatus: String, CaseIterable, Identifiable, Codable, Sendable {
    case all, unwatched, watched, watching
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .all: return uiText("不限状态", "Any Status")
        case .unwatched: return uiText("未观看", "Unwatched")
        case .watched: return uiText("已看完", "Watched")
        case .watching: return uiText("观看中", "In Progress")
        }
    }
}

/// 媒体库多维智能筛选规则（支持年代、分级、真实分辨率、HDR、全景声/环绕声、最低评分，并可固定到首页）。
public struct LibrarySmartFilter: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var mediaKind: SmartFilterMediaKind
    public var watchStatus: SmartFilterWatchStatus
    public var decade: String?          // e.g. "2020s", "2010s", "2000s", "1990s"
    public var resolutionTag: String?   // e.g. "4K", "1080P", "720P"
    public var hdrOnly: Bool
    public var atmosOrSurroundOnly: Bool
    public var contentRating: String?   // e.g. "G", "PG", "PG-13", "R", "TV-14", "TV-MA"
    public var minRating: Double?       // e.g. 8.0

    public init(
        id: String = UUID().uuidString,
        name: String,
        mediaKind: SmartFilterMediaKind = .all,
        watchStatus: SmartFilterWatchStatus = .all,
        decade: String? = nil,
        resolutionTag: String? = nil,
        hdrOnly: Bool = false,
        atmosOrSurroundOnly: Bool = false,
        contentRating: String? = nil,
        minRating: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.mediaKind = mediaKind
        self.watchStatus = watchStatus
        self.decade = decade
        self.resolutionTag = resolutionTag
        self.hdrOnly = hdrOnly
        self.atmosOrSurroundOnly = atmosOrSurroundOnly
        self.contentRating = contentRating
        self.minRating = minRating
    }

    public var isEmptyCriteria: Bool {
        mediaKind == .all
            && watchStatus == .all
            && (decade?.isEmpty ?? true)
            && (resolutionTag?.isEmpty ?? true)
            && !hdrOnly
            && !atmosOrSurroundOnly
            && (contentRating?.isEmpty ?? true)
            && (minRating ?? 0) <= 0
    }

    public func matches(
        _ item: GalleryDisplayItem,
        watching: [String: Double],
        unwatchedCounts: [String: Int],
        watchedTitleIDs: Set<String>,
        watchedCardIDs: Set<String>
    ) -> Bool {
        switch mediaKind {
        case .all: break
        case .movies: if item.isSeries { return false }
        case .shows: if !item.isSeries { return false }
        }

        let isWatched: Bool = {
            if item.isSeries {
                if let count = unwatchedCounts[item.id] { return count == 0 }
                return watchedCardIDs.contains(item.id)
            }
            return watchedCardIDs.contains(item.id) || watchedTitleIDs.contains(item.title.id)
        }()
        let isWatching = (watching[item.id] != nil) || (watching[item.title.id] != nil)

        switch watchStatus {
        case .all: break
        case .unwatched: if isWatched { return false }
        case .watched: if !isWatched { return false }
        case .watching: if !isWatching { return false }
        }

        if let decade, !decade.isEmpty {
            if decade == "earlier" {
                guard let y = item.title.numericYear, y < 1990 else { return false }
            } else if item.title.releaseDecade != decade {
                return false
            }
        }

        if let res = resolutionTag, !res.isEmpty {
            let normalized = res.uppercased()
            let tags = item.title.detectedResolutionTags
            if normalized == "4K" {
                if !tags.contains("4K") && !tags.contains("8K") { return false }
            } else if !tags.contains(normalized) {
                return false
            }
        }

        if hdrOnly && item.title.detectedHDRTags.isEmpty {
            return false
        }

        if atmosOrSurroundOnly && item.title.detectedAudioTags.isEmpty {
            return false
        }

        if let cert = contentRating, !cert.isEmpty {
            guard let actual = item.title.contentRating?.trimmingCharacters(in: .whitespacesAndNewlines),
                  actual.caseInsensitiveCompare(cert) == .orderedSame else {
                return false
            }
        }

        if let minRating, minRating > 0 {
            guard let actual = item.title.rating, actual >= minRating else { return false }
        }

        return true
    }
}

/// 固定到主屏幕的快捷栏目（支持固定智能筛选、自定义片单或本地/NAS 文件夹）。
public struct PinnedHomeShortcut: Identifiable, Codable, Equatable, Hashable, Sendable {
    public enum Kind: Codable, Equatable, Hashable, Sendable {
        case smartFilter(LibrarySmartFilter)
        case folder(sourceKey: String, relativePath: String)
    }

    public var id: String
    public var name: String
    public var kind: Kind

    public init(id: String = UUID().uuidString, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// 用户自建影片合集（支持同时混编电影与电视剧，与 TMDB 自动系列合集并列展示）。
public struct CustomCollection: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var subtitle: String
    public var titleIDs: [String]
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        subtitle: String = "",
        titleIDs: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.titleIDs = titleIDs
        self.updatedAt = updatedAt
    }
}

/// 媒体库自定义片单（有序播放列表，可直接从任意影片卡片或详情页加入并支持连续播放）。
public struct LibraryPlaylist: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var titleIDs: [String]
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        titleIDs: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.titleIDs = titleIDs
        self.updatedAt = updatedAt
    }
}

public struct HomeScreenConfiguration: Codable, Equatable, Sendable {
    public var orderedSections: [HomeSectionKind]
    public var hiddenSections: Set<HomeSectionKind>
    public var continueWatchingStyle: ContinueWatchingStyle
    public var continueWatchingScope: ContinueWatchingScope
    public var pinnedShortcuts: [PinnedHomeShortcut]
    public var customCollections: [CustomCollection]
    public var libraryPlaylists: [LibraryPlaylist]

    public static let defaultOrder: [HomeSectionKind] = HomeSectionKind.allCases

    public init(
        orderedSections: [HomeSectionKind] = Self.defaultOrder,
        hiddenSections: Set<HomeSectionKind> = [],
        continueWatchingStyle: ContinueWatchingStyle = .wide,
        continueWatchingScope: ContinueWatchingScope = .watchingAndRecent,
        pinnedShortcuts: [PinnedHomeShortcut] = [],
        customCollections: [CustomCollection] = [],
        libraryPlaylists: [LibraryPlaylist] = []
    ) {
        var normalized = orderedSections
        for kind in Self.defaultOrder where !normalized.contains(kind) {
            normalized.append(kind)
        }
        self.orderedSections = normalized
        self.hiddenSections = hiddenSections
        self.continueWatchingStyle = continueWatchingStyle
        self.continueWatchingScope = continueWatchingScope
        self.pinnedShortcuts = pinnedShortcuts
        self.customCollections = customCollections
        self.libraryPlaylists = libraryPlaylists
    }
}

@MainActor
public final class HomeCustomizationStore: ObservableObject {
    public static let shared = HomeCustomizationStore()
    public static let storageKey = "Orbiray.homeCustomization.v1"

    @Published public var config: HomeScreenConfiguration {
        didSet { persist() }
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(HomeScreenConfiguration.self, from: data) {
            self.config = HomeScreenConfiguration(
                orderedSections: decoded.orderedSections,
                hiddenSections: decoded.hiddenSections,
                continueWatchingStyle: decoded.continueWatchingStyle,
                continueWatchingScope: decoded.continueWatchingScope,
                pinnedShortcuts: decoded.pinnedShortcuts,
                customCollections: decoded.customCollections,
                libraryPlaylists: decoded.libraryPlaylists
            )
        } else {
            self.config = HomeScreenConfiguration()
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    public func isSectionVisible(_ section: HomeSectionKind) -> Bool {
        if section == .continueWatching && config.continueWatchingScope == .off {
            return false
        }
        return !config.hiddenSections.contains(section)
    }

    public func setSectionVisible(_ section: HomeSectionKind, _ visible: Bool) {
        if visible {
            config.hiddenSections.remove(section)
            if section == .continueWatching && config.continueWatchingScope == .off {
                config.continueWatchingScope = .watchingAndRecent
            }
        } else {
            config.hiddenSections.insert(section)
        }
    }

    public func moveSection(from source: IndexSet, to destination: Int) {
        config.orderedSections.move(fromOffsets: source, toOffset: destination)
    }

    public func moveSection(_ section: HomeSectionKind, delta: Int) {
        guard let idx = config.orderedSections.firstIndex(of: section) else { return }
        let target = idx + delta
        guard config.orderedSections.indices.contains(target) else { return }
        let item = config.orderedSections.remove(at: idx)
        config.orderedSections.insert(item, at: target)
    }

    public func resetLayoutToDefault() {
        config.orderedSections = HomeScreenConfiguration.defaultOrder
        config.hiddenSections = []
        config.continueWatchingStyle = .wide
        config.continueWatchingScope = .watchingAndRecent
    }

    // MARK: - Pinned Shortcuts

    public func pinSmartFilter(_ filter: LibrarySmartFilter) {
        let name = filter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var normalized = filter
        normalized.name = name
        config.pinnedShortcuts.removeAll { $0.id == normalized.id }
        config.pinnedShortcuts.append(PinnedHomeShortcut(id: normalized.id, name: name, kind: .smartFilter(normalized)))
    }

    public func pinFolder(name: String, sourceKey: String, relativePath: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let id = "folder:\(sourceKey):\(relativePath)"
        if !config.pinnedShortcuts.contains(where: { $0.id == id }) {
            config.pinnedShortcuts.append(PinnedHomeShortcut(id: id, name: trimmed, kind: .folder(sourceKey: sourceKey, relativePath: relativePath)))
        }
    }

    public func unpinShortcut(id: String) {
        config.pinnedShortcuts.removeAll { $0.id == id }
    }

    public func isFolderPinned(sourceKey: String, relativePath: String) -> Bool {
        config.pinnedShortcuts.contains { $0.id == "folder:\(sourceKey):\(relativePath)" }
    }

    // MARK: - Custom Collections

    @discardableResult
    public func createCustomCollection(name: String, subtitle: String = "", initialTitleID: String? = nil) -> CustomCollection? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let col = CustomCollection(
            name: trimmed,
            subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            titleIDs: initialTitleID.map { [$0] } ?? []
        )
        config.customCollections.append(col)
        return col
    }

    public func deleteCustomCollection(id: String) {
        config.customCollections.removeAll { $0.id == id }
    }

    public func toggleTitle(_ titleID: String, inCustomCollection collectionID: String) {
        guard let idx = config.customCollections.firstIndex(where: { $0.id == collectionID }) else { return }
        if config.customCollections[idx].titleIDs.contains(titleID) {
            config.customCollections[idx].titleIDs.removeAll { $0 == titleID }
        } else {
            config.customCollections[idx].titleIDs.append(titleID)
        }
        config.customCollections[idx].updatedAt = Date()
    }

    // MARK: - Library Playlists

    @discardableResult
    public func createPlaylist(name: String, initialTitleID: String? = nil) -> LibraryPlaylist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pl = LibraryPlaylist(name: trimmed, titleIDs: initialTitleID.map { [$0] } ?? [])
        config.libraryPlaylists.append(pl)
        return pl
    }

    public func deletePlaylist(id: String) {
        config.libraryPlaylists.removeAll { $0.id == id }
    }

    public func toggleTitle(_ titleID: String, inPlaylist playlistID: String) {
        guard let idx = config.libraryPlaylists.firstIndex(where: { $0.id == playlistID }) else { return }
        if config.libraryPlaylists[idx].titleIDs.contains(titleID) {
            config.libraryPlaylists[idx].titleIDs.removeAll { $0 == titleID }
        } else {
            config.libraryPlaylists[idx].titleIDs.append(titleID)
        }
        config.libraryPlaylists[idx].updatedAt = Date()
    }

    public func matchingItems(
        for shortcut: PinnedHomeShortcut,
        in allDisplayItems: [GalleryDisplayItem],
        watching: [String: Double],
        unwatchedCounts: [String: Int],
        watchedTitleIDs: Set<String>,
        watchedCardIDs: Set<String>
    ) -> [GalleryDisplayItem] {
        switch shortcut.kind {
        case .smartFilter(let filter):
            return allDisplayItems.filter {
                filter.matches(
                    $0,
                    watching: watching,
                    unwatchedCounts: unwatchedCounts,
                    watchedTitleIDs: watchedTitleIDs,
                    watchedCardIDs: watchedCardIDs
                )
            }
        case .folder(let sourceKey, let relativePath):
            let normPrefix = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return allDisplayItems.filter { item in
                guard item.title.sourceKey == sourceKey else { return false }
                if normPrefix.isEmpty { return true }
                return item.episodes.contains { ep in
                    let p = ep.relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    return p == normPrefix || p.hasPrefix(normPrefix + "/")
                }
            }
        }
    }
}

// MARK: - Home Customization Sheet (macOS / iOS / tvOS)

public struct HomeCustomizationSheet: View {
    @ObservedObject var store: HomeCustomizationStore
    let onClose: () -> Void

    @State private var newCollectionName = ""
    @State private var newPlaylistName = ""

    @MainActor
    public init(store: HomeCustomizationStore? = nil, onClose: @escaping () -> Void) {
        self.store = store ?? .shared
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(uiText("「继续观看」展示方式", "Continue Watching Style")) {
                    Picker(uiText("显示范围", "Scope"), selection: $store.config.continueWatchingScope) {
                        ForEach(ContinueWatchingScope.allCases) { scope in
                            Text(scope.displayName).tag(scope)
                        }
                    }
                    Picker(uiText("卡片样式", "Card Style"), selection: $store.config.continueWatchingStyle) {
                        ForEach(ContinueWatchingStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                }

                Section(uiText("首页栏目开关与排序", "Home Sections & Order")) {
                    ForEach(store.config.orderedSections) { section in
                        HStack(spacing: 10) {
                            Image(systemName: section.systemImage)
                                .foregroundStyle(Color.orbirayAccent)
                                .frame(width: 22)
                            Toggle(section.displayName, isOn: Binding(
                                get: { store.isSectionVisible(section) },
                                set: { store.setSectionVisible(section, $0) }
                            ))
                            HStack(spacing: 4) {
                                Button {
                                    store.moveSection(section, delta: -1)
                                } label: {
                                    Image(systemName: "chevron.up")
                                }
                                .buttonStyle(.borderless)
                                .disabled(store.config.orderedSections.first == section)

                                Button {
                                    store.moveSection(section, delta: 1)
                                } label: {
                                    Image(systemName: "chevron.down")
                                }
                                .buttonStyle(.borderless)
                                .disabled(store.config.orderedSections.last == section)
                            }
                        }
                    }
                    Button(uiText("恢复默认首页布局", "Reset Default Layout")) {
                        store.resetLayoutToDefault()
                    }
                }

                Section(uiText("自定义合集（可混编电影与剧集）", "Custom Collections")) {
                    ForEach(store.config.customCollections) { col in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(col.name)
                                Text(uiText("\(col.titleIDs.count) 部影片", "\(col.titleIDs.count) Titles"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                store.deleteCustomCollection(id: col.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField(uiText("新建合集名称…", "New collection name…"), text: $newCollectionName)
                        Button(uiText("创建", "Create")) {
                            if store.createCustomCollection(name: newCollectionName) != nil {
                                newCollectionName = ""
                            }
                        }
                        .disabled(newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section(uiText("自定义媒体库片单", "Library Playlists")) {
                    ForEach(store.config.libraryPlaylists) { pl in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pl.name)
                                Text(uiText("\(pl.titleIDs.count) 部影片", "\(pl.titleIDs.count) Titles"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                store.deletePlaylist(id: pl.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField(uiText("新建片单名称…", "New playlist name…"), text: $newPlaylistName)
                        Button(uiText("创建", "Create")) {
                            if store.createPlaylist(name: newPlaylistName) != nil {
                                newPlaylistName = ""
                            }
                        }
                        .disabled(newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if !store.config.pinnedShortcuts.isEmpty {
                    Section(uiText("已固定的智能筛选与文件夹", "Pinned Filters & Folders")) {
                        ForEach(store.config.pinnedShortcuts) { shortcut in
                            HStack {
                                Image(systemName: "pin.fill")
                                    .foregroundStyle(.orange)
                                Text(shortcut.name)
                                Spacer()
                                Button(role: .destructive) {
                                    store.unpinShortcut(id: shortcut.id)
                                } label: {
                                    Image(systemName: "pin.slash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(uiText("自定义主屏幕与合集", "Customize Home & Collections"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(uiText("完成", "Done"), action: onClose)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 540)
        #endif
    }
}

/// 将某部影片加入/移出自定义合集与媒体库片单的快捷弹窗。
public struct CuratedCollectionAndPlaylistPickerSheet: View {
    public let title: GalleryTitle
    @ObservedObject var store: HomeCustomizationStore
    public let onClose: () -> Void

    @State private var newCollectionName = ""
    @State private var newPlaylistName = ""

    @MainActor
    public init(title: GalleryTitle, store: HomeCustomizationStore? = nil, onClose: @escaping () -> Void) {
        self.title = title
        self.store = store ?? .shared
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(uiText("自定义合集", "Custom Collections")) {
                    ForEach(store.config.customCollections) { col in
                        let included = col.titleIDs.contains(title.id)
                        Button {
                            store.toggleTitle(title.id, inCustomCollection: col.id)
                        } label: {
                            HStack {
                                Text(col.name)
                                Spacer()
                                if included {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.orbirayAccent)
                                }
                            }
                        }
                    }
                    HStack {
                        TextField(uiText("新建合集并加入…", "New collection & add…"), text: $newCollectionName)
                        Button(uiText("创建", "Add")) {
                            if store.createCustomCollection(name: newCollectionName, initialTitleID: title.id) != nil {
                                newCollectionName = ""
                            }
                        }
                        .disabled(newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section(uiText("自定义片单", "Library Playlists")) {
                    ForEach(store.config.libraryPlaylists) { pl in
                        let included = pl.titleIDs.contains(title.id)
                        Button {
                            store.toggleTitle(title.id, inPlaylist: pl.id)
                        } label: {
                            HStack {
                                Text(pl.name)
                                Spacer()
                                if included {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.orbirayAccent)
                                }
                            }
                        }
                    }
                    HStack {
                        TextField(uiText("新建片单并加入…", "New playlist & add…"), text: $newPlaylistName)
                        Button(uiText("创建", "Add")) {
                            if store.createPlaylist(name: newPlaylistName, initialTitleID: title.id) != nil {
                                newPlaylistName = ""
                            }
                        }
                        .disabled(newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title.title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(uiText("完成", "Done"), action: onClose)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }
}
