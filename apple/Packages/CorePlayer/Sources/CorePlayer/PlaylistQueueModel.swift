import Foundation

/// 可编辑播放列表条目（支持本地文件、网络流 URL 与 IPTV 频道分组/台标/EPG 标识）。
public struct PlaylistQueueItem: Identifiable, Equatable, Hashable, Sendable, Codable {
    public var id: String
    public var urlString: String
    public var title: String
    public var durationHint: Double?
    public var groupTitle: String?
    public var tvgLogoURL: String?
    public var tvgID: String?
    public var catchupSource: String?
    public var addedAt: Date?

    public var url: URL? { URL(string: urlString) }

    public init(
        id: String = UUID().uuidString,
        url: URL,
        title: String? = nil,
        durationHint: Double? = nil,
        groupTitle: String? = nil,
        tvgLogoURL: String? = nil,
        tvgID: String? = nil,
        catchupSource: String? = nil,
        addedAt: Date? = Date()
    ) {
        self.id = id
        self.urlString = url.absoluteString
        let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawTitle.isEmpty {
            self.title = rawTitle
        } else if url.isFileURL {
            let stem = url.deletingPathExtension().lastPathComponent
            self.title = (stem.isEmpty || stem == "/") ? url.lastPathComponent : stem
        } else {
            let last = url.lastPathComponent
            self.title = (last.isEmpty || last == "/") ? (url.host ?? url.absoluteString) : last
        }
        self.durationHint = durationHint
        self.groupTitle = groupTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.tvgLogoURL = tvgLogoURL?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.tvgID = tvgID?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.catchupSource = catchupSource?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.addedAt = addedAt
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}

/// 标准 `#EXTM3U` / `.m3u` / `.m3u8` 播放列表编解码器（支持 UTF-8 BOM、带属性 `#EXTINF`、相对路径沙盒与流链接校验）。
public enum M3UPlaylistCodec {
    private static func firstCommaOutsideQuotes(in text: String) -> String.Index? {
        var inQuotes = false
        for idx in text.indices {
            let ch = text[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                return idx
            }
        }
        return nil
    }

    private static func parseEXTINFAttributes(_ metaPart: String) -> [String: String] {
        var attrs: [String: String] = [:]
        let pattern = #"([A-Za-z0-9_-]+)\s*=\s*"([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return attrs }
        let matches = regex.matches(in: metaPart, range: NSRange(metaPart.startIndex..., in: metaPart))
        for m in matches {
            if let kRange = Range(m.range(at: 1), in: metaPart),
               let vRange = Range(m.range(at: 2), in: metaPart) {
                attrs[metaPart[kRange].lowercased()] = String(metaPart[vRange])
            }
        }
        return attrs
    }

    public static func parse(_ content: String, relativeTo baseDirectory: URL? = nil) -> [PlaylistQueueItem] {
        var cleanedContent = content
        if cleanedContent.hasPrefix("\u{FEFF}") {
            cleanedContent.removeFirst()
        }
        var items: [PlaylistQueueItem] = []
        let lines = cleanedContent.components(separatedBy: .newlines)
        var pendingTitle: String?
        var pendingDuration: Double?
        var pendingGroup: String?
        var pendingLogo: String?
        var pendingTvgID: String?
        var pendingCatchup: String?
        let baseStd = baseDirectory?.standardizedFileURL

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXTINF:") {
                pendingTitle = nil
                pendingDuration = nil
                pendingGroup = nil
                pendingLogo = nil
                pendingTvgID = nil
                pendingCatchup = nil
                let payload = String(line.dropFirst("#EXTINF:".count))
                if let comma = firstCommaOutsideQuotes(in: payload) {
                    let metaPart = String(payload[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let durToken = metaPart.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                    if let sec = Double(durToken), sec.isFinite, sec > 0 {
                        pendingDuration = sec
                    }
                    let attrs = parseEXTINFAttributes(metaPart)
                    pendingGroup = attrs["group-title"]
                    pendingLogo = attrs["tvg-logo"]
                    pendingTvgID = attrs["tvg-id"]
                    pendingCatchup = attrs["catchup-source"]
                    let titlePart = String(payload[payload.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !titlePart.isEmpty {
                        pendingTitle = titlePart
                    } else if let tvgName = attrs["tvg-name"], !tvgName.isEmpty {
                        pendingTitle = tvgName
                    }
                }
                continue
            }
            if line.hasPrefix("#EXTGRP:") {
                let grp = String(line.dropFirst("#EXTGRP:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !grp.isEmpty { pendingGroup = grp }
                continue
            }
            if line.hasPrefix("#") {
                continue
            }

            let allowedNetworkSchemes: Set<String> = [
                "http", "https", "rtsp", "rtmp", "rtmps", "rtmpt", "rtmpe", "mms", "mmsh", "udp", "rtp", "smb"
            ]
            let isContainedInBase: (URL) -> Bool = { candidate in
                guard let baseStd else { return true }
                let basePrefix = baseStd.path.hasSuffix("/") ? baseStd.path : (baseStd.path + "/")
                return candidate.path.hasPrefix(basePrefix) || candidate.path == baseStd.path
            }

            let resolvedURL: URL?
            if line.contains("://") {
                let direct = URL(string: line)
                    ?? line.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
                if let parsed = direct, let scheme = parsed.scheme?.lowercased() {
                    if scheme == "file" {
                        let host = parsed.host?.lowercased() ?? ""
                        let std = parsed.standardizedFileURL
                        resolvedURL = (host.isEmpty || host == "localhost") && isContainedInBase(std) ? std : nil
                    } else if allowedNetworkSchemes.contains(scheme), parsed.host != nil {
                        resolvedURL = parsed
                    } else {
                        resolvedURL = nil
                    }
                } else {
                    resolvedURL = nil
                }
            } else if line.hasPrefix("/") {
                let candidate = URL(fileURLWithPath: line).standardizedFileURL
                resolvedURL = isContainedInBase(candidate) ? candidate : nil
            } else if let baseStd {
                let candidate = baseStd.appendingPathComponent(line).standardizedFileURL
                resolvedURL = isContainedInBase(candidate) ? candidate : nil
            } else {
                let components = line.split(separator: "/")
                if components.contains("..") {
                    resolvedURL = nil
                } else {
                    resolvedURL = URL(fileURLWithPath: line).standardizedFileURL
                }
            }

            if let resolvedURL {
                items.append(PlaylistQueueItem(
                    url: resolvedURL,
                    title: pendingTitle,
                    durationHint: pendingDuration,
                    groupTitle: pendingGroup,
                    tvgLogoURL: pendingLogo,
                    tvgID: pendingTvgID,
                    catchupSource: pendingCatchup
                ))
            }
            pendingTitle = nil
            pendingDuration = nil
            pendingGroup = nil
            pendingLogo = nil
            pendingTvgID = nil
            pendingCatchup = nil
        }
        return items
    }

    private static func sanitizeAttrValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    public static func serialize(_ items: [PlaylistQueueItem]) -> String {
        var lines: [String] = ["#EXTM3U"]
        for item in items {
            let dur = item.durationHint.flatMap { $0.isFinite ? Int(min(max(-1, $0.rounded()), Double(Int.max / 2))) : nil } ?? -1
            let safeTitle = item.title
                .components(separatedBy: .newlines)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            var attrParts: [String] = []
            if let id = item.tvgID, !id.isEmpty { attrParts.append("tvg-id=\"\(sanitizeAttrValue(id))\"") }
            if let logo = item.tvgLogoURL, !logo.isEmpty { attrParts.append("tvg-logo=\"\(sanitizeAttrValue(logo))\"") }
            if let group = item.groupTitle, !group.isEmpty { attrParts.append("group-title=\"\(sanitizeAttrValue(group))\"") }
            if let catchup = item.catchupSource, !catchup.isEmpty { attrParts.append("catchup-source=\"\(sanitizeAttrValue(catchup))\"") }
            let attrPrefix = attrParts.isEmpty ? "" : (" " + attrParts.joined(separator: " "))
            lines.append("#EXTINF:\(dur)\(attrPrefix),\(safeTitle)")
            if let url = item.url, url.isFileURL {
                lines.append(url.path.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: ""))
            } else {
                lines.append(item.urlString.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: ""))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// 跨端播放队列管理器（支持增删、拖拽重排、清空、循环/随机选下一首以及 `.m3u8` 导入导出）。
@MainActor
public final class EditablePlaylistQueue: ObservableObject {
    @Published public private(set) var items: [PlaylistQueueItem] = []
    @Published public var currentIndex: Int = 0 {
        didSet {
            let clamped = items.isEmpty ? 0 : min(max(0, currentIndex), items.count - 1)
            if currentIndex != clamped {
                currentIndex = clamped
            }
        }
    }
    private var shuffleHistory: [String] = []

    public init(items: [PlaylistQueueItem] = [], currentIndex: Int = 0) {
        self.items = items
        self.currentIndex = items.isEmpty ? 0 : min(max(0, currentIndex), items.count - 1)
    }

    public var currentItem: PlaylistQueueItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    public func replace(with newItems: [PlaylistQueueItem], selecting index: Int = 0) {
        items = newItems
        shuffleHistory.removeAll()
        currentIndex = newItems.isEmpty ? 0 : min(max(0, index), newItems.count - 1)
    }

    public func append(_ newItems: [PlaylistQueueItem]) {
        guard !newItems.isEmpty else { return }
        let wasEmpty = items.isEmpty
        items.append(contentsOf: newItems)
        if wasEmpty { currentIndex = 0 }
    }

    public func remove(at index: Int) {
        guard items.indices.contains(index) else { return }
        let removedID = items[index].id
        items.remove(at: index)
        shuffleHistory.removeAll { $0 == removedID }
        if items.isEmpty {
            currentIndex = 0
        } else if index < currentIndex {
            currentIndex -= 1
        } else if currentIndex >= items.count {
            currentIndex = items.count - 1
        }
    }

    public func move(from source: IndexSet, to destination: Int) {
        guard !items.isEmpty else { return }
        let validSource = IndexSet(source.filter { items.indices.contains($0) })
        guard !validSource.isEmpty else { return }
        let activeID = currentItem?.id
        var copy = items
        let moving = validSource.sorted().map { copy[$0] }
        for idx in validSource.sorted(by: >) { copy.remove(at: idx) }
        let adjusted = min(destination - validSource.filter { $0 < destination }.count, copy.count)
        copy.insert(contentsOf: moving, at: max(0, adjusted))
        items = copy
        if let activeID, let newIdx = items.firstIndex(where: { $0.id == activeID }) {
            currentIndex = newIdx
        }
    }

    public func clear(keepingCurrent: Bool = false) {
        shuffleHistory.removeAll()
        if keepingCurrent, let cur = currentItem {
            items = [cur]
            currentIndex = 0
        } else {
            items = []
            currentIndex = 0
        }
    }

    /// 根据当前循环模式（不循环 / 单集 / 列表循环 / 随机）计算下一条目索引。
    public func nextIndex(for loopMode: PlaybackLoopMode, delta: Int = 1) -> Int? {
        guard !items.isEmpty else { return nil }
        let safeCurrent = min(max(0, currentIndex), items.count - 1)
        if delta == 0 || loopMode == .single {
            return safeCurrent
        }
        if loopMode == .shuffle {
            if items.count == 1 { return 0 }
            if delta < 0 {
                while let prevID = shuffleHistory.popLast() {
                    if let prevIdx = items.firstIndex(where: { $0.id == prevID }), prevIdx != safeCurrent {
                        return prevIdx
                    }
                }
            } else {
                let currentID = items[safeCurrent].id
                if shuffleHistory.last != currentID {
                    shuffleHistory.append(currentID)
                    if shuffleHistory.count > 64 { shuffleHistory.removeFirst() }
                }
            }
            let candidates = items.indices.filter { $0 != safeCurrent }
            return candidates.randomElement()
        }
        let target = safeCurrent + delta
        if items.indices.contains(target) {
            return target
        }
        if loopMode == .playlist {
            return ((target % items.count) + items.count) % items.count
        }
        return nil
    }
}

// MARK: - 多标签持久化播放列表管理（搜索 / 排序 / 分组）

public enum PlaylistSortOrder: String, CaseIterable, Identifiable, Sendable {
    case manual
    case titleAsc
    case titleDesc
    case durationAsc
    case durationDesc
    case group

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .manual: return uiText("手动顺序", "Manual Order")
        case .titleAsc: return uiText("名称 A→Z", "Title A→Z")
        case .titleDesc: return uiText("名称 Z→A", "Title Z→A")
        case .durationAsc: return uiText("时长短→长", "Duration Shortest")
        case .durationDesc: return uiText("时长长→短", "Duration Longest")
        case .group: return uiText("按频道分组", "By Group")
        }
    }
}

public struct SavedPlaylist: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var name: String
    public var items: [PlaylistQueueItem]
    public var epgURLString: String?
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        items: [PlaylistQueueItem] = [],
        epgURLString: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.items = items
        self.epgURLString = epgURLString
        self.updatedAt = updatedAt
    }

    public var distinctGroups: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            if let g = item.groupTitle, !g.isEmpty, seen.insert(g).inserted {
                result.append(g)
            }
        }
        return result
    }
}

@MainActor
public final class PlaylistCollectionStore: ObservableObject {
    public static let shared = PlaylistCollectionStore()

    @Published public private(set) var playlists: [SavedPlaylist] {
        didSet {
            if playlists.isEmpty {
                playlists = [SavedPlaylist(id: "default", name: uiText("默认列表", "Default"))]
                return
            }
            persist()
        }
    }
    @Published public var activePlaylistID: String {
        didSet { defaults.set(activePlaylistID, forKey: Self.activeIDKey) }
    }

    private let defaults: UserDefaults
    private let fileStorageURL: URL?
    private static let storageKey = "Orbiray.savedPlaylists.v1"
    private static let activeIDKey = "Orbiray.savedPlaylists.activeID.v1"

    private static func defaultFileStorageURL() -> URL {
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
        return base.appendingPathComponent("Orbiray/saved-playlists.json")
    }

    public init(defaults: UserDefaults = .standard, storageURL: URL? = nil) {
        self.defaults = defaults
        // 默认运行使用本地 JSON 文件持久化，彻底规避 tvOS 500KB / cfprefsd 4MB 的 UserDefaults 容量上限；
        // 单元测试传入独立 UserDefaults 时仍保持完全隔离。
        let resolvedURL: URL? = storageURL ?? (defaults === UserDefaults.standard ? Self.defaultFileStorageURL() : nil)
        self.fileStorageURL = resolvedURL

        var loadedPlaylists: [SavedPlaylist]?
        if let resolvedURL,
           let fileData = try? Data(contentsOf: resolvedURL),
           let decoded = try? JSONDecoder().decode([SavedPlaylist].self, from: fileData),
           !decoded.isEmpty {
            loadedPlaylists = decoded
        } else if let data = defaults.data(forKey: Self.storageKey),
                  let decoded = try? JSONDecoder().decode([SavedPlaylist].self, from: data),
                  !decoded.isEmpty {
            loadedPlaylists = decoded
            if let resolvedURL {
                try? FileManager.default.createDirectory(at: resolvedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: resolvedURL, options: .atomic)
                defaults.removeObject(forKey: Self.storageKey)
            }
        }
        let finalPlaylists = loadedPlaylists ?? [SavedPlaylist(id: "default", name: uiText("默认列表", "Default"))]
        self.playlists = finalPlaylists
        let savedActive = defaults.string(forKey: Self.activeIDKey)
        if let savedActive, finalPlaylists.contains(where: { $0.id == savedActive }) {
            self.activePlaylistID = savedActive
        } else {
            self.activePlaylistID = finalPlaylists[0].id
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(playlists) else { return }
        if let fileStorageURL {
            try? FileManager.default.createDirectory(at: fileStorageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileStorageURL, options: .atomic)
        } else {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    public var activePlaylist: SavedPlaylist {
        playlists.first(where: { $0.id == activePlaylistID }) ?? playlists[0]
    }

    @discardableResult
    public func createPlaylist(name: String, items: [PlaylistQueueItem] = []) -> SavedPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? uiText("新建列表 \(playlists.count + 1)", "Playlist \(playlists.count + 1)") : trimmed
        let created = SavedPlaylist(name: title, items: items)
        playlists.append(created)
        activePlaylistID = created.id
        return created
    }

    public func renamePlaylist(id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].name = trimmed
        playlists[idx].updatedAt = Date()
    }

    public func deletePlaylist(id: String) {
        guard playlists.count > 1 else { return }
        playlists.removeAll { $0.id == id }
        if !playlists.contains(where: { $0.id == activePlaylistID }) {
            activePlaylistID = playlists[0].id
        }
    }

    public func updateItems(_ items: [PlaylistQueueItem], for id: String) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].items = items
        playlists[idx].updatedAt = Date()
    }

    public func updateEPGURL(_ epgURLString: String?, for id: String) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = epgURLString?.trimmingCharacters(in: .whitespacesAndNewlines)
        playlists[idx].epgURLString = (trimmed?.isEmpty == false) ? trimmed : nil
        playlists[idx].updatedAt = Date()
    }

    public func sortedAndFilteredItems(
        in playlist: SavedPlaylist,
        query: String,
        group: String?,
        sort: PlaylistSortOrder
    ) -> [PlaylistQueueItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = playlist.items.filter { item in
            if let group, !group.isEmpty, item.groupTitle != group {
                return false
            }
            if !q.isEmpty {
                return item.title.localizedCaseInsensitiveContains(q)
                    || (item.groupTitle?.localizedCaseInsensitiveContains(q) ?? false)
            }
            return true
        }
        switch sort {
        case .manual: break
        case .titleAsc: list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .titleDesc: list.sort { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .durationAsc: list.sort { ($0.durationHint ?? .infinity) < ($1.durationHint ?? .infinity) }
        case .durationDesc: list.sort { ($0.durationHint ?? -1) > ($1.durationHint ?? -1) }
        case .group: list.sort { ($0.groupTitle ?? "") < ($1.groupTitle ?? "") }
        }
        return list
    }
}

// MARK: - IPTV XMLTV EPG 电子节目单解析器

public struct EPGProgram: Identifiable, Equatable, Sendable {
    public let id: String
    public let channelID: String
    public let title: String
    public let startDate: Date
    public let endDate: Date

    public init(channelID: String, title: String, startDate: Date, endDate: Date) {
        self.id = "\(channelID)-\(Int(startDate.timeIntervalSince1970))"
        self.channelID = channelID
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
    }
}

public enum XMLTVEPGParser {
    public static func parse(xmlData: Data) -> [String: [EPGProgram]] {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: xmlData)
        parser.delegate = delegate
        parser.parse()
        var groupedRaw: [String: [(title: String, start: Date, end: Date?)]] = [:]
        for p in delegate.rawPrograms {
            groupedRaw[p.channel, default: []].append((p.title, p.start, p.end))
        }
        var grouped: [String: [EPGProgram]] = [:]
        grouped.reserveCapacity(groupedRaw.count)
        for (channel, list) in groupedRaw {
            let sorted = list.sorted { $0.start < $1.start }
            var resolved: [EPGProgram] = []
            resolved.reserveCapacity(sorted.count)
            for idx in sorted.indices {
                let item = sorted[idx]
                let endDate: Date
                if let explicitEnd = item.end, explicitEnd > item.start {
                    endDate = explicitEnd
                } else if idx + 1 < sorted.count, sorted[idx + 1].start > item.start,
                          sorted[idx + 1].start.timeIntervalSince(item.start) <= 24 * 3600 {
                    endDate = sorted[idx + 1].start
                } else {
                    endDate = item.start.addingTimeInterval(3600)
                }
                resolved.append(EPGProgram(channelID: channel, title: item.title, startDate: item.start, endDate: endDate))
            }
            grouped[channel] = resolved
        }
        return grouped
    }

    public static func nowAndNext(
        for channelID: String,
        in guide: [String: [EPGProgram]],
        at now: Date = Date()
    ) -> (now: EPGProgram?, next: EPGProgram?) {
        guard let list = guide[channelID], !list.isEmpty else { return (nil, nil) }
        let current = list.first { $0.startDate <= now && $0.endDate > now }
        let upcoming = list.first { $0.startDate > now }
        return (current, upcoming)
    }

    private final class CachedXMLTVDateParsers {
        private let fullSpacedTZ: DateFormatter
        private let fullCompactTZ: DateFormatter
        private let fullUTC: DateFormatter
        private let shortSpacedTZ: DateFormatter
        private let shortCompactTZ: DateFormatter
        private let shortUTC: DateFormatter

        init() {
            let posix = Locale(identifier: "en_US_POSIX")
            let utc = TimeZone(secondsFromGMT: 0)
            func make(_ fmt: String, tz: TimeZone? = nil) -> DateFormatter {
                let f = DateFormatter()
                f.locale = posix
                if let tz { f.timeZone = tz }
                f.dateFormat = fmt
                return f
            }
            fullSpacedTZ = make("yyyyMMddHHmmss Z")
            fullCompactTZ = make("yyyyMMddHHmmssZ")
            fullUTC = make("yyyyMMddHHmmss", tz: utc)
            shortSpacedTZ = make("yyyyMMddHHmm Z")
            shortCompactTZ = make("yyyyMMddHHmmZ")
            shortUTC = make("yyyyMMddHHmm", tz: utc)
        }

        func parse(_ raw: String) -> Date? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 12 else { return nil }
            let hasTZ = trimmed.contains("+") || trimmed.contains("-")
            if trimmed.count >= 14 {
                if hasTZ {
                    if let d = fullSpacedTZ.date(from: trimmed) { return d }
                    if let d = fullCompactTZ.date(from: trimmed) { return d }
                }
                if let d = fullUTC.date(from: String(trimmed.prefix(14))) { return d }
            }
            if hasTZ {
                if let d = shortSpacedTZ.date(from: trimmed) { return d }
                if let d = shortCompactTZ.date(from: trimmed) { return d }
            }
            return shortUTC.date(from: String(trimmed.prefix(12)))
        }
    }

    static func parseXMLTVDate(_ raw: String) -> Date? {
        CachedXMLTVDateParsers().parse(raw)
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var rawPrograms: [(channel: String, title: String, start: Date, end: Date?)] = []
        private let dateParsers = CachedXMLTVDateParsers()
        private var currentChannel: String?
        private var currentStart: Date?
        private var currentEnd: Date?
        private var insideTitle = false
        private var hasCapturedFirstTitle = false
        private var titleBuffer = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if elementName == "programme" {
                currentChannel = attributeDict["channel"]
                currentStart = attributeDict["start"].flatMap(dateParsers.parse)
                currentEnd = attributeDict["stop"].flatMap(dateParsers.parse)
                hasCapturedFirstTitle = false
                titleBuffer = ""
            } else if elementName == "title", currentChannel != nil, !hasCapturedFirstTitle {
                insideTitle = true
                titleBuffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if insideTitle { titleBuffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "title" {
                if insideTitle {
                    insideTitle = false
                    let trimmed = titleBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        titleBuffer = trimmed
                        hasCapturedFirstTitle = true
                    }
                }
            } else if elementName == "programme" {
                if let ch = currentChannel, let s = currentStart {
                    let cleanTitle = titleBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanTitle.isEmpty {
                        rawPrograms.append((ch, cleanTitle, s, currentEnd))
                    }
                }
                currentChannel = nil
                currentStart = nil
                currentEnd = nil
                insideTitle = false
                hasCapturedFirstTitle = false
                titleBuffer = ""
            }
        }
    }
}
