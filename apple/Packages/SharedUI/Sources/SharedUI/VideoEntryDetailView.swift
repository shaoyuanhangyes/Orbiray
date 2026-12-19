import CorePlayer
import Foundation
import SwiftUI
import VFSKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct VideoCastMember: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let role: String
    public let profilePath: String?
    public let kind: Kind

    public enum Kind: String, Sendable, Equatable {
        case actor
        case director
        case writer
    }

    public init(name: String, role: String, kind: Kind = .actor, profilePath: String? = nil) {
        self.profilePath = profilePath
        self.id = "\(kind.rawValue)#\(name)#\(role)"
        self.name = name
        self.role = role
        self.kind = kind
    }
}

/// 电视剧单集元数据（支持 TMDB / Cinemeta 分集标题、简介、播出日期与 16:9 分集剧照 URL）。
public struct VideoEpisodeMetadata: Identifiable, Equatable, Sendable {
    public let season: Int
    public let episode: Int
    public internal(set) var title: String
    public internal(set) var overview: String?
    public let airDate: String?
    public let runtimeText: String?
    public let stillURLString: String?

    public var id: String { "s\(season)e\(episode)" }

    public init(
        season: Int,
        episode: Int,
        title: String,
        overview: String? = nil,
        airDate: String? = nil,
        runtimeText: String? = nil,
        stillURLString: String? = nil
    ) {
        self.season = season
        self.episode = episode
        self.title = title
        self.overview = overview
        self.airDate = airDate
        self.runtimeText = runtimeText
        self.stillURLString = stillURLString
    }
}

/// 从同目录 `.nfo` 与本地/远端背景图/Logo 提取的影片详情元数据。
public struct VideoEntryDetailMetadata: Equatable, Sendable {
    public internal(set) var displayTitle: String
    public var originalTitle: String?
    public let year: String?
    public let runtimeText: String?
    public let contentRating: String?
    public let rating: String?
    public internal(set) var genres: [String]
    public internal(set) var overview: String?
    public let cast: [VideoCastMember]
    public let backdropData: Data?
    public let logoData: Data?
    public internal(set) var posterData: Data?
    public let matchedSeason: Int?
    public internal(set) var episodes: [VideoEpisodeMetadata]

    public init(
        displayTitle: String, originalTitle: String? = nil,
        year: String? = nil,
        runtimeText: String? = nil,
        contentRating: String? = nil,
        rating: String? = nil,
        genres: [String] = [],
        overview: String? = nil,
        cast: [VideoCastMember] = [],
        backdropData: Data? = nil,
        logoData: Data? = nil,
        posterData: Data? = nil,
        episodes: [VideoEpisodeMetadata] = [], matchedSeason: Int? = nil
    ) {
        self.originalTitle = originalTitle
        self.displayTitle = displayTitle
        self.year = year
        self.runtimeText = runtimeText
        self.contentRating = contentRating
        self.rating = rating
        self.genres = genres
        self.overview = overview
        self.cast = cast
        self.backdropData = backdropData
        self.logoData = logoData
        self.posterData = posterData
        self.matchedSeason = matchedSeason
        self.episodes = episodes
    }
}

/// 文件名轻量解析器：从视频文件名提取可读标题、年份、分辨率、HDR、编码与音轨标签，并解析 `.nfo` XML。
public enum VideoFilenameMetadataParser {
    public struct Parsed: Equatable, Sendable {
        public let cleanTitle: String
        public let year: String?
        public let resolution: String?
        public let hdrTag: String?
        public let codec: String?
        public let audioTag: String?
        public let format: String?
    }

    public static func parse(filename: String) -> Parsed {
        let url = URL(fileURLWithPath: filename)
        let ext = url.pathExtension.uppercased()
        let stem = url.deletingPathExtension().lastPathComponent
        let lower = stem.lowercased()

        let resolution: String? = {
            if lower.contains("2160p") || lower.contains("4k") || lower.contains("uhd") { return "4K" }
            if lower.contains("1080p") || lower.contains("1080i") { return "1080p" }
            if lower.contains("720p") { return "720p" }
            return nil
        }()

        let hdrTag: String? = {
            if lower.contains("dovi") || lower.contains("dolby.vision") || lower.contains(".dv.") || lower.contains(" dv ") {
                return "DV"
            }
            if lower.contains("hdr10+") { return "HDR10+" }
            if lower.contains("hdr") { return "HDR" }
            return nil
        }()

        let codec: String? = {
            if lower.contains("hevc") || lower.contains("x265") || lower.contains("h265") || lower.contains("h.265") { return "HEVC" }
            if lower.contains("av1") { return "AV1" }
            if lower.contains("x264") || lower.contains("h264") || lower.contains("h.264") || lower.contains("avc") { return "H.264" }
            if lower.contains("vp9") { return "VP9" }
            return nil
        }()

        let audioTag: String? = {
            if lower.contains("atmos") { return "Dolby Atmos" }
            if lower.contains("truehd") { return "TrueHD" }
            if lower.contains("dts-hd") || lower.contains("dtshd") { return "DTS-HD MA" }
            if lower.contains("dts") { return "DTS" }
            if lower.contains("ddp") || lower.contains("eac3") { return "Dolby Digital+" }
            if lower.contains("ac3") || lower.contains("dd5") { return "Dolby Digital 5.1" }
            if lower.contains("flac") { return "FLAC" }
            if lower.contains("aac") { return "AAC" }
            return nil
        }()

        let year: String? = {
            guard let regex = try? NSRegularExpression(pattern: #"(?:^|[\s.\-_(\[])((?:19|20)\d{2})(?:$|[\s.\-_)\]])"#) else {
                return nil
            }
            let ns = stem as NSString
            if let match = regex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges >= 2 {
                return ns.substring(with: match.range(at: 1))
            }
            return nil
        }()

        let cleaned = stem
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return Parsed(
            cleanTitle: cleaned.isEmpty ? filename : cleaned,
            year: year,
            resolution: resolution,
            hdrTag: hdrTag,
            codec: codec,
            audioTag: audioTag,
            format: ext.isEmpty ? nil : ext
        )
    }

    public static func parseNFO(xml: String, fallbackTitle: String) -> VideoEntryDetailMetadata {
        func firstTag(_ tag: String, in source: String = xml) -> String? {
            guard let regex = try? NSRegularExpression(
                pattern: "<\(tag)>([\\s\\S]*?)</\(tag)>",
                options: [.caseInsensitive]
            ) else { return nil }
            let ns = source as NSString
            guard let match = regex.firstMatch(in: source, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges >= 2 else { return nil }
            let raw = ns.substring(with: match.range(at: 1))
                .replacingOccurrences(of: "<![CDATA[", with: "")
                .replacingOccurrences(of: "]]>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : raw
        }

        func allTags(_ tag: String) -> [String] {
            guard let regex = try? NSRegularExpression(
                pattern: "<\(tag)>([\\s\\S]*?)</\(tag)>",
                options: [.caseInsensitive]
            ) else { return [] }
            let ns = xml as NSString
            return regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)).compactMap { match in
                guard match.numberOfRanges >= 2 else { return nil }
                let val = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                return val.isEmpty ? nil : val
            }
        }

        var castMembers: [VideoCastMember] = []
        if let actorBlockRegex = try? NSRegularExpression(pattern: "<actor>([\\s\\S]*?)</actor>", options: [.caseInsensitive]) {
            let ns = xml as NSString
            for match in actorBlockRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)).prefix(18) {
                guard match.numberOfRanges >= 2 else { continue }
                let block = ns.substring(with: match.range(at: 1))
                if let actorName = firstTag("name", in: block) {
                    let role = firstTag("role", in: block) ?? uiText("演员")
                    castMembers.append(VideoCastMember(name: actorName, role: role, kind: .actor))
                }
            }
        }
        for director in allTags("director").prefix(3) {
            castMembers.append(VideoCastMember(name: director, role: uiText("导演"), kind: .director))
        }
        for writer in (allTags("credits") + allTags("writer")).prefix(3) {
            castMembers.append(VideoCastMember(name: writer, role: uiText("编剧"), kind: .writer))
        }

        let formattedRuntime: String? = {
            guard let raw = firstTag("runtime") else { return nil }
            let digits = raw.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            guard let mins = Int(digits), mins > 0 else { return raw }
            let h = mins / 60
            let m = mins % 60
            return h > 0 ? uiText("\(h)小时\(m)分钟", "\(h)h \(m)m") : uiText("\(m)分钟", "\(m)m")
        }()

        let formattedRating: String? = {
            guard let raw = firstTag("rating") ?? firstTag("value") else { return nil }
            if let num = Double(raw), num > 0 {
                return String(format: "%.1f", num)
            }
            return raw
        }()

        return VideoEntryDetailMetadata(
            displayTitle: firstTag("title") ?? fallbackTitle,
            year: firstTag("year"),
            runtimeText: formattedRuntime,
            contentRating: firstTag("mpaa"),
            rating: formattedRating,
            genres: Array(allTags("genre").prefix(4)),
            overview: firstTag("plot") ?? firstTag("outline"),
            cast: castMembers
        )
    }

    public struct CompanionEntries: Sendable {
        public let nfo: VFSEntry?
        public let backdrop: VFSEntry?
        public let logo: VFSEntry?
        public let poster: VFSEntry?
    }

    /// 在同目录已列举条目中查找最匹配的 `.nfo`、背景图、`clearlogo` 和海报（零额外列目录开销）。
    public static func findCompanionEntries(for video: VFSEntry, in siblingEntries: [VFSEntry]) -> CompanionEntries {
        let stem = URL(fileURLWithPath: video.name).deletingPathExtension().lastPathComponent.lowercased()
        var nfoByName: [String: VFSEntry] = [:]
        var imgByName: [String: VFSEntry] = [:]
        let imgExts: Set<String> = ["jpg", "jpeg", "png", "webp"]

        for item in siblingEntries where !item.isDirectory {
            let lower = item.name.lowercased()
            let ext = URL(fileURLWithPath: lower).pathExtension
            if ext == "nfo" {
                nfoByName[lower] = item
            } else if imgExts.contains(ext) {
                imgByName[lower] = item
            }
        }

        let nfoCandidates = ["\(stem).nfo", "movie.nfo", "tvshow.nfo"]
        let matchedNFO = nfoCandidates.compactMap { nfoByName[$0] }.first

        let backdropCandidates = [
            "\(stem)-fanart.jpg", "\(stem)-fanart.png",
            "fanart.jpg", "fanart.png",
            "backdrop.jpg", "backdrop.png",
            "\(stem)-poster.jpg", "\(stem)-poster.png",
            "poster.jpg", "poster.png",
            "folder.jpg", "folder.png"
        ]
        let matchedBackdrop = backdropCandidates.compactMap { imgByName[$0] }.first

        let logoCandidates = ["\(stem)-clearlogo.png", "clearlogo.png", "logo.png"]
        let matchedLogo = logoCandidates.compactMap { imgByName[$0] }.first

        let posterCandidates = [
            "\(stem)-poster.jpg", "\(stem)-poster.png",
            "\(stem).jpg", "\(stem).png",
            "poster.jpg", "poster.png",
            "folder.jpg", "folder.png"
        ]
        let matchedPoster = posterCandidates.compactMap { imgByName[$0] }.first

        return CompanionEntries(
            nfo: matchedNFO,
            backdrop: matchedBackdrop,
            logo: matchedLogo,
            poster: matchedPoster
        )
    }

    /// 扫描同级文件夹下的外挂字幕文件（`.srt`/`.ass`/`.ssa`/`.vtt`/`.sub`/`.sup`）：
    /// 仅返回一份可信匹配。缺少同名文件时，按季集匹配，不把整目录当成候选。
    public static func findSubtitleEntries(for video: VFSEntry, in siblingEntries: [VFSEntry]) -> [VFSEntry] {
        Array(subtitleChoices(for: video, in: siblingEntries).prefix(1))
    }

    public static func subtitleChoices(for video: VFSEntry, in siblingEntries: [VFSEntry]) -> [VFSEntry] {
        let extensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup", "smi", "sami", "idx"]
        let names = Set(siblingEntries.filter { !$0.isDirectory }.map { $0.name.lowercased() })
        let subtitles = siblingEntries.filter {
            let file = $0.name.lowercased() as NSString
            if file.pathExtension == "idx" && !names.contains(file.deletingPathExtension + ".sub") { return false }
            if file.pathExtension == "sub" && names.contains(file.deletingPathExtension + ".idx") { return false }
            return !$0.isDirectory && !$0.name.hasPrefix(".") && extensions.contains(file.pathExtension)
        }
        let stem = (video.name as NSString).deletingPathExtension.lowercased()
        let episode = extractSeasonEpisode(from: video)
        let singleMovie = episode == nil && subtitles.count == 1 &&
            !siblingEntries.contains { !$0.isDirectory && $0.isPlayableVideo && $0.relativePath != video.relativePath }
        let videoTitle = TMDBMetadataCacheService.extractSearchQuery(from: video.name).title.lowercased()
        let candidates = subtitles.compactMap { sub -> (VFSEntry, Int)? in
            let name = (sub.name as NSString).deletingPathExtension.lowercased()
            let sameName = name == stem || [".", "_", " ", "-"].contains { name.hasPrefix(stem + $0) }
            let parsed = extractSeasonEpisode(from: sub)
            if let parsed {
                guard let episode, parsed.episode == episode.episode else { return nil }
                if TMDBMetadataCacheService.explicitSeason(in: sub.name) != nil,
                   let raw = extractSeasonEpisode(from: sub.name),
                   raw.season != episode.season && raw.season != extractSeasonEpisode(from: video.name)?.season {
                    return nil
                }
                if !sameName {
                    let title = TMDBMetadataCacheService.extractSearchQuery(from: sub.name).title.lowercased()
                    let bare = name.range(of: #"^(?:s\d{1,2}[._ -]?)?ep?\d{1,3}\b|^第\d+集|^\d{1,3}(?:[ ._-]|$)"#, options: .regularExpression) != nil
                    guard bare || videoTitle == title else { return nil }
                }
            }
            guard sameName || parsed != nil || singleMovie else { return nil }
            let chinese = name.range(of: #"(?:^|[._ -])(?:zh|zho|chi|chs|cht|sc|tc)(?:[._ -]|$)|中文|简体|繁体|双语"#, options: .regularExpression) != nil
            return (sub, (sameName ? 0 : 4) + (chinese ? 0 : 2) + (name == stem ? 0 : 1))
        }
        return candidates.sorted { a, b in
            a.1 == b.1 ? a.0.relativePath < b.0.relativePath : a.1 < b.1
        }.map { $0.0 }
    }

    public static func localSubtitle(for url: URL) async -> URL? {
        await localSubtitles(for: url).first
    }

    public static func localSubtitles(for url: URL) async -> [URL] {
        guard url.isFileURL else { return [] }
        return await Task.detached(priority: .utility) {
            let directory = url.deletingLastPathComponent()
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
            func entry(_ name: String) -> VFSEntry {
                VFSEntry(name: name, relativePath: directory.lastPathComponent + "/" + name, isDirectory: false, size: 0)
            }
            return subtitleChoices(for: entry(url.lastPathComponent), in: names.map(entry))
                .map { directory.appendingPathComponent($0.name) }
        }.value
    }

    // Skip technical subfolders without inheriting a season from another series.
    private static func seriesDirectory(_ entry: VFSEntry) -> NSString {
        var path = (entry.relativePath as NSString).deletingLastPathComponent as NSString
        while !path.lastPathComponent.isEmpty,
              path.lastPathComponent.range(of: #"(?i)^(?:[48]k|2160p|1080p|720p|hdr10?\+?|dolby[ .-]?vision|hevc|x26[45]|remux|web[ .-]?dl|蓝光|高清|超清|正片|视频)(?:[ ._-].*)?$"#, options: .regularExpression) != nil {
            path = path.deletingLastPathComponent as NSString
        }
        return path
    }

    public static func folderSeason(for entry: VFSEntry) -> Int? {
        let name = seriesDirectory(entry).lastPathComponent
        guard !name.isEmpty else { return nil }
        return TMDBMetadataCacheService.explicitSeason(in: name)
    }

    // A numbered chapter is a story arc, not a new season.
    static func storyEpisode(_ filename: String) -> (title: String, number: Int, tail: String)? {
        guard filename.contains("部"), filename.contains("第") else { return nil }
        let stem = (filename as NSString).deletingPathExtension as NSString
        let pattern = #"^(.+?)[\s._\-—]+([0-9]{2,3})[\s._\-—]+第\s*[一二三四五六七八九十百零两0-9]+\s*部[\s._\-—]*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: stem as String, range: NSRange(location: 0, length: stem.length)),
              let number = Int(stem.substring(with: m.range(at: 2))), number > 0 else { return nil }
        return (stem.substring(with: m.range(at: 1)), number, stem.substring(with: m.range(at: 3)))
    }

    /// Episode-only names need the series title from their enclosing directory.
    public static func metadataFilename(for entry: VFSEntry) -> String {
        if !entry.isDirectory, let arc = storyEpisode(entry.name) {
            return arc.title + String(format: ".S%02dE%02d.mkv", folderSeason(for: entry) ?? 1, arc.number)
        }
        guard !entry.isDirectory, let se = extractSeasonEpisode(from: entry),
              entry.name.range(of: #"(?i)^(?:S\d{1,2}[._ -]?)?EP?\d{1,3}\b|^第\d+集|^\d{1,3}(?:[ ._-]|$)|^\d{1,2}x\d{1,3}\b"#, options: .regularExpression) != nil else {
            return entry.name
        }
        let parent = seriesDirectory(entry)
        let folder = TMDBMetadataCacheService.normalizedSeasonName(parent.lastPathComponent)
        let prefix = folder.replacingOccurrences(
            of: #"(?i)(?:^|[ ._-]+|(?<=\p{Han}))(?:Season[ ._-]*\d{1,2}|S\d{1,2}|第\d+季)\b.*"#,
            with: "", options: .regularExpression)
        let title = prefix.isEmpty ? (parent.deletingLastPathComponent as NSString).lastPathComponent : prefix
        guard !title.isEmpty, title != "/" else { return entry.name }
        return title + String(format: ".S%02dE%02d.mkv", se.season, se.episode)
    }

    public static func extractSeasonEpisode(from entry: VFSEntry) -> (season: Int, episode: Int)? {
        let season = folderSeason(for: entry)
        if let parsed = extractSeasonEpisode(from: entry.name) {
            return (season ?? parsed.season, parsed.episode)
        }
        let stem = (entry.name as NSString).deletingPathExtension
        guard let season, let range = stem.range(of: #"^\d{1,3}(?=$|[ ._-])"#, options: .regularExpression),
              let n = Int(stem[range]), n > 0 else { return nil }
        return (season, n)
    }

    public static func extractSeasonEpisode(from filename: String) -> (season: Int, episode: Int)? {
        if let arc = storyEpisode(filename) { return (1, arc.number) }
        let stem = URL(fileURLWithPath: TMDBMetadataCacheService.normalizedSeasonName(filename)).deletingPathExtension().lastPathComponent
        let ns = stem as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        let sePatterns: [(String, Bool)] = [
            (#"(?i)(?:\b|(?<=\p{Han})|_)S(\d{1,2})\s*[.\-_ ]?EP?(\d{1,3})(?!\d)"#, true),
            (#"(?i)\b(\d{1,2})x(\d{1,3})\b"#, true),
            (#"第\s*(\d{1,2})\s*季\s*第\s*(\d{1,3})\s*[集话]"#, true),
            (#"第\s*(\d{1,3})\s*[集话]"#, false),
            (#"(?i)(?:^|[\s.\-_])EP?(\d{1,3})(?:$|[\s.\-_])"#, false)
        ]

        for (pattern, hasSeason) in sePatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: stem, range: fullRange) else { continue }
            if hasSeason, match.numberOfRanges >= 3 {
                let s = Int(ns.substring(with: match.range(at: 1))) ?? 1
                let e = Int(ns.substring(with: match.range(at: 2))) ?? 0
                if e > 0 { return (s, e) }
            } else if !hasSeason, match.numberOfRanges >= 2 {
                let e = Int(ns.substring(with: match.range(at: 1))) ?? 0
                if e > 0 { return (TMDBMetadataCacheService.explicitSeason(in: filename) ?? 1, e) }
            }
        }
        return nil
    }

    /// 当线上元数据未提供分集标题时，尝试从 `Show.S01E01.Episode.Title.2160p...` 提取干净分集标题。
    public static func extractEpisodeTitleFallback(from filename: String) -> String? {
        if let arc = storyEpisode(filename) {
            return extractEpisodeTitleFallback(from: "Show.S01E01." + arc.tail + ".mkv")
        }
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let ns = stem as NSString
        guard let seRegex = try? NSRegularExpression(pattern: #"(?i)S\d{1,2}E\d{1,3}"#),
              let match = seRegex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let afterIdx = match.range.location + match.range.length
        guard afterIdx < ns.length else { return nil }
        var tail = ns.substring(from: afterIdx)
        let cutoff = #"(?i)(?:^|[\s._-])(?:2160p|1080p|720p|4k|uhd|web-?dl|webrip|bluray|bdrip|remux|hdr10\+?|hdr|dovi|dv|hevc|x265|h\.?265|x264|h\.?264|10bit|dsnp|nf|amzn|atvp|ddp|aac|flac|atmos|truehd|dts)\b.*"#
        if let cutRegex = try? NSRegularExpression(pattern: cutoff) {
            let range = NSRange(tail.startIndex..., in: tail)
            tail = cutRegex.stringByReplacingMatches(in: tail, range: range, withTemplate: "")
        }
        let cleaned = tail
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—.")))
        return cleaned.isEmpty ? nil : cleaned
    }

    /// 将 ISO 日期（如 `2026-01-18` 或 `2024-09-18T00:00:00.000Z`）格式化为中文日期 `2026年1月18日`。
    public static func formatAirDate(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let datePart = String(raw.prefix(10))
        let parts = datePart.split(separator: "-")
        if parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) {
            return uiText("\(y)年\(m)月\(d)日", "\(y)-\(m)-\(d)")
        }
        return raw
    }
}

/// 1:1 对标 Infuse macOS 的影片详情页：
/// 顶部 `< 影片名` 导航栏 + 全宽 Hero 背景渐变（左下 Logo/标题、白色「播放」按钮、5 个操作图标；
/// 右下评分/时长/年份/分级/4K/DV/类型/简介/TMDB 徽章）+「演员和工作人员」横向列表 + 同目录海报墙 + 底部技术规格状态栏。
public struct VideoEntryDetailView: View {
    public let initialEntry: VFSEntry
    public let siblingEntries: [VFSEntry]
    public let sourceLabel: String
    public let folderTitle: String
    public let onBack: () -> Void
    public let onPlay: (VFSEntry) -> Void
    public let onLoadMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)?
    public let onLoadSiblingPoster: ((VFSEntry) async -> Data?)?
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?

    @State private var activeEntry: VFSEntry
    @State private var metadata: VideoEntryDetailMetadata?
    @State private var siblingPosters: [String: Data] = [:]
    @State private var episodeStills: [String: Data] = [:]
    @State private var isMarkedWatched = false
    @State private var isBookmarked = false
    @State private var isFavorited = false
    @State private var editingMetadataEntry: VFSEntry?
    @State private var metadataReloadToken: UInt64 = 0

    public init(
        entry: VFSEntry,
        siblingEntries: [VFSEntry],
        sourceLabel: String,
        folderTitle: String = uiText("影片"),
        onBack: @escaping () -> Void,
        onPlay: @escaping (VFSEntry) -> Void,
        onLoadMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil
    ) {
        self.initialEntry = entry
        self.siblingEntries = siblingEntries
        self.sourceLabel = sourceLabel
        self.folderTitle = folderTitle
        self.onBack = onBack
        self.onPlay = onPlay
        self.onLoadMetadata = onLoadMetadata
        self.onLoadSiblingPoster = onLoadSiblingPoster
        self.onLoadEpisodeStill = onLoadEpisodeStill
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
        _activeEntry = State(initialValue: entry)
    }

    private var parsed: VideoFilenameMetadataParser.Parsed {
        VideoFilenameMetadataParser.parse(filename: activeEntry.name)
    }

    private var displayTitle: String {
        metadata?.displayTitle ?? TMDBMetadataCacheService.extractSearchQuery(from: activeEntry.name).title
    }

    private var siblingVideos: [VFSEntry] {
        let videos = siblingEntries.filter { !$0.isDirectory && $0.isPlayableVideo }
        let hasEpisodes = videos.contains { VideoFilenameMetadataParser.extractSeasonEpisode(from: $0) != nil }
        guard hasEpisodes else { return videos }
        return videos.sorted { lhs, rhs in
            let lse = VideoFilenameMetadataParser.extractSeasonEpisode(from: lhs)
            let rse = VideoFilenameMetadataParser.extractSeasonEpisode(from: rhs)
            switch (lse, rse) {
            case let (l?, r?):
                if l.season != r.season { return l.season < r.season }
                if l.episode != r.episode { return l.episode < r.episode }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private var activeSeasonEpisode: (season: Int, episode: Int)? {
        guard let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: activeEntry) else { return nil }
        return (metadata?.matchedSeason ?? se.season, se.episode)
    }

    private var isTVSeasonMode: Bool {
        guard activeSeasonEpisode != nil else { return false }
        let epCount = siblingVideos.filter { VideoFilenameMetadataParser.extractSeasonEpisode(from: $0) != nil }.count
        return epCount >= 1 && (siblingVideos.count > 1 || !(metadata?.episodes.isEmpty ?? true))
    }

    private func episodeMetadata(for entry: VFSEntry) -> VideoEpisodeMetadata? {
        guard let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry),
              let eps = metadata?.episodes, !eps.isEmpty else {
            return nil
        }
        return eps.first(where: { $0.season == (metadata?.matchedSeason ?? se.season) && $0.episode == se.episode })
    }

    private func episodeDisplayTitle(for entry: VFSEntry) -> String {
        if let epMeta = episodeMetadata(for: entry), !epMeta.title.isEmpty {
            return epMeta.title
        }
        if let fallback = VideoFilenameMetadataParser.extractEpisodeTitleFallback(from: entry.name) {
            return fallback
        }
        if let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) {
            return uiText("第 \(se.episode) 集", "Episode \(se.episode)")
        }
        return TMDBMetadataCacheService.extractSearchQuery(from: entry.name).title
    }

    private var activeEpisodeMetadata: VideoEpisodeMetadata? {
        episodeMetadata(for: activeEntry)
    }

    private var activeEpisodeHeading: String? {
        guard isTVSeasonMode, let se = activeSeasonEpisode else { return nil }
        let epTitle = episodeDisplayTitle(for: activeEntry)
        if epTitle == uiText("第 \(se.episode) 集", "Episode \(se.episode)") {
            return uiText("第 \(se.season) 季 · 第 \(se.episode) 集", "Season \(se.season) · Episode \(se.episode)")
        }
        return uiText("第 \(se.season) 季 · 第 \(se.episode) 集 - \(epTitle)", "Season \(se.season) · Episode \(se.episode) - \(epTitle)")
    }

    private var bottomTechSpecString: String {
        var parts: [String] = []
        if let codec = parsed.codec {
            parts.append(codec)
        } else if let fmt = parsed.format {
            parts.append(fmt)
        }
        let videoTag = [parsed.resolution, parsed.hdrTag].compactMap { $0 }.joined(separator: " ")
        if !videoTag.isEmpty {
            parts.append("(\(videoTag))")
        }
        if let audio = parsed.audioTag {
            parts.append(audio)
        }
        if parts.isEmpty, activeEntry.size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(min(activeEntry.size, UInt64(Int64.max))), countStyle: .file))
        }
        return parts.joined(separator: "   ")
    }

    #if os(iOS)
    @State private var expanded = false
    @State private var information = false

    private func phoneIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 19, weight: .semibold))
            .frame(width: 46, height: 46).background(.ultraThinMaterial, in: Circle())
    }

    private var phoneActions: some View {
        HStack(spacing: 14) {
            Button { isMarkedWatched.toggle() } label: { phoneIcon(isMarkedWatched ? "eye.fill" : "eye") }.accessibilityLabel(uiText("已观看"))
            Button { isBookmarked.toggle() } label: { phoneIcon(isBookmarked ? "bookmark.fill" : "bookmark") }.accessibilityLabel(uiText("待看"))
            Button { information = true } label: { phoneIcon("film") }.accessibilityLabel(uiText("媒体信息"))
            Button { isFavorited.toggle() } label: { phoneIcon(isFavorited ? "star.fill" : "star") }.accessibilityLabel(uiText("收藏"))
        }
        .alert(uiText("媒体信息"), isPresented: $information) {
            Button(uiText("完成"), role: .cancel) {}
        } message: { Text([activeEntry.name, sourceLabel, bottomTechSpecString].joined(separator: "\n")) }
    }

    private var phoneHeader: some View {
        HStack {
            Button(action: onBack) { phoneIcon("chevron.left") }.accessibilityLabel(uiText("返回"))
            Spacer()
            Menu {
                Button(uiText("媒体信息")) { information = true }
                if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                    Button(uiText("修改元数据")) { editingMetadataEntry = activeEntry }
                }
                if let onInvalidateMetadata {
                    Button(uiText("重新刮削")) {
                        let item = activeEntry
                        Task {
                            await onInvalidateMetadata(item)
                            siblingPosters.removeValue(forKey: item.relativePath)
                            metadataReloadToken &+= 1
                        }
                    }
                }
            } label: { phoneIcon("ellipsis") }.accessibilityLabel(uiText("更多"))
        }.padding(.horizontal, 18).padding(.top, 6)
    }

    private var phoneInfo: some View {
        let date = VideoFilenameMetadataParser.formatAirDate(activeEpisodeMetadata?.airDate) ?? metadata?.year ?? parsed.year
        let specs = [activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText, date, metadata?.contentRating, parsed.resolution, parsed.hdrTag].compactMap { $0 }
        let overview = activeEpisodeMetadata?.overview ?? metadata?.overview ?? ""
        return VStack(spacing: 12) {
            if let heading = activeEpisodeHeading { Text(heading).font(.headline) }
            if !specs.isEmpty { Text(specs.joined(separator: "   ")).font(.subheadline).foregroundStyle(.white.opacity(0.72)) }
            if let genres = metadata?.genres, !genres.isEmpty { Text(genres.joined(separator: uiText("、", ", "))).foregroundStyle(.white.opacity(0.72)).font(.subheadline) }
            Button { onPlay(activeEntry) } label: {
                Label(uiText("播放"), systemImage: "play.fill").font(.headline)
                    .frame(maxWidth: 320, minHeight: 48).background(.white.opacity(0.88), in: Capsule()).foregroundStyle(.black)
            }
            phoneActions
            if !overview.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(overview).lineSpacing(3).lineLimit(expanded ? nil : 4).fixedSize(horizontal: false, vertical: true)
                    if overview.count > 80 { Button(expanded ? uiText("收起") : uiText("更多")) { expanded.toggle() }.foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            }
            if let rating = metadata?.rating {
                Label(rating, systemImage: "star.fill").font(.subheadline.bold()).foregroundStyle(.orange)
            }
        }.multilineTextAlignment(.center).padding(.horizontal, 18)
    }

    private var phoneDetail: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = min(width * 1.02, max(240, geo.size.height * 0.56))
            ScrollView {
                VStack(spacing: 18) {
                    Color.black.frame(width: width, height: height)
                        .overlay {
                            if let data = metadata?.backdropData ?? metadata?.posterData, let picture = decodeImage(from: data) {
                                picture.resizable().scaledToFill()
                            } else { heroBackdrop }
                        }.clipped()
                        .overlay(LinearGradient(colors: [.black.opacity(0.26), .clear, .clear, .black], startPoint: .top, endPoint: .bottom))
                        .overlay(alignment: .bottom) {
                            MediaTitleLabel(title: displayTitle, hero: true, centered: true)
                                .padding(.horizontal, 20)
                        }
                    phoneInfo
                    if isTVSeasonMode { tvSeasonEpisodesStrip }
                    castSection
                    if !isTVSeasonMode { movieSiblingPostersStrip }
                }.frame(width: width).padding(.bottom, 32)
            }.ignoresSafeArea(edges: .top)
            .overlay(alignment: .top) { phoneHeader }
            .onChange(of: activeEntry.relativePath) { _, _ in expanded = false }
        }
        .background(Color.black.ignoresSafeArea())
        .buttonStyle(.plain).foregroundStyle(.white).preferredColorScheme(.dark)
        .toolbar(.hidden, for: .navigationBar, .tabBar)
    }
    #endif

    public var body: some View {
        Group {
            #if os(iOS)
            phoneDetail
            #else
            desktopDetail
            #endif
        }
        .task(id: "\(activeEntry.relativePath)#\(metadataReloadToken)") {
            guard let loader = onLoadMetadata else { return }
            let loaded = await loader(activeEntry, siblingEntries)
            guard !Task.isCancelled else { return }
            metadata = loaded
        }
        .sheet(item: $editingMetadataEntry) { targetEntry in
            MetadataMatchEditorSheet(
                entry: targetEntry,
                onSearch: { keyword, filter in
                    await onSearchMetadataCandidates?(keyword, filter) ?? MetadataSearchReport(items: [], message: uiText("搜索不可用"))
                },
                onSelectCandidate: { candidate in
                    let updated = await onApplyMetadataCandidate?(candidate, targetEntry)
                    if let updated {
                        if let poster = updated.posterData ?? updated.backdropData {
                            siblingPosters[targetEntry.relativePath] = poster
                        }
                        episodeStills.removeAll()
                        if targetEntry.relativePath == activeEntry.relativePath || isTVSeasonMode {
                            metadata = updated
                        }
                    }
                    guard updated != nil else { return false }
                    editingMetadataEntry = nil
                    return true
                },
                onCancel: {
                    editingMetadataEntry = nil
                }
            )
        }
    }

    private var desktopDetail: some View {
        VStack(spacing: 0) {
            // 1. 顶部导航栏：左 `< 影片名`，右 书签 + 更多
            HStack(spacing: 12) {
                Button(action: onBack) {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Text(metadata?.originalTitle ?? displayTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                HStack(spacing: 16) {
                    Button {
                        isBookmarked.toggle()
                    } label: {
                        Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isBookmarked ? .orange : .white.opacity(0.7))
                    }
                    .buttonStyle(.plain)

                    Menu {
                        Button(uiText("立即播放")) { onPlay(activeEntry) }
                        if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                            Button(uiText("修改元数据 / 重新匹配…")) {
                                editingMetadataEntry = activeEntry
                            }
                        }
                        if let onInvalidateMetadata {
                            Button(uiText("清除缓存并重新刮削")) {
                                Task {
                                    await onInvalidateMetadata(activeEntry)
                                    siblingPosters.removeValue(forKey: activeEntry.relativePath)
                                    metadataReloadToken &+= 1
                                }
                            }
                        }
                        Divider()
                        Button(isMarkedWatched ? uiText("标记为未观看") : uiText("标记为已观看")) { isMarkedWatched.toggle() }
                        Button(isFavorited ? uiText("取消收藏") : uiText("加入收藏")) { isFavorited.toggle() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .menuStyle(.borderlessButton)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Color(white: 0.08))
            .overlay(alignment: .bottom) {
                Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
            }

            // 中间滚动内容：Hero + 演员和工作人员 + 同目录横向海报墙
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    // 2. 全宽 Hero 区域
                    ZStack(alignment: .bottomLeading) {
                        heroBackdrop
                            .frame(height: 430)
                            .frame(maxWidth: .infinity)
                            .clipped()

                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: Color(white: 0.08).opacity(0.35), location: 0.55),
                                .init(color: Color(white: 0.08).opacity(0.92), location: 0.85),
                                .init(color: Color(white: 0.08), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        HStack(alignment: .bottom, spacing: 28) {
                            // 左下：Logo/标题 + 白色「播放」大按钮 + 5 个深灰圆角动作按钮
                            VStack(alignment: .leading, spacing: 12) {
                                MediaTitleLabel(title: displayTitle, hero: true)
                                    .foregroundStyle(.white).shadow(radius: 5)
                                    .frame(maxWidth: 260, alignment: .leading)

                                Button {
                                    onPlay(activeEntry)
                                } label: {
                                    Text(uiText("播放"))
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.black)
                                        .frame(width: 224, height: 38)
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)

                                // Infuse 同款 5 个快捷动作图标按钮
                                HStack(spacing: 7) {
                                    infuseActionButton(
                                        systemImage: isMarkedWatched ? "eye.fill" : "eye",
                                        isActive: isMarkedWatched,
                                        helpText: isMarkedWatched ? uiText("标记为未观看") : uiText("标记为已观看")
                                    ) {
                                        isMarkedWatched.toggle()
                                    }
                                    infuseActionButton(
                                        systemImage: "arrow.down.to.line",
                                        isActive: false,
                                        helpText: uiText("离线缓存")
                                    ) {}
                                    infuseActionButton(
                                        systemImage: isBookmarked ? "bookmark.fill" : "bookmark",
                                        isActive: isBookmarked,
                                        helpText: uiText("待看清单")
                                    ) {
                                        isBookmarked.toggle()
                                    }
                                    infuseActionButton(
                                        systemImage: "film",
                                        isActive: false,
                                        helpText: uiText("媒体信息")
                                    ) {}
                                    infuseActionButton(
                                        systemImage: isFavorited ? "star.fill" : "star",
                                        isActive: isFavorited,
                                        helpText: uiText("收藏")
                                    ) {
                                        isFavorited.toggle()
                                    }
                                }
                            }
                            .frame(width: 224, alignment: .leading)

                            // 右下：电视剧分集标题（剧集模式）+ 元数据规格行 + 分集/剧集简介 + TMDB 评分徽章
                            VStack(alignment: .leading, spacing: 9) {
                                if let heading = activeEpisodeHeading {
                                    Text(heading)
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.96))
                                        .lineLimit(1)
                                }

                                HStack(spacing: 10) {
                                    if let rating = metadata?.rating {
                                        HStack(spacing: 3) {
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 10))
                                            Text(rating)
                                        }
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.78))
                                    }
                                    if let runtime = activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText {
                                        Text(runtime)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.75))
                                    }
                                    if let dateText = VideoFilenameMetadataParser.formatAirDate(activeEpisodeMetadata?.airDate)
                                        ?? metadata?.year ?? parsed.year {
                                        Text(dateText)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.75))
                                    }
                                    if let mpaa = metadata?.contentRating {
                                        outlinedSpecTag(mpaa)
                                    }
                                    if let res = parsed.resolution {
                                        Text(res)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.82))
                                    }
                                    if let hdr = parsed.hdrTag {
                                        Text(hdr)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.82))
                                    }
                                    if let genres = metadata?.genres, !genres.isEmpty {
                                        Text(genres.joined(separator: uiText("，", ", ")))
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.72))
                                            .lineLimit(1)
                                    } else if let fmt = parsed.format {
                                        Text(fmt)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.72))
                                    }
                                }

                                let effectiveOverview = (activeEpisodeMetadata?.overview?.isEmpty == false ? activeEpisodeMetadata?.overview : nil)
                                    ?? metadata?.overview
                                if let overview = effectiveOverview, !overview.isEmpty {
                                    Text(overview)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.white.opacity(0.88))
                                        .lineSpacing(3)
                                        .lineLimit(3)
                                } else {
                                    Text(uiText("点击左侧「播放」开始观看。支持同目录 .nfo 简介、演员表与背景图自动读取。"))
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.white.opacity(0.68))
                                        .lineLimit(2)
                                }

                                // TMDB 评分徽章行（有评分时展示）
                                if let rating = metadata?.rating {
                                    HStack(spacing: 14) {
                                        HStack(spacing: 6) {
                                            Text("TMDB")
                                                .font(.system(size: 8.5, weight: .heavy, design: .rounded))
                                                .foregroundStyle(Color(red: 0.25, green: 0.85, blue: 0.78))
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 2)
                                                .background(Color(red: 0.08, green: 0.24, blue: 0.30), in: RoundedRectangle(cornerRadius: 3))
                                            Text(rating)
                                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.85))
                                        }
                                    }
                                    .padding(.top, 2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 22)
                    }

                    // 3 & 4. 对齐 Infuse 布局：
                    // - 电视剧模式：先展示「第 X 季」16:9 横版分集剧照条，再展示「演员和工作人员」
                    // - 电影模式：先展示「演员和工作人员」，再展示同目录 2:3 竖版海报墙
                    if isTVSeasonMode {
                        tvSeasonEpisodesStrip
                        castSection
                            .padding(.bottom, 24)
                    } else {
                        castSection
                        movieSiblingPostersStrip
                    }
                }
            }

            // 5. 底部技术规格状态栏（左文件名、中「在 <源> 上」、右编码与音轨规格）
            HStack(spacing: 12) {
                Text(activeEntry.name)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Text(uiText("在 \(sourceLabel) 上", "On \(sourceLabel)"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)

                Spacer()

                Text(bottomTechSpecString)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .frame(height: 30)
            .background(Color(white: 0.06))
            .overlay(alignment: .top) {
                Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
            }
        }
        .background(Color(white: 0.08))
    }

    @ViewBuilder
    private var castSection: some View {
        if let cast = metadata?.cast, !cast.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(uiText("演员和工作人员"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 24)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(cast) { person in
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color(white: 0.24))
                                    .frame(width: 68, height: 68)
                                    .overlay {
                                        Image(systemName: castPlaceholderIcon(for: person.kind))
                                            .font(.system(size: 28, weight: .light))
                                            .foregroundStyle(Color(white: 0.55))
                                    }

                                    #if os(iOS)
                                    .overlay {
                                        if let path = person.profilePath, path.hasPrefix("/") {
                                            AsyncImage(url: URL(string: "https://image.tmdb.org/t/p/w185" + path)) { phase in
                                                if let image = phase.image { image.resizable().scaledToFill() }
                                            }.frame(width: 68, height: 68).clipShape(RoundedRectangle(cornerRadius: 12))
                                        }
                                    }
                                    #endif
                                Text(person.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(2)

                                Text(uiText(person.role))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.5))
                                    .lineLimit(2)
                            }
                            .frame(width: 68, alignment: .topLeading)
                        }
                    }
                    .padding(.horizontal, 24)
                }
            }
        }
    }

    @ViewBuilder
    private var tvSeasonEpisodesStrip: some View {
        let episodes = siblingVideos
        if !episodes.isEmpty {
            EpisodeCarousel(season: activeSeasonEpisode?.season ?? 1, episodes: episodes,
                            selected: activeEntry.relativePath) { item in
                let isSelected = (item.relativePath == activeEntry.relativePath)
                let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: item)
                let epNum = se?.episode ?? 0
                let epMeta = episodeMetadata(for: item)
                let epTitle = episodeDisplayTitle(for: item)
                let cardLabel = epNum > 0 ? "\(epNum). \(epTitle)" : epTitle

                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let stillData = episodeStills[item.relativePath] ?? metadata?.backdropData,
                               let img = decodeImage(from: stillData) {
                                img
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                LinearGradient(
                                    colors: [Color(white: 0.22), Color(white: 0.13)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                .overlay {
                                    Image(systemName: "play.rectangle")
                                        .font(.title2)
                                        .foregroundStyle(.white.opacity(0.35))
                                }
                            }
                        }
                        .frame(width: EpisodePaging.card, height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(isSelected ? Color.orange : Color.white.opacity(0.1), lineWidth: isSelected ? 2 : 0.6)
                        )

                        if !(isSelected && isMarkedWatched) {
                            Path { path in
                                path.move(to: CGPoint(x: 0, y: 0))
                                path.addLine(to: CGPoint(x: 16, y: 0))
                                path.addLine(to: CGPoint(x: 16, y: 16))
                                path.closeSubpath()
                            }
                            .fill(Color.orange)
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            .padding(2)
                        }
                    }

                    Text(cardLabel)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(.white.opacity(isSelected ? 0.96 : 0.84))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(width: EpisodePaging.card, alignment: .topLeading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    activeEntry = item
                    onPlay(item)
                }
                .onTapGesture(count: 1) {
                    activeEntry = item
                }
                .contextMenu {
                    Button(uiText("立即播放")) {
                        activeEntry = item
                        onPlay(item)
                    }
                    if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                        Button {
                            editingMetadataEntry = item
                        } label: {
                            Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
                        }
                    }
                    if let onInvalidateMetadata {
                        Button {
                            Task {
                                await onInvalidateMetadata(item)
                                episodeStills.removeAll()
                                siblingPosters.removeValue(forKey: item.relativePath)
                                metadataReloadToken &+= 1
                            }
                        } label: {
                            Label(uiText("清除缓存并重新刮削"), systemImage: "arrow.clockwise")
                        }
                    }
                }
                .task(id: "\(item.relativePath)#\(epMeta?.stillURLString ?? "")#\(metadataReloadToken)") {
                    guard episodeStills[item.relativePath] == nil,
                          let loader = onLoadEpisodeStill,
                          let se else { return }
                    if let data = await loader(item, epMeta?.season ?? se.season, se.episode, epMeta?.stillURLString) {
                        episodeStills[item.relativePath] = data
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var movieSiblingPostersStrip: some View {
        if !siblingVideos.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(folderTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 24)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(siblingVideos) { item in
                            let isSelected = (item.relativePath == activeEntry.relativePath)
                            let itemParsed = VideoFilenameMetadataParser.parse(filename: item.name)
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    Group {
                                        if let posterData = (isSelected
                                                             ? (metadata?.posterData ?? siblingPosters[item.relativePath] ?? metadata?.backdropData)
                                                             : siblingPosters[item.relativePath]),
                                           let img = decodeImage(from: posterData) {
                                            img
                                                .resizable()
                                                .scaledToFill()
                                        } else {
                                            LinearGradient(
                                                colors: [Color(white: 0.20), Color(white: 0.13)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                            .overlay {
                                                VStack(spacing: 6) {
                                                    Image(systemName: "film")
                                                        .font(.title2)
                                                        .foregroundStyle(.white.opacity(0.35))
                                                    if let res = itemParsed.resolution {
                                                        Text(res)
                                                            .font(.caption2.monospaced().weight(.semibold))
                                                            .foregroundStyle(.white.opacity(0.55))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    .frame(width: 108, height: 162)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isSelected ? Color.orange : Color.white.opacity(0.1), lineWidth: isSelected ? 2 : 0.6)
                                    )

                                    if !(isSelected && isMarkedWatched) {
                                        Path { path in
                                            path.move(to: CGPoint(x: 0, y: 0))
                                            path.addLine(to: CGPoint(x: 16, y: 0))
                                            path.addLine(to: CGPoint(x: 16, y: 16))
                                            path.closeSubpath()
                                        }
                                        .fill(Color.orange)
                                        .frame(width: 16, height: 16)
                                        .clipShape(RoundedRectangle(cornerRadius: 2))
                                        .padding(2)
                                    }
                                }

                                Text(isSelected ? displayTitle : TMDBMetadataCacheService.extractSearchQuery(from: item.name).title)
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : 0.82))
                                    .lineLimit(2)

                                if let yr = (isSelected ? (metadata?.year ?? itemParsed.year) : itemParsed.year) {
                                    Text(yr)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.white.opacity(0.48))
                                }
                            }
                            .frame(width: 108, alignment: .topLeading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                activeEntry = item
                            }
                            .contextMenu {
                                if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                                    Button {
                                        editingMetadataEntry = item
                                    } label: {
                                        Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
                                    }
                                }
                                if let onInvalidateMetadata {
                                    Button {
                                        Task {
                                            await onInvalidateMetadata(item)
                                            siblingPosters.removeValue(forKey: item.relativePath)
                                            if item.relativePath == activeEntry.relativePath {
                                                metadataReloadToken &+= 1
                                            } else if let loader = onLoadSiblingPoster,
                                                      let data = await loader(item) {
                                                siblingPosters[item.relativePath] = data
                                            }
                                        }
                                    } label: {
                                        Label(uiText("清除缓存并重新刮削"), systemImage: "arrow.clockwise")
                                    }
                                }
                            }
                            .task(id: item.relativePath) {
                                guard siblingPosters[item.relativePath] == nil,
                                      let loader = onLoadSiblingPoster else { return }
                                if let data = await loader(item) {
                                    siblingPosters[item.relativePath] = data
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                }
            }
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var heroBackdrop: some View {
        if let data = metadata?.backdropData, let img = decodeImage(from: data) {
            img
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.14, green: 0.18, blue: 0.28),
                        Color(red: 0.09, green: 0.10, blue: 0.15),
                        Color(white: 0.08)
                    ],
                    startPoint: .topTrailing,
                    endPoint: .bottomLeading
                )
                Image(systemName: "film.stack")
                    .font(.system(size: 80, weight: .ultraLight))
                    .foregroundStyle(.white.opacity(0.08))
            }
        }
    }

    private func infuseActionButton(
        systemImage: String,
        isActive: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isActive ? Color.orange : Color.white.opacity(0.88))
                .frame(width: 39, height: 34)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private func outlinedSpecTag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(.white.opacity(0.38), lineWidth: 0.8)
            )
    }

    private func castPlaceholderIcon(for kind: VideoCastMember.Kind) -> String {
        switch kind {
        case .actor: return "person"
        case .director: return "clapperboard"
        case .writer: return "doc.text"
        }
    }

    private func decodeImage(from data: Data) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }
}

/// 右键「修改元数据 / 重新匹配…」弹窗：允许用户手动输入片名搜索并覆盖指定影片/文件夹的刮削数据源。
public struct MetadataMatchEditorSheet: View {
    public let entry: VFSEntry
    public let onSearch: (String, String) async -> MetadataSearchReport
    public let onSelectCandidate: (MetadataSearchCandidate) async -> Bool
    public let onCancel: () -> Void

    @State private var searchKeyword: String
    @State private var mediaTypeFilter: String = "all"
    @State private var candidates: [MetadataSearchCandidate] = []
    @State private var isSearching = false
    @State private var applyFailed = false
    @State private var isApplying = false
    @State private var hasSearchedOnce = false
    @State private var notice = ""
    @State private var report: MetadataSearchReport?
    @State private var show: MetadataSearchCandidate?
    @State private var options: [MetadataSearchCandidate] = []
    @State private var customSeason = ""

    private var detectedSeason: Int? {
        VideoFilenameMetadataParser.folderSeason(for: entry) ?? TMDBMetadataCacheService.explicitSeason(in: entry.name)
    }

    private func choose(_ item: MetadataSearchCandidate) {
        if item.isTV && item.season == nil {
            show = item
            customSeason = detectedSeason.map(String.init) ?? ""
            options = []
            isSearching = true
            searchTask = Task {
                let rows = await report?.seasons?(item) ?? []
                guard !Task.isCancelled else { return }
                options = rows
                isSearching = false
            }
        } else {
            isApplying = true
            Task {
                applyFailed = !(await onSelectCandidate(item))
                isApplying = false
            }
        }
    }
    @State private var searchTask: Task<Void, Never>?
    @State private var manual = false
    @State private var title = ""
    @State private var year = ""
    @State private var synopsis = ""
    @State private var poster = ""
    @State private var series = false

    public init(
        entry: VFSEntry,
        onSearch: @escaping (String, String) async -> MetadataSearchReport,
        onSelectCandidate: @escaping (MetadataSearchCandidate) async -> Bool,
        onCancel: @escaping () -> Void
    ) {
        self.entry = entry
        self.onSearch = onSearch
        self.onSelectCandidate = onSelectCandidate
        self.onCancel = onCancel
        let filename = entry.isDirectory ? entry.name + ".mkv" : VideoFilenameMetadataParser.metadataFilename(for: entry)
        let query = TMDBMetadataCacheService.extractSearchQuery(from: filename)
        _searchKeyword = State(initialValue: query.title)
        _mediaTypeFilter = State(initialValue: query.isTV ? "tv" : "all")
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(uiText("原始名称：\(entry.name)", "Original name: \(entry.name)"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let show {
                        Button(uiText("返回搜索结果")) {
                            searchTask?.cancel()
                            isSearching = false
                            self.show = nil
                            applyFailed = false
                        }.disabled(isApplying)
                        Text(show.title + uiText(" · 选择季度")).font(.headline)
                        HStack {
                            TextField(uiText("季号"), text: $customSeason).adaptiveTextFieldStyle().frame(width: 80)
                            Button(uiText("按季号匹配")) {
                                var row = show
                                row.season = Int(customSeason)
                                choose(row)
                            }.disabled(isApplying || isSearching || !(0...9999).contains(Int(customSeason) ?? -1))
                        }
                    } else if !manual {
                        TextField(uiText("片名、tmdb:1399 或 tt0944947"), text: $searchKeyword)
                            .adaptiveTextFieldStyle()
                            .onSubmit { triggerSearch() }

                        HStack {
                            Picker(uiText("类型"), selection: $mediaTypeFilter) {
                                Text(uiText("全部")).tag("all")
                                Text(uiText("电影")).tag("movie")
                                Text(uiText("剧集")).tag("tv")
                            }
                            .frame(width: 110)

                            Button(uiText("搜索")) {
                                triggerSearch()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isSearching || searchKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Spacer()
                            Button(uiText("手动填写")) {
                                searchTask?.cancel()
                                isSearching = false
                                applyFailed = false
                                title = searchKeyword
                                series = mediaTypeFilter == "tv"
                                manual = true
                            }
                        }
                        if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.orange) }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                Divider()

                if applyFailed {
                    Text(manual ? uiText("保存失败，请检查海报是否为可访问的 HTTPS 图片，或留空重试。") : uiText("未能保存匹配，原选择已保留。请检查网络和数据源后重试。"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if manual && !isApplying {
                    Form {
                        TextField(uiText("片名"), text: $title)
                        Toggle(uiText("电视剧"), isOn: $series)
                        TextField(uiText("年份（可选）"), text: $year)
                        TextField(uiText("简介（可选）"), text: $synopsis)
                        TextField(uiText("海报 HTTPS 图片链接（可选）"), text: $poster)
                        Button(uiText("保存到本机")) {
                            let link = poster.trimmingCharacters(in: .whitespacesAndNewlines)
                            let item = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString,
                                mediaType: series ? "tv" : "movie", title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                year: year.isEmpty ? nil : year, overview: synopsis.isEmpty ? nil : synopsis,
                                posterURLString: link.isEmpty ? nil : link)
                            Task {
                                isApplying = true
                                applyFailed = !(await onSelectCandidate(item))
                                isApplying = false
                            }
                        }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                   (!year.isEmpty && year.range(of: #"^[0-9]{4}$"#, options: .regularExpression) == nil))
                        Button(uiText("返回搜索")) { manual = false; applyFailed = false }
                    }
                } else if isSearching || isApplying {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(isApplying ? uiText("正在拉取高清海报、背景图与演职员表并写入缓存…") : uiText("正在搜索影视数据源…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if show != nil {
                    if options.isEmpty {
                        Text(uiText("未获取到季度列表，可手动输入季号。0 代表特别篇。")).foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        List(options) { item in
                            Button { choose(item) } label: {
                                HStack {
                                    if let poster = item.posterURLString {
                                        AsyncImage(url: URL(string: poster)) { image in
                                            image.resizable().scaledToFill()
                                        } placeholder: { Color.secondary.opacity(0.15) }
                                        .frame(width: 40, height: 60).clipped()
                                    }
                                    Text(item.season == 0 ? uiText("特别篇") : uiText("第 \(item.season ?? 1) 季", "Season \(item.season ?? 1)")).bold()
                                    if let year = item.year { Text(year).foregroundStyle(.secondary) }
                                    if let count = item.overview { Text(count).foregroundStyle(.secondary) }
                                    Spacer()
                                    if item.season == detectedSeason { Text(uiText("推荐")).foregroundStyle(.orange) }
                                }.contentShape(Rectangle())
                            }
                        }
                    }
                } else if candidates.isEmpty {
                    ContentUnavailableView(
                        hasSearchedOnce ? (notice.isEmpty ? uiText("未找到匹配结果") : uiText("搜索未完成")) : uiText("输入片名开始搜索"),
                        systemImage: "magnifyingglass",
                        description: Text(hasSearchedOnce ? uiText("可换用原名、别名或 IMDb 编号，也可手动填写。") : uiText("手动选择会保存在本机，清除海报缓存后仍然有效。"))
                    )
                } else {
                    List(candidates) { item in
                        Button {
                            var match = item
                            if item.isTV { match.season = detectedSeason }
                            choose(match)
                        } label: {
                            HStack(spacing: 12) {
                                Group {
                                    if let urlStr = item.posterURLString, let url = URL(string: urlStr) {
                                        AsyncImage(url: url) { phase in
                                            if let img = phase.image {
                                                img.resizable().scaledToFill()
                                            } else {
                                                Color.secondary.opacity(0.18)
                                            }
                                        }
                                    } else {
                                        Color.secondary.opacity(0.18)
                                            .overlay {
                                                Image(systemName: "film")
                                                    .foregroundStyle(.secondary)
                                            }
                                    }
                                }
                                .frame(width: 44, height: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(item.title)
                                            .font(.headline)
                                            .lineLimit(1)
                                        if let year = item.year, !year.isEmpty {
                                            Text(year)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(item.isTV ? (detectedSeason.map { uiText("第 \($0) 季", "Season \($0)") } ?? uiText("选季 ›")) : uiText("电影"))
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.regularMaterial, in: Capsule())
                                    }
                                    Text(uiText(item.provider.rawValue) + " " + item.remoteId)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                    if let overview = item.overview, !overview.isEmpty {
                                        Text(overview)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if item.isTV, detectedSeason != nil {
                            Button(uiText("改选其他季度")) { choose(item) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            .navigationTitle(uiText("修改元数据 / 重新匹配"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("取消"), action: onCancel)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 460)
        #endif
        .onDisappear { searchTask?.cancel() }
        .task {
            triggerSearch()
        }
    }

    private func triggerSearch() {
        let kw = searchKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return }
        searchTask?.cancel()
        notice = ""
        searchTask = Task {
            applyFailed = false
            isSearching = true
            hasSearchedOnce = true
            let report = await onSearch(kw, mediaTypeFilter)
            guard !Task.isCancelled else { return }
            self.report = report
            candidates = report.items
            notice = report.message
            isSearching = false
        }
    }
}
