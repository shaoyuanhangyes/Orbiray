import CorePlayer
import Foundation
import ImageIO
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
    public let showIdentity: String?

    public var id: String { "s\(season)e\(episode)" }

    public init(
        season: Int,
        episode: Int,
        title: String,
        overview: String? = nil,
        airDate: String? = nil,
        runtimeText: String? = nil,
        stillURLString: String? = nil,
        showIdentity: String? = nil
    ) {
        self.season = season
        self.episode = episode
        self.title = title
        self.overview = overview
        self.airDate = airDate
        self.runtimeText = runtimeText
        self.stillURLString = stillURLString
        self.showIdentity = showIdentity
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
    public let mediaType: String?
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
        episodes: [VideoEpisodeMetadata] = [], matchedSeason: Int? = nil,
        mediaType: String? = nil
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
        self.mediaType = mediaType
        self.episodes = episodes
    }
}

/// 文件名轻量解析器：从视频文件名提取可读标题、年份、分辨率、HDR、编码、音轨与多版本/剪辑版标签，并解析 `.nfo` XML。
public enum VideoFilenameMetadataParser {
    public struct Parsed: Equatable, Sendable {
        public let cleanTitle: String
        public let year: String?
        public let resolution: String?
        public let hdrTag: String?
        public let codec: String?
        public let audioTag: String?
        public let format: String?
        public let sourceTag: String?
        public let editionTag: String?
        public let editionCanonicalKey: String?
        public let partNumber: Int?
        public let partTag: String?

        public init(
            cleanTitle: String,
            year: String?,
            resolution: String?,
            hdrTag: String?,
            codec: String?,
            audioTag: String?,
            format: String?,
            sourceTag: String? = nil,
            editionTag: String? = nil,
            editionCanonicalKey: String? = nil,
            partNumber: Int? = nil,
            partTag: String? = nil
        ) {
            self.cleanTitle = cleanTitle
            self.year = year
            self.resolution = resolution
            self.hdrTag = hdrTag
            self.codec = codec
            self.audioTag = audioTag
            self.format = format
            self.sourceTag = sourceTag
            self.editionTag = editionTag
            self.editionCanonicalKey = editionCanonicalKey
            self.partNumber = partNumber
            self.partTag = partTag
        }
    }

    public struct MediaVersionDescriptor: Identifiable, Equatable, Sendable {
        public var id: String { entry.relativePath }
        public let entry: VFSEntry
        public let shortBadge: String
        public let menuTitle: String
        public let menuSubtitle: String
        public let editionCanonicalKey: String?
        public let partNumber: Int?
        public let qualityScore: Int
    }

    private static let yearRegex = try? NSRegularExpression(pattern: #"(?:^|[\s.\-_(\[])((?:19|20)\d{2})(?:$|[\s.\-_)\]])"#)
    private static let explicitEditionRegex = try? NSRegularExpression(pattern: #"(?i)\{edition-([^\}]+)\}"#)
    private static let explicitDiscPartRegex = try? NSRegularExpression(pattern: #"(?i)(?:^|[\s.\-_(\[])(cd|disc|disk|dvd)[ ._-]?(\d{1,2})(?:$|[\s.\-_)\]])"#)
    private static let trailingPartRegex = try? NSRegularExpression(pattern: #"(?i)(?:(?:19|20)\d{2}|s\d{1,2}e\d{1,3}|2160p|1080[pi]|720p|4k|uhd|bluray|bdrip|remux|web[ .-]?dl)[\s.\-_)\]]+(?:part|pt)[ ._-]?(\d{1,2})(?:$|[\s.\-_)\]])"#)
    private static let editionPatterns: [(regex: NSRegularExpression, key: String, zh: String, en: String)] = {
        let specs: [(String, String, String, String)] = [
            (#"(?i)(?:director'?s[ ._-]*cut|导演剪辑版|导剪版)"#, "directors_cut", "导演剪辑版", "Director's Cut"),
            (#"(?i)(?:extended[ ._-]*(?:cut|edition)|(?:\bextended\b)|加长版)"#, "extended", "加长版", "Extended Cut"),
            (#"(?i)(?:theatrical[ ._-]*(?:cut|edition)|(?:\btheatrical\b)|院线版|公映版)"#, "theatrical", "院线版", "Theatrical Cut"),
            (#"(?i)(?:final[ ._-]*cut|终极剪辑版)"#, "final_cut", "终极剪辑版", "Final Cut"),
            (#"(?i)(?:ultimate[ ._-]*(?:edition|cut)|终极版)"#, "ultimate", "终极版", "Ultimate Edition"),
            (#"(?i)(?:special[ ._-]*edition|特别剪辑版)"#, "special", "特别版", "Special Edition"),
            (#"(?i)(?:\bunrated\b|\buncut\b|未删减版|未分级版)"#, "unrated", "未删减版", "Unrated"),
            (#"(?i)(?:imax[ ._-]*enhanced|\bimax\b)"#, "imax", "IMAX", "IMAX"),
            (#"(?i)(?:\bopen[ ._-]*matte\b)"#, "open_matte", "Open Matte", "Open Matte"),
            (#"(?i)(?:\bremastered\b|重制版|修复版)"#, "remastered", "重制版", "Remastered"),
            (#"(?i)(?:black[ ._-]*(?:&|and)[ ._-]*white|\bb&w\b|黑白版)"#, "bw", "黑白版", "Black & White"),
            (#"(?i)(?:^|[\s.\-_(\[])(3d|hsbs|hou)(?:$|[\s.\-_)\]])"#, "3d", "3D", "3D")
        ]
        return specs.compactMap { pattern, key, zh, en in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, key, zh, en)
        }
    }()
    private static let visualOnlyEditionKeys: Set<String> = ["imax", "open_matte", "remastered", "bw", "3d"]
    private static let storyEpisodeRegex = try? NSRegularExpression(pattern: #"^(.+?)[\s._\-—]+([0-9]{2,3})[\s._\-—]+第\s*[一二三四五六七八九十百零两0-9]+\s*部[\s._\-—]*(.+)$"#)
    private static let doubleBracketEpisodeRegex = try? NSRegularExpression(pattern: #"\[(\d{1,4})(?:-\d{1,4})?\((\d{1,4})(?:-\d{1,4})?\)\]"#)
    private static let singleBracketEpisodeRegex = try? NSRegularExpression(pattern: #"\[(\d{1,4})(?:-\d{1,4})?\]"#)
    private static let theatricalMovieMarkerRegex = try? NSRegularExpression(pattern: #"(?i)(?:剧场版|劇場版|电影版|電影版|\[(?:电影|電影|movie|film)\]|\bthe[ ._-]+movie\b)"#)
    private static let sePatternRegexes: [(NSRegularExpression, Bool)] = [
        (#"(?i)(?:\b|(?<=\p{Han})|_)S(\d{1,2})\s*[.\-_ ]?EP?(\d{1,3})(?!\d)"#, true),
        (#"(?i)\b(\d{1,2})x(\d{1,3})\b"#, true),
        (#"第\s*(\d{1,2})\s*季\s*第?\s*(\d{1,4})\s*[集话話](?!\d)"#, true),
        (#"(?<![\d全共])第?\s*(\d{1,4})\s*[集话話](?!\d)"#, false),
        (#"(?i)(?:^|[\s.\-_])EP?(\d{1,3})(?:$|[\s.\-_])"#, false)
    ].compactMap { pattern, hasSeason in
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (regex, hasSeason)
    }
    private static let epFallbackSERegex = try? NSRegularExpression(pattern: #"(?i)S\d{1,2}E\d{1,3}"#)
    private static let epFallbackCutoffRegex = try? NSRegularExpression(pattern: #"(?i)(?:^|[\s._-])(?:2160p|1080p|720p|4k|uhd|web-?dl|webrip|bluray|bdrip|remux|hdr10\+?|hdr|dovi|dv|hevc|x265|h\.?265|x264|h\.?264|10bit|dsnp|nf|amzn|atvp|ddp|aac|flac|atmos|truehd|dts)\b.*"#)

    public static func parse(filename: String) -> Parsed {
        let lastComponent = (filename as NSString).lastPathComponent
        let rawExt = (lastComponent as NSString).pathExtension
        let stem = TMDBMetadataCacheService.strippingKnownMediaExtension(filename)
        let ext = (stem != lastComponent) ? rawExt.uppercased() : ""
        let lower = stem.lowercased()

        let resolution: String? = {
            if lower.contains("4320p") || lower.contains("8k") { return "8K" }
            if lower.contains("2160p") || lower.contains("4k") || lower.contains("uhd") { return "4K" }
            if lower.contains("1080p") || lower.contains("1080i") { return "1080p" }
            if lower.contains("720p") { return "720p" }
            return nil
        }()

        let hdrTag: String? = {
            if lower.contains("dovi") || lower.contains("dolby.vision") || lower.contains("dolby vision")
                || lower.contains(".dv.") || lower.contains(" dv ") || lower.contains("[dv]") || lower.contains("_dv_") || lower.contains("-dv-") {
                return "DV"
            }
            if lower.contains("hdr10+") { return "HDR10+" }
            if lower.contains("hdr") { return "HDR" }
            return nil
        }()

        let sourceTag: String? = {
            if lower.contains("remux") { return "REMUX" }
            if lower.contains("bluray") || lower.contains("blu-ray") || lower.contains("blu.ray") { return "BluRay" }
            if lower.contains("bdrip") { return "BDRip" }
            if lower.contains("web-dl") || lower.contains("web.dl") || lower.contains("webdl") { return "WEB-DL" }
            if lower.contains("webrip") { return "WEBRip" }
            if lower.contains("dvdrip") { return "DVDRip" }
            return nil
        }()

        let editionResult: (tag: String?, key: String?) = {
            let ns = stem as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            if let regex = explicitEditionRegex,
               let match = regex.firstMatch(in: stem, range: fullRange),
               match.numberOfRanges >= 2 {
                let raw = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    let canonical = editionPatterns.first {
                        $0.regex.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) != nil
                    }?.key ?? ("custom:" + raw.lowercased())
                    return (raw, canonical)
                }
            }
            for item in editionPatterns {
                if item.regex.firstMatch(in: stem, range: fullRange) != nil {
                    return (uiText(item.zh, item.en), item.key)
                }
            }
            return (nil, nil)
        }()

        let partResult: (number: Int?, tag: String?) = {
            let ns = stem as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            if let regex = explicitDiscPartRegex,
               let match = regex.firstMatch(in: stem, range: fullRange),
               match.numberOfRanges >= 3,
               let num = Int(ns.substring(with: match.range(at: 2))), num > 0 {
                let kind = ns.substring(with: match.range(at: 1)).uppercased()
                let label = (kind == "CD" || kind == "DVD") ? "\(kind)\(num)" : "Disc \(num)"
                return (num, label)
            }
            if let regex = trailingPartRegex,
               let match = regex.firstMatch(in: stem, range: fullRange),
               match.numberOfRanges >= 2,
               let num = Int(ns.substring(with: match.range(at: 1))), num > 0 {
                return (num, "Part \(num)")
            }
            return (nil, nil)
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
            guard let regex = yearRegex else {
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
            format: ext.isEmpty ? nil : ext,
            sourceTag: sourceTag,
            editionTag: editionResult.tag,
            editionCanonicalKey: editionResult.key,
            partNumber: partResult.number,
            partTag: partResult.tag
        )
    }

    public static func qualityScore(for parsed: Parsed) -> Int {
        var score = 0
        switch parsed.resolution {
        case "8K": score += 500
        case "4K": score += 400
        case "1080p": score += 300
        case "720p": score += 200
        default: score += 100
        }
        switch parsed.hdrTag {
        case "DV": score += 40
        case "HDR10+": score += 30
        case "HDR": score += 20
        default: break
        }
        switch parsed.sourceTag {
        case "REMUX": score += 30
        case "BluRay": score += 15
        case "BDRip": score += 12
        case "WEB-DL": score += 10
        case "WEBRip": score += 5
        default: break
        }
        if parsed.editionCanonicalKey == "imax" { score += 5 }
        return score
    }

    /// 同一影片/同一集的多版本排序：多段分盘按 Part/CD 升序，否则按画质（4K DV REMUX > 1080p）与文件大小降序排列。
    public static func sortVersions(_ entries: [VFSEntry]) -> [VFSEntry] {
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0.relativePath).inserted }
        guard unique.count > 1 else { return unique }
        let parsedList = unique.map { entry -> (entry: VFSEntry, parsed: Parsed, score: Int) in
            let p = parse(filename: entry.name)
            return (entry, p, qualityScore(for: p))
        }
        let partNums = parsedList.compactMap(\.parsed.partNumber)
        if partNums.count == parsedList.count && Set(partNums).count == parsedList.count {
            return parsedList.sorted {
                ($0.parsed.partNumber ?? Int.max) < ($1.parsed.partNumber ?? Int.max)
            }.map(\.entry)
        }
        return parsedList.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.size != rhs.entry.size { return lhs.entry.size > rhs.entry.size }
            return lhs.entry.name.localizedStandardCompare(rhs.entry.name) == .orderedAscending
        }.map(\.entry)
    }

    /// 判断同一部片/同一集的两个版本是否可以共享观看进度与已看状态：
    /// 不同清晰度（4K vs 1080p / IMAX）共享进度；不同剪辑版（导演剪辑版 vs 院线版 / 自定义 `{edition-}`）或不同分段（Part1 vs Part2）独立记录进度。
    public static func canShareProgress(between lhs: VFSEntry, and rhs: VFSEntry) -> Bool {
        if lhs.relativePath == rhs.relativePath { return true }
        let lp = parse(filename: lhs.name)
        let rp = parse(filename: rhs.name)
        if lp.partNumber != rp.partNumber { return false }
        let lCut = lp.editionCanonicalKey.flatMap { visualOnlyEditionKeys.contains($0) ? nil : $0 }
        let rCut = rp.editionCanonicalKey.flatMap { visualOnlyEditionKeys.contains($0) ? nil : $0 }
        return lCut == rCut
    }

    /// 为同一影片或同一集的多个版本生成清晰的短徽标与下拉菜单展示文案（重复规格自动附带父目录/文件名以区分）。
    public static func versionDescriptors(for entries: [VFSEntry]) -> [MediaVersionDescriptor] {
        let raw = entries.map { entry -> (entry: VFSEntry, parsed: Parsed, short: String, title: String, sub: String, score: Int) in
            let p = parse(filename: entry.name)
            let score = qualityScore(for: p)
            let videoSpec = [p.resolution, p.hdrTag, p.sourceTag].compactMap { $0 }.joined(separator: " ")
            let shortParts = [p.editionTag, p.partTag, videoSpec.isEmpty ? nil : videoSpec].compactMap { $0 }
            let shortBadge: String = {
                if !shortParts.isEmpty { return shortParts.joined(separator: " · ") }
                if let codec = p.codec { return codec }
                if let fmt = p.format { return fmt }
                return uiText("默认版本", "Default")
            }()
            let menuTitle = shortBadge

            var subParts: [String] = []
            if entry.size > 0 {
                subParts.append(ByteCountFormatter.string(
                    fromByteCount: Int64(min(entry.size, UInt64(Int64.max))),
                    countStyle: .file
                ))
            }
            if let codec = p.codec { subParts.append(codec) }
            if let audio = p.audioTag { subParts.append(audio) }
            if let fmt = p.format { subParts.append(fmt) }
            let sub = subParts.isEmpty ? entry.name : subParts.joined(separator: " · ")
            return (entry, p, shortBadge, menuTitle, sub, score)
        }

        // 若多个版本生成的标题与副标题完全相同，附带父目录名或文件名以保证菜单每一项清晰可辨。
        var duplicateCounts: [String: Int] = [:]
        for item in raw {
            duplicateCounts["\(item.title)\0\(item.sub)", default: 0] += 1
        }
        return raw.map { item in
            let sig = "\(item.title)\0\(item.sub)"
            let disambiguatedSub: String
            if (duplicateCounts[sig] ?? 0) > 1 {
                let parent = (item.entry.relativePath as NSString).deletingLastPathComponent
                let folder = (parent as NSString).lastPathComponent
                let hint = (!folder.isEmpty && folder != ".") ? "\(folder)/\(item.entry.name)" : item.entry.name
                disambiguatedSub = item.sub == item.entry.name ? hint : "\(item.sub) · \(hint)"
            } else {
                disambiguatedSub = item.sub
            }
            return MediaVersionDescriptor(
                entry: item.entry,
                shortBadge: item.short,
                menuTitle: item.title,
                menuSubtitle: disambiguatedSub,
                editionCanonicalKey: item.parsed.editionCanonicalKey,
                partNumber: item.parsed.partNumber,
                qualityScore: item.score
            )
        }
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
        var seenCastIDs = Set<String>()
        func appendCast(_ member: VideoCastMember) {
            if seenCastIDs.insert(member.id).inserted {
                castMembers.append(member)
            }
        }
        if let actorBlockRegex = try? NSRegularExpression(pattern: "<actor>([\\s\\S]*?)</actor>", options: [.caseInsensitive]) {
            let ns = xml as NSString
            for match in actorBlockRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)).prefix(18) {
                guard match.numberOfRanges >= 2 else { continue }
                let block = ns.substring(with: match.range(at: 1))
                if let actorName = firstTag("name", in: block) {
                    let role = firstTag("role", in: block) ?? uiText("演员")
                    appendCast(VideoCastMember(name: actorName, role: role, kind: .actor))
                }
            }
        }
        for director in allTags("director").prefix(3) {
            appendCast(VideoCastMember(name: director, role: uiText("导演"), kind: .director))
        }
        for writer in (allTags("credits") + allTags("writer")).prefix(3) {
            appendCast(VideoCastMember(name: writer, role: uiText("编剧"), kind: .writer))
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
                    let bare = name.range(of: #"^(?:s\d{1,2}[._ -]?)?ep?\d{1,3}\b|^第\d+[集话話]|^\d{1,3}(?:[ ._-]|$)"#, options: .regularExpression) != nil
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
        guard let regex = storyEpisodeRegex,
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
              entry.name.range(of: #"(?i)^(?:S\d{1,2}[._ -]?)?EP?\d{1,4}\b|^第?\d{1,4}[集话話]|^\d{1,4}(?:[ ._-]|$)|^\d{1,2}x\d{1,4}\b"#, options: .regularExpression) != nil else {
            return entry.name
        }
        let parent = seriesDirectory(entry)
        let folder = TMDBMetadataCacheService.normalizedSeasonName(parent.lastPathComponent)
        let prefix = folder.replacingOccurrences(
            of: #"(?i)(?:^|[ ._-]+|(?<=\p{Han}))(?:Season[ ._-]*\d{1,2}|S\d{1,2}|第\d+季)\b.*"#,
            with: "", options: .regularExpression)
        // 若父目录本身只是「柯南TV 修复版 / 修复版 / TV版 / 重制版 / Specials / OVA」等子目录名，则向上取剧集总目录名（如「名侦探柯南」）
        let isGenericTVSubfolder = prefix.range(
            of: #"(?i)(?:修复版|重制版|重置版|典藏版|高清版|TV版|电视版|剧集版|国语版|日语版|粤语版|未删减|specials?|ova|oad|sp)$"#,
            options: .regularExpression
        ) != nil
        let grandparentName = (parent.deletingLastPathComponent as NSString).lastPathComponent
        let categoryNames: Set<String> = [
            "movies", "movie", "anime", "video", "videos", "tv", "tv shows", "tv series", "series",
            "电影", "电视剧", "剧集", "动漫", "番剧", "动画", "纪录片"
        ]
        let canUseGrandparent = !grandparentName.isEmpty
            && grandparentName != "/"
            && grandparentName != "."
            && !categoryNames.contains(grandparentName.lowercased())
        let title: String
        if prefix.isEmpty || (isGenericTVSubfolder && canUseGrandparent) {
            title = canUseGrandparent ? grandparentName : prefix
        } else {
            title = prefix
        }
        guard !title.isEmpty, title != "/" else { return entry.name }
        return title + String(format: ".S%02dE%02d.mkv", se.season, se.episode)
    }

    private static func containsTheatricalMovieMarker(_ text: String) -> Bool {
        guard let regex = theatricalMovieMarkerRegex, !text.isEmpty else { return false }
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    public static func extractSeasonEpisode(from entry: VFSEntry) -> (season: Int, episode: Int)? {
        let season = folderSeason(for: entry)
        let pathIsTheatrical = season == nil && (
            containsTheatricalMovieMarker(entry.name)
            || containsTheatricalMovieMarker(entry.relativePath)
        )
        if let parsed = extractSeasonEpisode(from: entry.name, allowLooseBracketNumbers: !pathIsTheatrical) {
            return (season ?? parsed.season, parsed.episode)
        }
        guard !pathIsTheatrical else { return nil }
        let stem = (entry.name as NSString).deletingPathExtension
        guard let range = stem.range(of: #"^\d{1,4}(?=$|[ ._-]|[集话話])"#, options: .regularExpression),
              let n = Int(stem[range]), n > 0 else { return nil }
        let tail = String(stem[range.upperBound...])
        let hasExplicitEpisodeSuffix = tail.first.map { $0 == "集" || $0 == "话" || $0 == "話" } ?? false
        if !hasExplicitEpisodeSuffix && season == nil {
            // 避免将电影开头的 4 位年份（如 1994 / 2024）或数字开头电影（如 `300.2006`、`12.Angry.Men.1957`、`007.Skyfall.2012`）误判为第 1 季第 N 集
            if (1900...2099).contains(n) {
                return nil
            }
            if tail.range(of: #"(?:^|[\s._\-\(\[])(?:19|20)\d{2}(?:$|[\s._\-\)\]])"#, options: .regularExpression) != nil {
                return nil
            }
            let trailingTitleWords = tail.split(whereSeparator: { " ._-()[]".contains($0) })
                .filter { token in
                    token.range(of: #"^[A-Za-z]{2,}$"#, options: .regularExpression) != nil &&
                    token.range(of: #"(?i)^(?:4k|uhd|hdr|dovi|dv|hevc|avc|aac|ac3|dts|flac|remux|web|dl|webrip|bluray|bdrip|x264|x265|h264|h265|10bit|8bit|chs|cht|eng|jpn|sub|raw|v\d+|final|end|sp|ova|oad)$"#, options: .regularExpression) == nil
                }
            if trailingTitleWords.count >= 2 {
                return nil
            }
        }
        return (season ?? 1, n)
    }

    public static func extractSeasonEpisode(from filename: String) -> (season: Int, episode: Int)? {
        let explicitSeason = TMDBMetadataCacheService.explicitSeason(in: filename)
        let isTheatricalMovie = explicitSeason == nil && containsTheatricalMovieMarker(filename)
        return extractSeasonEpisode(from: filename, allowLooseBracketNumbers: !isTheatricalMovie)
    }

    private static func extractSeasonEpisode(from filename: String, allowLooseBracketNumbers: Bool) -> (season: Int, episode: Int)? {
        if let arc = storyEpisode(filename) { return (1, arc.number) }
        let stem = URL(fileURLWithPath: TMDBMetadataCacheService.normalizedSeasonName(filename)).deletingPathExtension().lastPathComponent
        let ns = stem as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        if allowLooseBracketNumbers {
            // 动漫常见双编号方括号格式，如 [Naruto_Shippuuden][541(321)] 或合集 [277-278(57-58)] -> 取括号内当前系列起始集数
            if let regex = doubleBracketEpisodeRegex,
               let match = regex.firstMatch(in: stem, range: fullRange),
               match.numberOfRanges >= 3 {
                let e = Int(ns.substring(with: match.range(at: 2))) ?? 0
                if e > 0 { return (TMDBMetadataCacheService.explicitSeason(in: filename) ?? 1, e) }
            }
            // 动漫常见单编号或连集方括号格式，如 [Naruto Shippuuden][001] 或 [01-02]；
            // 排除年份 1900...2099，并允许前导零（如 [0480]、[0720]）作为真实集号。
            if let regex = singleBracketEpisodeRegex {
                for match in regex.matches(in: stem, range: fullRange) where match.numberOfRanges >= 2 {
                    let raw = ns.substring(with: match.range(at: 1))
                    guard let e = Int(raw), e > 0 else { continue }
                    if (1900...2099).contains(e) { continue }
                    if [480, 540, 720, 1080, 2160, 4320].contains(e) && !raw.hasPrefix("0") { continue }
                    return (TMDBMetadataCacheService.explicitSeason(in: filename) ?? 1, e)
                }
            }
        }

        for (regex, hasSeason) in sePatternRegexes {
            guard let match = regex.firstMatch(in: stem, range: fullRange) else { continue }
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
        guard let seRegex = epFallbackSERegex,
              let match = seRegex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let afterIdx = match.range.location + match.range.length
        guard afterIdx < ns.length else { return nil }
        var tail = ns.substring(from: afterIdx)
        if let cutRegex = epFallbackCutoffRegex {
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
    public let onPlayFromBeginning: ((VFSEntry) -> Void)?
    public let onLoadMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)?
    public let onLoadSiblingPoster: ((VFSEntry) async -> Data?)?
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?
    public let entryProgress: ((VFSEntry) -> EpisodeProgressSnapshot?)?
    public let isEntryWatched: ((VFSEntry) -> Bool)?
    public let onToggleWatched: ((VFSEntry, Bool) -> Void)?
    public let onSetSeasonWatched: ((Int, Bool) -> Void)?
    public let initialBookmarked: Bool
    public let onToggleBookmarked: ((Bool) -> Void)?
    public let initialFavorited: Bool
    public let onToggleFavorited: ((Bool) -> Void)?
    public let isEntryBookmarked: ((VFSEntry) -> Bool)?
    public let onToggleEntryBookmarked: ((VFSEntry, Bool) -> Void)?
    public let isEntryFavorited: ((VFSEntry) -> Bool)?
    public let onToggleEntryFavorited: ((VFSEntry, Bool) -> Void)?
    public let offlineStatus: ((VFSEntry) -> OfflineBadgeState?)?
    public let onToggleOfflineDownload: ((VFSEntry) -> Void)?
    /// 当 `true` 时表示 `siblingEntries` 全部隶属于当前同一部影片/同一季（例如来自主屏幕或搜索的片库聚合），电影模式直接作为多版本呈现。
    public let isSameTitleCollection: Bool
    /// 来自调用方（例如片库 `GalleryTitle`）的明确媒体类型（`"movie"` / `"tv"`），避免已确认为电影的条目被文件名数字误判为电视剧。
    public let forcedMediaType: String?
    public let availableSeasons: [Int]
    public let selectedSeason: Int?
    public let onSelectSeason: ((Int) -> Void)?
    public let onSelectCastMember: ((String) -> Void)?

    /// 预计算的已排序同目录视频列表、季集索引与多版本分组（init 时单趟构建，彻底避免 body 每次重绘 O(N log N) 正则排序）。
    private let siblingVideos: [VFSEntry]
    private let parsedSeasonEpisodeByPath: [String: (season: Int, episode: Int)]
    private let episodeVideoCount: Int
    private let episodeSlotRepresentatives: [VFSEntry]
    private let episodeVersionsByKey: [EpisodeLookupKey: [VFSEntry]]
    private let movieVersionsByGroupKey: [String: [VFSEntry]]
    private let movieGroupKeyByPath: [String: String]
    private let movieRepresentativeSiblings: [VFSEntry]

    private struct EpisodeLookupKey: Hashable {
        let season: Int
        let episode: Int
    }

    @State private var activeEntry: VFSEntry
    @State private var metadata: VideoEntryDetailMetadata?
    @State private var episodeMetaIndex: [EpisodeLookupKey: VideoEpisodeMetadata] = [:]
    @State private var decodedBackdropImage: Image?
    @State private var decodedPhoneHeroImage: Image?
    @State private var decodedLogoImage: Image?
    @State private var loadedMetadataToken: UInt64?
    @State private var siblingPosters: [String: Data] = [:]
    @State private var isMarkedWatched = false
    @State private var localWatchedOverrides: [String: Bool] = [:]
    @State private var isBookmarked = false
    @State private var isFavorited = false
    @State private var showMediaInfo = false
    @State private var showDesktopOverviewExpanded = false
    @State private var pendingDeleteOfflineEntry: VFSEntry?
    @State private var editingMetadataEntry: VFSEntry?
    @State private var metadataReloadToken: UInt64 = 0
    @State private var stillGeneration: UInt64 = 0
    @State private var watchedRefreshTick: UInt64 = 0

    public init(
        entry: VFSEntry,
        siblingEntries: [VFSEntry],
        sourceLabel: String,
        folderTitle: String = uiText("影片"),
        onBack: @escaping () -> Void,
        onPlay: @escaping (VFSEntry) -> Void,
        onPlayFromBeginning: ((VFSEntry) -> Void)? = nil,
        onLoadMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil,
        entryProgress: ((VFSEntry) -> EpisodeProgressSnapshot?)? = nil,
        isEntryWatched: ((VFSEntry) -> Bool)? = nil,
        onToggleWatched: ((VFSEntry, Bool) -> Void)? = nil,
        onSetSeasonWatched: ((Int, Bool) -> Void)? = nil,
        initialBookmarked: Bool = false,
        onToggleBookmarked: ((Bool) -> Void)? = nil,
        initialFavorited: Bool = false,
        onToggleFavorited: ((Bool) -> Void)? = nil,
        isEntryBookmarked: ((VFSEntry) -> Bool)? = nil,
        onToggleEntryBookmarked: ((VFSEntry, Bool) -> Void)? = nil,
        isEntryFavorited: ((VFSEntry) -> Bool)? = nil,
        onToggleEntryFavorited: ((VFSEntry, Bool) -> Void)? = nil,
        offlineStatus: ((VFSEntry) -> OfflineBadgeState?)? = nil,
        onToggleOfflineDownload: ((VFSEntry) -> Void)? = nil,
        isSameTitleCollection: Bool = false,
        forcedMediaType: String? = nil,
        availableSeasons: [Int] = [],
        selectedSeason: Int? = nil,
        onSelectSeason: ((Int) -> Void)? = nil,
        onSelectCastMember: ((String) -> Void)? = nil
    ) {
        self.initialEntry = entry
        self.siblingEntries = siblingEntries
        self.sourceLabel = sourceLabel
        self.folderTitle = folderTitle
        self.onBack = onBack
        self.onPlay = onPlay
        self.onPlayFromBeginning = onPlayFromBeginning
        self.onLoadMetadata = onLoadMetadata
        self.onLoadSiblingPoster = onLoadSiblingPoster
        self.onLoadEpisodeStill = onLoadEpisodeStill
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
        self.entryProgress = entryProgress
        self.isEntryWatched = isEntryWatched
        self.onToggleWatched = onToggleWatched
        self.onSetSeasonWatched = onSetSeasonWatched
        self.initialBookmarked = initialBookmarked
        self.onToggleBookmarked = onToggleBookmarked
        self.initialFavorited = initialFavorited
        self.onToggleFavorited = onToggleFavorited
        self.isEntryBookmarked = isEntryBookmarked
        self.onToggleEntryBookmarked = onToggleEntryBookmarked
        self.isEntryFavorited = isEntryFavorited
        self.onToggleEntryFavorited = onToggleEntryFavorited
        self.offlineStatus = offlineStatus
        self.onToggleOfflineDownload = onToggleOfflineDownload
        self.isSameTitleCollection = isSameTitleCollection
        self.forcedMediaType = forcedMediaType
        self.availableSeasons = availableSeasons
        self.selectedSeason = selectedSeason
        self.onSelectSeason = onSelectSeason
        self.onSelectCastMember = onSelectCastMember
        // Schwartzian 变换：单趟解析全部视频的季集号并构建多版本分组，避免每次重绘做 N log N 正则编译。
        let videos = siblingEntries.filter { !$0.isDirectory && $0.isPlayableVideo }
        var seMap: [String: (season: Int, episode: Int)] = Dictionary(minimumCapacity: videos.count + 1)
        var keyed: [(entry: VFSEntry, se: (season: Int, episode: Int)?)] = []
        keyed.reserveCapacity(videos.count)
        var epCount = 0
        if forcedMediaType != "movie" {
            for video in videos {
                let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: video)
                if let se {
                    seMap[video.relativePath] = se
                    epCount += 1
                }
                keyed.append((video, se))
            }
            if seMap[entry.relativePath] == nil, let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry) {
                seMap[entry.relativePath] = se
            }
        }
        if epCount > 0 && forcedMediaType != "movie" {
            // 按 (season, episode) 折叠同集多版本：每集内部按画质/大小降序排列，槽位间按季集升序。
            var slotMap: [EpisodeLookupKey: [VFSEntry]] = [:]
            var unparsed: [VFSEntry] = []
            for item in keyed {
                if let se = item.se {
                    slotMap[EpisodeLookupKey(season: se.season, episode: se.episode), default: []].append(item.entry)
                } else {
                    unparsed.append(item.entry)
                }
            }
            let sortedKeys = slotMap.keys.sorted { lhs, rhs in
                lhs.season != rhs.season ? lhs.season < rhs.season : lhs.episode < rhs.episode
            }
            var sortedVersionsMap: [EpisodeLookupKey: [VFSEntry]] = Dictionary(minimumCapacity: sortedKeys.count)
            var representatives: [VFSEntry] = []
            representatives.reserveCapacity(sortedKeys.count + unparsed.count)
            var flattened: [VFSEntry] = []
            flattened.reserveCapacity(videos.count)
            for key in sortedKeys {
                let sortedSlot = VideoFilenameMetadataParser.sortVersions(slotMap[key] ?? [])
                sortedVersionsMap[key] = sortedSlot
                if let primary = sortedSlot.first {
                    representatives.append(primary)
                }
                flattened.append(contentsOf: sortedSlot)
            }
            let sortedUnparsed = unparsed.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            representatives.append(contentsOf: sortedUnparsed)
            flattened.append(contentsOf: sortedUnparsed)

            self.siblingVideos = flattened
            self.episodeSlotRepresentatives = representatives
            self.episodeVersionsByKey = sortedVersionsMap
            // 混合目录（同时含电影与剧集/编号文件）中，仍为非剧集电影构建多版本分组，确保打开电影时版本选择与同类卡片正常分组。
            if !sortedUnparsed.isEmpty {
                var groups: [String: [VFSEntry]] = [:]
                var groupOrder: [String] = []
                var pathToKey: [String: String] = Dictionary(minimumCapacity: sortedUnparsed.count)
                for video in sortedUnparsed {
                    let q = TMDBMetadataCacheService.extractSearchQuery(from: video.name)
                    let normalized = q.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let gKey = normalized.isEmpty ? ("file:" + video.relativePath) : "\(normalized)|\(q.year ?? "")"
                    if groups[gKey] == nil { groupOrder.append(gKey) }
                    groups[gKey, default: []].append(video)
                    pathToKey[video.relativePath] = gKey
                }
                var sortedGroups: [String: [VFSEntry]] = Dictionary(minimumCapacity: groups.count)
                var reps: [VFSEntry] = []
                reps.reserveCapacity(groupOrder.count)
                for gKey in groupOrder {
                    let sorted = VideoFilenameMetadataParser.sortVersions(groups[gKey] ?? [])
                    sortedGroups[gKey] = sorted
                    if let first = sorted.first { reps.append(first) }
                }
                self.movieVersionsByGroupKey = sortedGroups
                self.movieGroupKeyByPath = pathToKey
                self.movieRepresentativeSiblings = reps
            } else {
                self.movieVersionsByGroupKey = [:]
                self.movieGroupKeyByPath = [:]
                self.movieRepresentativeSiblings = []
            }
        } else {
            self.episodeSlotRepresentatives = []
            self.episodeVersionsByKey = [:]
            if isSameTitleCollection {
                let sortedAll = VideoFilenameMetadataParser.sortVersions(videos.isEmpty ? [entry] : videos)
                self.siblingVideos = sortedAll
                self.movieVersionsByGroupKey = ["__same__": sortedAll]
                var map: [String: String] = Dictionary(minimumCapacity: sortedAll.count)
                for item in sortedAll { map[item.relativePath] = "__same__" }
                self.movieGroupKeyByPath = map
                self.movieRepresentativeSiblings = []
            } else {
                self.siblingVideos = videos
                var groups: [String: [VFSEntry]] = [:]
                var groupOrder: [String] = []
                var pathToKey: [String: String] = Dictionary(minimumCapacity: videos.count)
                for video in videos {
                    let q = TMDBMetadataCacheService.extractSearchQuery(from: video.name)
                    let normalized = q.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let gKey = normalized.isEmpty ? ("file:" + video.relativePath) : "\(normalized)|\(q.year ?? "")"
                    if groups[gKey] == nil { groupOrder.append(gKey) }
                    groups[gKey, default: []].append(video)
                    pathToKey[video.relativePath] = gKey
                }
                var sortedGroups: [String: [VFSEntry]] = Dictionary(minimumCapacity: groups.count)
                var reps: [VFSEntry] = []
                reps.reserveCapacity(groupOrder.count)
                for gKey in groupOrder {
                    let sorted = VideoFilenameMetadataParser.sortVersions(groups[gKey] ?? [])
                    sortedGroups[gKey] = sorted
                    if let first = sorted.first { reps.append(first) }
                }
                self.movieVersionsByGroupKey = sortedGroups
                self.movieGroupKeyByPath = pathToKey
                self.movieRepresentativeSiblings = reps
            }
        }
        self.parsedSeasonEpisodeByPath = seMap
        self.episodeVideoCount = epCount
        _activeEntry = State(initialValue: entry)
        _isMarkedWatched = State(initialValue: isEntryWatched?(entry) ?? false)
        _isBookmarked = State(initialValue: isEntryBookmarked?(entry) ?? initialBookmarked)
        _isFavorited = State(initialValue: isEntryFavorited?(entry) ?? initialFavorited)
    }

    private func resolvedWatchedState(for entry: VFSEntry) -> Bool {
        let _ = watchedRefreshTick
        // 有外部持久化状态源时以实时查询作为单一数据源，避免播完返回详情页时旧本地缓存遮蔽最新已看状态。
        if let isEntryWatched {
            return isEntryWatched(entry)
        }
        return localWatchedOverrides[entry.relativePath] ?? false
    }

    private var activeIsWatched: Bool {
        resolvedWatchedState(for: activeEntry)
    }

    private func toggleWatched(for entry: VFSEntry) {
        let current = resolvedWatchedState(for: entry)
        let next = !current
        if isEntryWatched == nil {
            localWatchedOverrides[entry.relativePath] = next
            for variant in versions(for: entry) where VideoFilenameMetadataParser.canShareProgress(between: entry, and: variant) {
                localWatchedOverrides[variant.relativePath] = next
            }
            if entry.relativePath == activeEntry.relativePath {
                isMarkedWatched = next
            }
        }
        onToggleWatched?(entry, next)
        watchedRefreshTick &+= 1
    }

    private func versions(for entry: VFSEntry) -> [VFSEntry] {
        if isTVSeasonMode, let se = parsedSeasonEpisodeByPath[entry.relativePath],
           let list = episodeVersionsByKey[EpisodeLookupKey(season: se.season, episode: se.episode)],
           !list.isEmpty {
            return list
        }
        if !isTVSeasonMode {
            if isSameTitleCollection, let list = movieVersionsByGroupKey["__same__"], !list.isEmpty {
                return list
            }
            if let gKey = movieGroupKeyByPath[entry.relativePath],
               let list = movieVersionsByGroupKey[gKey], !list.isEmpty {
                return list
            }
        }
        return [entry]
    }

    private var activeVersions: [VFSEntry] {
        versions(for: activeEntry)
    }

    private var activeVersionDescriptors: [VideoFilenameMetadataParser.MediaVersionDescriptor] {
        let list = activeVersions
        guard list.count > 1 else { return [] }
        return VideoFilenameMetadataParser.versionDescriptors(for: list)
    }

    private var activeVersionDescriptor: VideoFilenameMetadataParser.MediaVersionDescriptor? {
        activeVersionDescriptors.first(where: { $0.entry.relativePath == activeEntry.relativePath })
            ?? activeVersionDescriptors.first
    }

    @ViewBuilder
    private func versionMenuItems(_ descriptors: [VideoFilenameMetadataParser.MediaVersionDescriptor]) -> some View {
        ForEach(descriptors) { desc in
            Button {
                activeEntry = desc.entry
            } label: {
                if desc.entry.relativePath == activeEntry.relativePath {
                    Label(desc.menuTitle, systemImage: "checkmark")
                } else {
                    Text(desc.menuTitle)
                }
                if !desc.menuSubtitle.isEmpty {
                    Text(desc.menuSubtitle)
                }
            }
        }
    }

    private var supportsBookmarkToggle: Bool {
        onToggleEntryBookmarked != nil || onToggleBookmarked != nil
    }

    private var supportsFavoriteToggle: Bool {
        onToggleEntryFavorited != nil || onToggleFavorited != nil
    }

    private func toggleBookmarked() {
        isBookmarked.toggle()
        if let perEntry = onToggleEntryBookmarked {
            perEntry(activeEntry, isBookmarked)
        } else {
            onToggleBookmarked?(isBookmarked)
        }
    }

    private func toggleFavorited() {
        isFavorited.toggle()
        if let perEntry = onToggleEntryFavorited {
            perEntry(activeEntry, isFavorited)
        } else {
            onToggleFavorited?(isFavorited)
        }
    }

    private func handleOfflineButtonTap(for entry: VFSEntry) {
        guard let onToggleOfflineDownload else { return }
        if case .completed = offlineStatus?(entry) {
            pendingDeleteOfflineEntry = entry
        } else {
            onToggleOfflineDownload(entry)
        }
    }

    private var activeProgressSnapshot: EpisodeProgressSnapshot? {
        guard let snap = entryProgress?(activeEntry),
              snap.hasActiveProgress,
              !snap.isCompleted(),
              snap.seconds >= 10 else { return nil }
        return snap
    }

    private var activeProgressFraction: Double? {
        guard let snap = activeProgressSnapshot, snap.duration > 0 else { return nil }
        return min(max(snap.seconds / snap.duration, 0.02), 0.98)
    }

    private var primaryPlayTitle: String {
        guard let snap = activeProgressSnapshot else { return uiText("播放", "Play") }
        if snap.duration > 0 {
            let rem = max(0, snap.duration - snap.seconds)
            let mins = max(1, Int((rem / 60.0).rounded()))
            return uiText("继续播放 · 剩余 \(mins) 分钟", "Resume · \(mins)m left")
        }
        return uiText("继续播放", "Resume")
    }

    private func progressFraction(for entry: VFSEntry) -> Double? {
        guard let snap = entryProgress?(entry),
              snap.hasActiveProgress,
              !snap.isCompleted(),
              snap.duration > 0 else { return nil }
        return min(max(snap.seconds / snap.duration, 0.03), 0.98)
    }

    private var techSpecPills: [String] {
        var tags: [String] = []
        if let res = parsed.resolution { tags.append(res) }
        if let hdr = parsed.hdrTag { tags.append(hdr) }
        if let codec = parsed.codec { tags.append(codec) }
        if let audio = parsed.audioTag { tags.append(audio) }
        return tags
    }

    @ViewBuilder
    private func heroTitleOrLogo(maxWidth: CGFloat, maxHeight: CGFloat, centered: Bool = false) -> some View {
        if let logo = decodedLogoImage {
            logo
                .resizable()
                .scaledToFit()
                .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: centered ? .center : .leading)
                .shadow(color: .black.opacity(0.65), radius: 8, y: 2)
        } else {
            MediaTitleLabel(title: displayTitle, hero: true, centered: centered)
                .foregroundStyle(.white)
                .shadow(radius: 6)
        }
    }

    private var mediaInfoSummaryText: String {
        var lines: [String] = []
        lines.append(uiText("文件：", "File: ") + activeEntry.name)
        lines.append(uiText("来源：", "Source: ") + sourceLabel)
        if !activeEntry.relativePath.isEmpty && activeEntry.relativePath != activeEntry.name {
            lines.append(uiText("路径：", "Path: ") + activeEntry.relativePath)
        }
        if activeEntry.size > 0 {
            let formatted = ByteCountFormatter.string(
                fromByteCount: Int64(min(activeEntry.size, UInt64(Int64.max))),
                countStyle: .file
            )
            lines.append(uiText("大小：", "Size: ") + formatted)
        }
        if !bottomTechSpecString.isEmpty {
            lines.append(uiText("规格：", "Specs: ") + bottomTechSpecString)
        }
        let extra = [
            metadata?.year,
            activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText,
            metadata?.contentRating,
            metadata?.rating.map { "TMDB \($0)" }
        ].compactMap { $0 }.filter { !$0.isEmpty }
        if !extra.isEmpty {
            lines.append(uiText("信息：", "Info: ") + extra.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }

    private func offlineActionMeta(for state: OfflineBadgeState) -> (icon: String, active: Bool, help: String) {
        #if os(macOS)
        let verbEn = "click"
        #else
        let verbEn = "tap"
        #endif
        switch state {
        case .notDownloaded:
            return ("arrow.down.to.line", false, uiText("离线下载", "Download Offline"))
        case .queued:
            return ("clock.arrow.circlepath", true, uiText("排队下载中（点击暂停）", "Queued (\(verbEn) to pause)"))
        case .downloading(let progress):
            return ("pause.circle.fill", true, uiText("下载中 \(Int((progress * 100).rounded()))%（点击暂停）", "Downloading \(Int((progress * 100).rounded()))% (\(verbEn) to pause)"))
        case .paused(let progress):
            return ("arrow.down.circle", true, uiText("已暂停 \(Int((progress * 100).rounded()))%（点击继续）", "Paused \(Int((progress * 100).rounded()))% (\(verbEn) to resume)"))
        case .completed:
            return ("checkmark.circle.fill", true, uiText("已离线缓存（点击移除）", "Downloaded Offline (\(verbEn) to remove)"))
        case .failed(let msg):
            return ("exclamationmark.arrow.circlepath", false, uiText("下载失败：\(msg)（点击重试）", "Download failed: \(msg) (\(verbEn) to retry)"))
        }
    }

    private var parsed: VideoFilenameMetadataParser.Parsed {
        VideoFilenameMetadataParser.parse(filename: activeEntry.name)
    }

    private var displayTitle: String {
        metadata?.displayTitle ?? TMDBMetadataCacheService.extractSearchQuery(from: activeEntry.name).title
    }

    private var isKnownMovie: Bool {
        (metadata?.mediaType ?? forcedMediaType) == "movie"
    }

    private var activeSeasonEpisode: (season: Int, episode: Int)? {
        guard !isKnownMovie else { return nil }
        guard let se = parsedSeasonEpisodeByPath[activeEntry.relativePath]
            ?? VideoFilenameMetadataParser.extractSeasonEpisode(from: activeEntry) else { return nil }
        return (metadata?.matchedSeason ?? se.season, se.episode)
    }

    private var isTVSeasonMode: Bool {
        guard !isKnownMovie else { return false }
        guard activeSeasonEpisode != nil else { return false }
        return episodeVideoCount >= 1 && (siblingVideos.count > 1 || !(metadata?.episodes.isEmpty ?? true))
    }

    private func episodeMetadata(for entry: VFSEntry) -> VideoEpisodeMetadata? {
        guard !episodeMetaIndex.isEmpty,
              let se = parsedSeasonEpisodeByPath[entry.relativePath] else {
            return nil
        }
        let targetSeason = metadata?.matchedSeason ?? se.season
        return episodeMetaIndex[EpisodeLookupKey(season: targetSeason, episode: se.episode)]
    }

    private func episodeDisplayTitle(for entry: VFSEntry, epMeta: VideoEpisodeMetadata?, se: (season: Int, episode: Int)?) -> String {
        if let epMeta, !epMeta.title.isEmpty {
            return epMeta.title
        }
        if let fallback = VideoFilenameMetadataParser.extractEpisodeTitleFallback(from: entry.name) {
            return fallback
        }
        if let se {
            return uiText("第 \(se.episode) 集", "Episode \(se.episode)")
        }
        return TMDBMetadataCacheService.extractSearchQuery(from: entry.name).title
    }

    private func episodeDisplayTitle(for entry: VFSEntry) -> String {
        episodeDisplayTitle(for: entry, epMeta: episodeMetadata(for: entry), se: parsedSeasonEpisodeByPath[entry.relativePath])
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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private func phoneIcon(_ symbol: String, diameter: CGFloat = 46) -> some View {
        Image(systemName: symbol).font(.system(size: diameter >= 46 ? 19 : 17, weight: .semibold))
            .frame(width: diameter, height: diameter).background(.ultraThinMaterial, in: Circle())
    }

    private func phoneActionsRow(diameter: CGFloat = 46, spacing: CGFloat = 14) -> some View {
        let watched = activeIsWatched
        return HStack(spacing: spacing) {
            if onToggleWatched != nil {
                Button { toggleWatched(for: activeEntry) } label: {
                    phoneIcon(watched ? "eye.fill" : "eye", diameter: diameter)
                        .foregroundStyle(watched ? Color.orbirayAccent : .white)
                }.accessibilityLabel(watched ? uiText("标记为未观看") : uiText("标记为已观看"))
            }
            if onToggleOfflineDownload != nil, let state = offlineStatus?(activeEntry) {
                let meta = offlineActionMeta(for: state)
                Button { handleOfflineButtonTap(for: activeEntry) } label: {
                    phoneIcon(meta.icon, diameter: diameter)
                        .foregroundStyle(meta.active ? Color.orbirayAccent : .white)
                }.accessibilityLabel(meta.help)
            }
            if supportsBookmarkToggle {
                Button { toggleBookmarked() } label: {
                    phoneIcon(isBookmarked ? "bookmark.fill" : "bookmark", diameter: diameter)
                        .foregroundStyle(isBookmarked ? Color.orbirayAccent : .white)
                }.accessibilityLabel(uiText("待看清单", "Watchlist"))
            }
            Button { showMediaInfo = true } label: { phoneIcon("film", diameter: diameter) }.accessibilityLabel(uiText("媒体信息"))
            if supportsFavoriteToggle {
                Button { toggleFavorited() } label: {
                    phoneIcon(isFavorited ? "star.fill" : "star", diameter: diameter)
                        .foregroundStyle(isFavorited ? Color.orbirayAccent : .white)
                }.accessibilityLabel(uiText("收藏"))
            }
        }
    }

    private var phoneActions: some View {
        phoneActionsRow()
    }

    private var phoneHeader: some View {
        let descriptors = activeVersionDescriptors
        return HStack {
            Button(action: onBack) { phoneIcon("chevron.left") }.accessibilityLabel(uiText("返回"))
            Spacer()
            Menu {
                if activeProgressSnapshot != nil, let onPlayFromBeginning {
                    Button {
                        onPlayFromBeginning(activeEntry)
                    } label: {
                        Label(uiText("从头播放", "Play from Beginning"), systemImage: "arrow.counterclockwise")
                    }
                    Divider()
                }
                if !descriptors.isEmpty {
                    Menu(uiText("选择版本（\(descriptors.count)）", "Select Version (\(descriptors.count))")) {
                        versionMenuItems(descriptors)
                    }
                    Divider()
                }
                if isTVSeasonMode, let season = selectedSeason ?? activeSeasonEpisode?.season, let onSetSeasonWatched {
                    let allWatched = episodeSlotRepresentatives.allSatisfy { resolvedWatchedState(for: $0) }
                    Button(allWatched ? uiText("将本季标为未看", "Mark Season Unwatched") : uiText("将本季标为已看", "Mark Season Watched")) {
                        onSetSeasonWatched(season, !allWatched)
                        if isEntryWatched == nil {
                            for ep in siblingEntries where ep.isPlayableVideo {
                                localWatchedOverrides[ep.relativePath] = !allWatched
                            }
                            isMarkedWatched = !allWatched
                        }
                        watchedRefreshTick &+= 1
                    }
                    Divider()
                }
                Button(uiText("媒体信息")) { showMediaInfo = true }
                if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                    Button(uiText("修改元数据")) { editingMetadataEntry = activeEntry }
                }
                if let onInvalidateMetadata {
                    Button(uiText("重新刮削")) {
                        let item = activeEntry
                        Task {
                            await onInvalidateMetadata(item)
                            DetailStillImageCache.shared.removeAll()
                            siblingPosters.removeValue(forKey: item.relativePath)
                            stillGeneration &+= 1
                            metadataReloadToken &+= 1
                        }
                    }
                }
            } label: { phoneIcon("ellipsis") }.accessibilityLabel(uiText("更多"))
        }.padding(.horizontal, 18).padding(.top, 6)
    }

    private var phoneInfo: some View {
        let parsedEntry = parsed
        let descriptors = activeVersionDescriptors
        let currentVersion = descriptors.first(where: { $0.entry.relativePath == activeEntry.relativePath }) ?? descriptors.first
        let date = VideoFilenameMetadataParser.formatAirDate(activeEpisodeMetadata?.airDate) ?? metadata?.year ?? parsedEntry.year
        let specs = [activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText, date, metadata?.contentRating].compactMap { $0 }
        let overview = activeEpisodeMetadata?.overview ?? metadata?.overview ?? ""
        return VStack(spacing: 12) {
            if let heading = activeEpisodeHeading { Text(heading).font(.headline) }
            if !specs.isEmpty { Text(specs.joined(separator: "   ")).font(.subheadline).foregroundStyle(.white.opacity(0.72)) }
            if !techSpecPills.isEmpty {
                HStack(spacing: 6) {
                    ForEach(techSpecPills, id: \.self) { tag in outlinedSpecTag(tag) }
                }
            }
            if let genres = metadata?.genres, !genres.isEmpty { Text(genres.joined(separator: uiText("、", ", "))).foregroundStyle(.white.opacity(0.72)).font(.subheadline) }
            Button { onPlay(activeEntry) } label: {
                VStack(spacing: 4) {
                    Label(primaryPlayTitle, systemImage: "play.fill").font(.headline)
                    if let frac = activeProgressFraction {
                        GeometryReader { g in
                            Capsule().fill(.black.opacity(0.18))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(Color.orbirayAccent).frame(width: g.size.width * frac)
                                }
                        }
                        .frame(width: 140, height: 3)
                    }
                }
                .frame(maxWidth: 320, minHeight: 48)
                .background(.white.opacity(0.90), in: Capsule())
                .foregroundStyle(.black)
            }
            if activeProgressSnapshot != nil, let onPlayFromBeginning {
                Button { onPlayFromBeginning(activeEntry) } label: {
                    Label(uiText("从头播放", "Play from Beginning"), systemImage: "arrow.counterclockwise")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            if let currentVersion {
                Menu {
                    versionMenuItems(descriptors)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 13, weight: .semibold))
                        Text(currentVersion.shortBadge)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("(\(descriptors.count))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.68))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .foregroundStyle(.white.opacity(0.94))
                    .padding(.horizontal, 16)
                    .frame(maxWidth: 320, minHeight: 38)
                    .background(Color.white.opacity(0.14), in: Capsule())
                }
            }
            phoneActions
            if !overview.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(overview).lineSpacing(3).lineLimit(expanded ? nil : 4).fixedSize(horizontal: false, vertical: true)
                    if overview.count > 80 { Button(expanded ? uiText("收起") : uiText("更多")) { expanded.toggle() }.foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            }
            if let rating = metadata?.rating {
                Label(rating, systemImage: "star.fill").font(.subheadline.bold()).foregroundStyle(Color.orbirayAccent)
            }
        }.multilineTextAlignment(.center).padding(.horizontal, 18)
    }

    /// 折叠屏内屏展开态 / iPhone Duo / iPhone 横屏 / iPad 宽屏分栏影院 Hero：
    /// 内容自带顶部返回按钮安全净空并由背景自适应撑满，彻底杜绝普通 iPhone 横屏（高度仅 ~400pt）时片名与顶部返回按钮重叠。
    private func expandedPhoneHero(width: CGFloat, minHeight: CGFloat, topClearance: CGFloat, horizontalPadding: CGFloat) -> some View {
        let parsedEntry = parsed
        let descriptors = activeVersionDescriptors
        let currentVersion = descriptors.first(where: { $0.entry.relativePath == activeEntry.relativePath }) ?? descriptors.first
        let date = VideoFilenameMetadataParser.formatAirDate(activeEpisodeMetadata?.airDate) ?? metadata?.year ?? parsedEntry.year
        let specs = [activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText, date, metadata?.contentRating, parsedEntry.resolution, parsedEntry.hdrTag].compactMap { $0 }
        let overview = activeEpisodeMetadata?.overview ?? metadata?.overview ?? ""
        let leftColumnWidth = min(286, max(254, width * 0.35))
        return HStack(alignment: .bottom, spacing: 26) {
            VStack(alignment: .leading, spacing: 12) {
                heroTitleOrLogo(maxWidth: leftColumnWidth, maxHeight: 64)

                Button { onPlay(activeEntry) } label: {
                    VStack(spacing: 4) {
                        Label(primaryPlayTitle, systemImage: "play.fill")
                            .font(.headline)
                        if let frac = activeProgressFraction {
                            GeometryReader { g in
                                Capsule().fill(.black.opacity(0.18))
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(Color.orbirayAccent).frame(width: g.size.width * frac)
                                    }
                            }
                            .frame(width: 120, height: 3)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(.white.opacity(0.92), in: Capsule())
                    .foregroundStyle(.black)
                }

                if activeProgressSnapshot != nil, let onPlayFromBeginning {
                    Button { onPlayFromBeginning(activeEntry) } label: {
                        Label(uiText("从头播放", "Play from Beginning"), systemImage: "arrow.counterclockwise")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }

                if let currentVersion {
                    Menu {
                        versionMenuItems(descriptors)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 13, weight: .semibold))
                            Text(currentVersion.shortBadge)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("(\(descriptors.count))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.68))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.72))
                        }
                        .foregroundStyle(.white.opacity(0.94))
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Color.white.opacity(0.16), in: Capsule())
                    }
                }

                phoneActionsRow(diameter: 42, spacing: 10)
            }
            .frame(width: leftColumnWidth, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                if let heading = activeEpisodeHeading {
                    Text(heading)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                }
                HStack(spacing: 12) {
                    if let rating = metadata?.rating {
                        Label(rating, systemImage: "star.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.orbirayAccent)
                    }
                    if !specs.isEmpty {
                        Text(specs.joined(separator: "  ·  "))
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                    }
                }
                if let genres = metadata?.genres, !genres.isEmpty {
                    Text(genres.joined(separator: uiText("、", ", ")))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
                if !overview.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(overview)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.9))
                            .lineSpacing(3)
                            .lineLimit(expanded ? nil : 4)
                            .fixedSize(horizontal: false, vertical: true)
                        if overview.count > 110 {
                            Button(expanded ? uiText("收起") : uiText("更多")) { expanded.toggle() }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.orbirayAccent)
                        }
                    }
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, topClearance)
        .padding(.horizontal, horizontalPadding)
        .padding(.bottom, 22)
        .frame(width: width, alignment: .bottomLeading)
        .frame(minHeight: minHeight, alignment: .bottomLeading)
        .background {
            Color.black
                .overlay {
                    if let picture = decodedBackdropImage ?? decodedPhoneHeroImage {
                        picture.resizable().scaledToFill()
                    } else { heroBackdrop }
                }
                .clipped()
                .overlay(
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.28), location: 0.0),
                            .init(color: .clear, location: 0.38),
                            .init(color: .black.opacity(0.78), location: 0.78),
                            .init(color: .black, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .clipped()
    }

    private var phoneDetail: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let metrics = AdaptiveLayoutMetrics.resolve(
                width: width,
                height: geo.size.height,
                horizontalSizeClassIsRegular: horizontalSizeClass == .regular,
                verticalSizeClassIsCompact: verticalSizeClass == .compact
            )
            let safeHorizontalInset = max(metrics.horizontalMargin, max(geo.safeAreaInsets.leading, geo.safeAreaInsets.trailing) + 16)
            ScrollView {
                VStack(spacing: metrics.isExpandedOrLarger ? 22 : 18) {
                    if metrics.usesSplitDetailHero {
                        let heroMinHeight = min(440, max(290, geo.size.height * 0.50))
                        let headerClearance = max(72, geo.safeAreaInsets.top + 66)
                        expandedPhoneHero(
                            width: width,
                            minHeight: heroMinHeight,
                            topClearance: headerClearance,
                            horizontalPadding: safeHorizontalInset
                        )
                    } else {
                        let height = min(width * 1.02, max(240, geo.size.height * 0.56))
                        Color.black.frame(width: width, height: height)
                            .overlay {
                                if let picture = decodedPhoneHeroImage {
                                    picture.resizable().scaledToFill()
                                } else { heroBackdrop }
                            }.clipped()
                            .overlay(LinearGradient(colors: [.black.opacity(0.26), .clear, .clear, .black], startPoint: .top, endPoint: .bottom))
                            .overlay(alignment: .bottom) {
                                heroTitleOrLogo(maxWidth: width - 48, maxHeight: 72, centered: true)
                                    .padding(.horizontal, 20)
                            }
                        phoneInfo
                    }
                    if isTVSeasonMode { tvSeasonEpisodesStrip(inset: safeHorizontalInset) }
                    castSection(inset: safeHorizontalInset)
                    if !isTVSeasonMode { movieSiblingPostersStrip(inset: safeHorizontalInset) }
                }.frame(width: width).padding(.bottom, 32)
            }.ignoresSafeArea(edges: .top)
            .safeAreaInset(edge: .top, spacing: 0) {
                phoneHeader
                    .padding(.horizontal, metrics.isExpandedOrLarger ? 8 : 0)
                    .padding(.bottom, 4)
            }
            .onChange(of: initialEntry.relativePath) { _, _ in
            if activeEntry.relativePath != initialEntry.relativePath {
                activeEntry = initialEntry
            }
        }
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
        .onChange(of: initialEntry.relativePath) { _, _ in
            if activeEntry.relativePath != initialEntry.relativePath {
                activeEntry = initialEntry
            }
        }
        .onChange(of: activeEntry.relativePath) { _, _ in
            isMarkedWatched = resolvedWatchedState(for: activeEntry)
            if let checkBookmark = isEntryBookmarked {
                isBookmarked = checkBookmark(activeEntry)
            }
            if let checkFavorite = isEntryFavorited {
                isFavorited = checkFavorite(activeEntry)
            }
            showDesktopOverviewExpanded = false
        }
        .onChange(of: initialBookmarked) { _, newValue in
            if isEntryBookmarked == nil { isBookmarked = newValue }
        }
        .onChange(of: initialFavorited) { _, newValue in
            if isEntryFavorited == nil { isFavorited = newValue }
        }
        .sheet(isPresented: $showMediaInfo) {
            mediaInfoSheet
        }
        .confirmationDialog(
            uiText("删除已下载的离线文件？", "Delete downloaded offline file?"),
            isPresented: Binding(
                get: { pendingDeleteOfflineEntry != nil },
                set: { if !$0 { pendingDeleteOfflineEntry = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteOfflineEntry
        ) { entry in
            Button(uiText("删除离线缓存", "Delete Offline Copy"), role: .destructive) {
                onToggleOfflineDownload?(entry)
                pendingDeleteOfflineEntry = nil
            }
            Button(uiText("取消", "Cancel"), role: .cancel) {
                pendingDeleteOfflineEntry = nil
            }
        } message: { entry in
            Text(entry.name)
        }
        .task(id: "\((isTVSeasonMode || isSameTitleCollection) ? "same" : activeEntry.relativePath)#\(metadataReloadToken)") {
            guard let loader = onLoadMetadata else { return }
            if (isTVSeasonMode || isSameTitleCollection), metadata != nil, loadedMetadataToken == metadataReloadToken {
                return
            }
            let targetEntry = activeEntry
            let loaded = await loader(targetEntry, siblingEntries)
            guard !Task.isCancelled else { return }
            await applyLoadedMetadata(loaded, token: metadataReloadToken)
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
                        DetailStillImageCache.shared.removeAll()
                        stillGeneration &+= 1
                        let matchesActive = versions(for: activeEntry).contains(where: { $0.relativePath == targetEntry.relativePath })
                        if matchesActive || isTVSeasonMode {
                            await applyLoadedMetadata(updated, token: metadataReloadToken)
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

    private var mediaInfoSheet: some View {
        NavigationStack {
            List {
                Section(uiText("文件信息", "File")) {
                    LabeledContent(uiText("文件名", "Filename"), value: activeEntry.name)
                    LabeledContent(uiText("来源", "Source"), value: sourceLabel)
                    if !activeEntry.relativePath.isEmpty && activeEntry.relativePath != activeEntry.name {
                        LabeledContent(uiText("路径", "Path"), value: activeEntry.relativePath)
                    }
                    if activeEntry.size > 0 {
                        LabeledContent(
                            uiText("体积", "Size"),
                            value: ByteCountFormatter.string(fromByteCount: Int64(min(activeEntry.size, UInt64(Int64.max))), countStyle: .file)
                        )
                    }
                }
                Section(uiText("音画规格", "Technical Specs")) {
                    if let res = parsed.resolution { LabeledContent(uiText("分辨率", "Resolution"), value: res) }
                    if let hdr = parsed.hdrTag { LabeledContent("HDR", value: hdr) }
                    if let codec = parsed.codec { LabeledContent(uiText("视频编码", "Video Codec"), value: codec) }
                    if let audio = parsed.audioTag { LabeledContent(uiText("音频", "Audio"), value: audio) }
                    if let fmt = parsed.format { LabeledContent(uiText("来源格式", "Format"), value: fmt) }
                    if let runtime = activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText {
                        LabeledContent(uiText("时长", "Runtime"), value: runtime)
                    }
                    let subs = VideoFilenameMetadataParser.subtitleChoices(for: activeEntry, in: siblingEntries)
                    if !subs.isEmpty {
                        LabeledContent(uiText("同目录外挂字幕", "External Subtitles"), value: subs.map(\.name).joined(separator: "\n"))
                    }
                }
                if let year = metadata?.year ?? parsed.year {
                    Section(uiText("元数据", "Metadata")) {
                        LabeledContent(uiText("年份", "Year"), value: year)
                        if let rating = metadata?.rating { LabeledContent("TMDB", value: rating) }
                        if let cert = metadata?.contentRating { LabeledContent(uiText("分级", "Rating"), value: cert) }
                        if let genres = metadata?.genres, !genres.isEmpty {
                            LabeledContent(uiText("类型", "Genres"), value: genres.joined(separator: uiText("、", ", ")))
                        }
                    }
                }
            }
            .navigationTitle(uiText("媒体信息", "Media Info"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(uiText("完成", "Done")) { showMediaInfo = false }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 380)
        #endif
    }

    private var desktopDetail: some View {
        let parsedEntry = parsed
        let descriptors = activeVersionDescriptors
        let currentVersion = descriptors.first(where: { $0.entry.relativePath == activeEntry.relativePath }) ?? descriptors.first
        #if os(tvOS)
        let isTV = true
        let contentInset: CGFloat = 60
        let heroHeight: CGFloat = 620
        #else
        let isTV = false
        let contentInset: CGFloat = 24
        let heroHeight: CGFloat = 430
        #endif
        return VStack(spacing: 0) {
            // 1. macOS 顶部导航栏：左 `< 影片名`，右 书签 + 更多（tvOS 使用系统导航返回，避免双重顶栏）
            #if !os(tvOS)
            HStack(spacing: 12) {
                Button(action: onBack) {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Text(displayTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                HStack(spacing: 16) {
                    if supportsBookmarkToggle {
                        Button {
                            toggleBookmarked()
                        } label: {
                            Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(isBookmarked ? Color.orbirayAccent : .white.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                    }

                    Menu {
                        Button(primaryPlayTitle) { onPlay(activeEntry) }
                        if activeProgressSnapshot != nil, let onPlayFromBeginning {
                            Button(uiText("从头播放", "Play from Beginning")) { onPlayFromBeginning(activeEntry) }
                        }
                        if !descriptors.isEmpty {
                            Menu(uiText("选择版本（\(descriptors.count)）", "Select Version (\(descriptors.count))")) {
                                versionMenuItems(descriptors)
                            }
                        }
                        if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                            Button(uiText("修改元数据 / 重新匹配…")) {
                                editingMetadataEntry = activeEntry
                            }
                        }
                        if let onInvalidateMetadata {
                            Button(uiText("清除缓存并重新刮削")) {
                                let item = activeEntry
                                Task {
                                    await onInvalidateMetadata(item)
                                    DetailStillImageCache.shared.removeAll()
                                    siblingPosters.removeValue(forKey: item.relativePath)
                                    stillGeneration &+= 1
                                    metadataReloadToken &+= 1
                                }
                            }
                        }
                        Divider()
                        if onToggleWatched != nil {
                            Button(activeIsWatched ? uiText("标记为未观看") : uiText("标记为已观看")) { toggleWatched(for: activeEntry) }
                        }
                        if isTVSeasonMode, let season = selectedSeason ?? activeSeasonEpisode?.season, let onSetSeasonWatched {
                            let allWatched = episodeSlotRepresentatives.allSatisfy { resolvedWatchedState(for: $0) }
                            Button(allWatched ? uiText("将本季标为未看", "Mark Season Unwatched") : uiText("将本季标为已看", "Mark Season Watched")) {
                                onSetSeasonWatched(season, !allWatched)
                                if isEntryWatched == nil {
                                    for ep in siblingEntries where ep.isPlayableVideo {
                                        localWatchedOverrides[ep.relativePath] = !allWatched
                                    }
                                    isMarkedWatched = !allWatched
                                }
                                watchedRefreshTick &+= 1
                            }
                        }
                        if supportsBookmarkToggle {
                            Button(isBookmarked ? uiText("移出待看清单", "Remove from Watchlist") : uiText("加入待看清单", "Add to Watchlist")) { toggleBookmarked() }
                        }
                        if supportsFavoriteToggle {
                            Button(isFavorited ? uiText("取消收藏") : uiText("加入收藏")) { toggleFavorited() }
                        }
                        Button(uiText("媒体信息")) { showMediaInfo = true }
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
            #endif

            // 中间滚动内容：Hero + 演员和工作人员 + 同目录横向海报墙
            ScrollView {
                VStack(alignment: .leading, spacing: isTV ? 42 : 26) {
                    // 2. 全宽 Hero 区域
                    ZStack(alignment: .bottomLeading) {
                        heroBackdrop
                            .frame(height: heroHeight)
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

                        HStack(alignment: .bottom, spacing: isTV ? 48 : 28) {
                            // 左下：Clearlogo/标题 + 白色「播放/继续播放」大按钮 + 动作按钮
                            VStack(alignment: .leading, spacing: isTV ? 18 : 12) {
                                heroTitleOrLogo(maxWidth: isTV ? 460 : 260, maxHeight: isTV ? 96 : 74)

                                Button {
                                    onPlay(activeEntry)
                                } label: {
                                    VStack(spacing: 4) {
                                        Label(primaryPlayTitle, systemImage: "play.fill")
                                            .font(isTV ? .headline : .system(size: 14, weight: .semibold))
                                        if let frac = activeProgressFraction {
                                            GeometryReader { g in
                                                Capsule().fill(.black.opacity(0.18))
                                                    .overlay(alignment: .leading) {
                                                        Capsule().fill(Color.orbirayAccent).frame(width: g.size.width * frac)
                                                    }
                                            }
                                            .frame(width: isTV ? 180 : 120, height: 3)
                                        }
                                    }
                                    #if os(tvOS)
                                    .frame(maxWidth: .infinity, minHeight: 54)
                                    #else
                                    .foregroundStyle(.black)
                                    .frame(width: 224, height: 40)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    #endif
                                }
                                #if os(tvOS)
                                .buttonStyle(.borderedProminent)
                                .tint(.white)
                                .foregroundStyle(.black)
                                #else
                                .buttonStyle(.plain)
                                #endif

                                if activeProgressSnapshot != nil, let onPlayFromBeginning {
                                    Button {
                                        onPlayFromBeginning(activeEntry)
                                    } label: {
                                        Label(uiText("从头播放", "Play from Beginning"), systemImage: "arrow.counterclockwise")
                                            .font(isTV ? .callout : .system(size: 12, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.84))
                                    }
                                    #if !os(tvOS)
                                    .buttonStyle(.plain)
                                    #endif
                                }

                                if let currentVersion {
                                    Menu {
                                        versionMenuItems(descriptors)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "square.stack.3d.up")
                                                .font(.system(size: isTV ? 16 : 11.5, weight: .semibold))
                                            Text(currentVersion.shortBadge)
                                                .font(isTV ? .callout.weight(.medium) : .system(size: 12, weight: .medium))
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            Text("\(descriptors.count)")
                                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.white.opacity(0.14), in: Capsule())
                                            Image(systemName: "chevron.up.chevron.down")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.68))
                                        }
                                        #if os(tvOS)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        #else
                                        .foregroundStyle(.white.opacity(0.92))
                                        .padding(.horizontal, 10)
                                        .frame(width: 224, height: 32)
                                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        #endif
                                    }
                                    #if !os(tvOS)
                                    .menuStyle(.borderlessButton)
                                    #endif
                                }

                                // 快捷动作图标按钮
                                HStack(spacing: isTV ? 10 : 7) {
                                    if onToggleWatched != nil {
                                        let watched = activeIsWatched
                                        infuseActionButton(
                                            systemImage: watched ? "eye.fill" : "eye",
                                            isActive: watched,
                                            helpText: watched ? uiText("标记为未观看") : uiText("标记为已观看")
                                        ) {
                                            toggleWatched(for: activeEntry)
                                        }
                                    }
                                    #if !os(tvOS)
                                    if onToggleOfflineDownload != nil, let state = offlineStatus?(activeEntry) {
                                        let meta = offlineActionMeta(for: state)
                                        infuseActionButton(
                                            systemImage: meta.icon,
                                            isActive: meta.active,
                                            helpText: meta.help
                                        ) {
                                            handleOfflineButtonTap(for: activeEntry)
                                        }
                                    }
                                    #endif
                                    if supportsBookmarkToggle {
                                        infuseActionButton(
                                            systemImage: isBookmarked ? "bookmark.fill" : "bookmark",
                                            isActive: isBookmarked,
                                            helpText: uiText("待看清单", "Watchlist")
                                        ) {
                                            toggleBookmarked()
                                        }
                                    }
                                    infuseActionButton(
                                        systemImage: "film",
                                        isActive: showMediaInfo,
                                        helpText: uiText("媒体信息")
                                    ) {
                                        showMediaInfo = true
                                    }
                                    if supportsFavoriteToggle {
                                        infuseActionButton(
                                            systemImage: isFavorited ? "star.fill" : "star",
                                            isActive: isFavorited,
                                            helpText: uiText("收藏")
                                        ) {
                                            toggleFavorited()
                                        }
                                    }
                                    #if os(tvOS)
                                    if (onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil) || onInvalidateMetadata != nil {
                                        Menu {
                                            if onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                                                Button(uiText("修改元数据 / 重新匹配…", "Edit Metadata…")) {
                                                    editingMetadataEntry = activeEntry
                                                }
                                            }
                                            if let onInvalidateMetadata {
                                                Button(uiText("清除缓存并重新刮削", "Clear Cache & Rescrape")) {
                                                    let item = activeEntry
                                                    Task {
                                                        await onInvalidateMetadata(item)
                                                        DetailStillImageCache.shared.removeAll()
                                                        siblingPosters.removeValue(forKey: item.relativePath)
                                                        stillGeneration &+= 1
                                                        metadataReloadToken &+= 1
                                                    }
                                                }
                                            }
                                        } label: {
                                            Image(systemName: "ellipsis")
                                                .font(.system(size: 18, weight: .semibold))
                                                .frame(width: 44, height: 42)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    #endif
                                }
                            }
                            .frame(width: isTV ? 440 : 224, alignment: .leading)

                            // 右下：电视剧分集标题 + 元数据与边框徽标 + 可展开简介 + 单一 TMDB 评分徽章
                            VStack(alignment: .leading, spacing: isTV ? 14 : 9) {
                                if let heading = activeEpisodeHeading {
                                    Text(heading)
                                        .font(isTV ? .title2.bold() : .system(size: 16, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.96))
                                        .lineLimit(2)
                                }

                                HStack(spacing: 10) {
                                    if let runtime = activeEpisodeMetadata?.runtimeText ?? metadata?.runtimeText {
                                        Text(runtime)
                                            .font(isTV ? .callout : .system(size: 12))
                                            .foregroundStyle(.white.opacity(0.78))
                                    }
                                    if let dateText = VideoFilenameMetadataParser.formatAirDate(activeEpisodeMetadata?.airDate)
                                        ?? metadata?.year ?? parsedEntry.year {
                                        Text(dateText)
                                            .font(isTV ? .callout : .system(size: 12))
                                            .foregroundStyle(.white.opacity(0.78))
                                    }
                                    if let mpaa = metadata?.contentRating {
                                        outlinedSpecTag(mpaa)
                                    }
                                    ForEach(techSpecPills, id: \.self) { tag in
                                        outlinedSpecTag(tag)
                                    }
                                    if let genres = metadata?.genres, !genres.isEmpty {
                                        Text(genres.joined(separator: uiText("，", ", ")))
                                            .font(isTV ? .callout : .system(size: 12))
                                            .foregroundStyle(.white.opacity(0.74))
                                            .lineLimit(1)
                                    } else if let fmt = parsedEntry.format {
                                        outlinedSpecTag(fmt)
                                    }
                                }

                                let effectiveOverview = (activeEpisodeMetadata?.overview?.isEmpty == false ? activeEpisodeMetadata?.overview : nil)
                                    ?? metadata?.overview
                                if let overview = effectiveOverview, !overview.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(overview)
                                            .font(isTV ? .body : .system(size: 12.5))
                                            .foregroundStyle(.white.opacity(0.88))
                                            .lineSpacing(3)
                                            .lineLimit(showDesktopOverviewExpanded ? nil : 3)
                                        if overview.count > 100 {
                                            Button(showDesktopOverviewExpanded ? uiText("收起", "Less") : uiText("展开简介", "More")) {
                                                showDesktopOverviewExpanded.toggle()
                                            }
                                            .font(isTV ? .caption : .system(size: 11.5, weight: .medium))
                                            .foregroundStyle(Color.orbirayAccent)
                                            #if !os(tvOS)
                                            .buttonStyle(.plain)
                                            #endif
                                        }
                                    }
                                } else {
                                    Text(uiText("点击左侧「播放」开始观看。支持同目录 .nfo 简介、演员表与背景图自动读取。"))
                                        .font(isTV ? .body : .system(size: 12.5))
                                        .foregroundStyle(.white.opacity(0.68))
                                        .lineLimit(2)
                                }

                                // 单一 TMDB 评分徽章（不再与上方重复显示 ★）
                                if let rating = metadata?.rating {
                                    HStack(spacing: 6) {
                                        Text("TMDB")
                                            .font(.system(size: isTV ? 13 : 8.5, weight: .heavy, design: .rounded))
                                            .foregroundStyle(Color(red: 0.25, green: 0.85, blue: 0.78))
                                            .padding(.horizontal, isTV ? 8 : 4)
                                            .padding(.vertical, isTV ? 3 : 2)
                                            .background(Color(red: 0.08, green: 0.24, blue: 0.30), in: RoundedRectangle(cornerRadius: 4))
                                        Text(rating)
                                            .font(isTV ? .callout.bold().monospacedDigit() : .system(size: 12, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(.white.opacity(0.88))
                                    }
                                    .padding(.top, 2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)
                        }
                        .padding(.horizontal, contentInset)
                        .padding(.bottom, isTV ? 34 : 22)
                    }

                    if isTVSeasonMode {
                        tvSeasonEpisodesStrip(inset: contentInset)
                        castSection(inset: contentInset)
                            .padding(.bottom, isTV ? 48 : 24)
                    } else {
                        castSection(inset: contentInset)
                        movieSiblingPostersStrip(inset: contentInset)
                    }
                }
            }

            // 5. macOS 底部技术规格状态栏
            #if !os(tvOS)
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
            #endif
        }
        .background(Color(white: 0.08))
    }

    @ViewBuilder
    private func castSection(inset: CGFloat = 24) -> some View {
        if let rawCast = metadata?.cast, !rawCast.isEmpty {
            let cast: [VideoCastMember] = {
                var seen = Set<String>()
                return rawCast.filter { seen.insert($0.id).inserted }
            }()
            #if os(tvOS)
            let avatarSize: CGFloat = 132
            let itemWidth: CGFloat = 148
            #else
            let avatarSize: CGFloat = 72
            let itemWidth: CGFloat = 80
            #endif
            PagedShelf(
                ids: cast.map(\.id),
                cardWidth: itemWidth,
                spacing: 16,
                inset: inset,
                label: uiText("演员和工作人员", "Cast & Crew")
            ) {
                Text(uiText("演员和工作人员", "Cast & Crew"))
                    #if os(tvOS)
                    .font(.title3.weight(.semibold))
                    #else
                    .font(.system(size: 15, weight: .semibold))
                    #endif
                    .foregroundStyle(.white.opacity(0.92))
            } content: {
                ForEach(cast) { person in
                    CastMemberCardView(
                        person: person,
                        avatarSize: avatarSize,
                        itemWidth: itemWidth,
                        placeholderIcon: castPlaceholderIcon(for: person.kind),
                        onSelect: onSelectCastMember.map { action in { action(person.name) } }
                    )
                    .id(person.id)
                }
            }
        }
    }

    @MainActor
    private func applyLoadedMetadata(_ loaded: VideoEntryDetailMetadata?, token: UInt64) async {
        metadata = loaded
        loadedMetadataToken = token
        if let eps = loaded?.episodes, !eps.isEmpty {
            var dict: [EpisodeLookupKey: VideoEpisodeMetadata] = Dictionary(minimumCapacity: eps.count)
            for ep in eps {
                dict[EpisodeLookupKey(season: ep.season, episode: ep.episode)] = ep
            }
            episodeMetaIndex = dict
        } else {
            episodeMetaIndex = [:]
        }
        let backdropData = loaded?.backdropData
        let phoneData = loaded?.backdropData ?? loaded?.posterData
        let logoData = loaded?.logoData
        let (decodedBackdrop, decodedPhone, decodedLogo) = await Task.detached(priority: .userInitiated) {
            let b = backdropData.flatMap { DetailImageDecoder.decodePlatformImage($0, maxPixelSize: 1280) }.map(SendablePlatformImage.init)
            let p: SendablePlatformImage?
            if let phoneData {
                p = (phoneData == backdropData) ? b : DetailImageDecoder.decodePlatformImage(phoneData, maxPixelSize: 1080).map(SendablePlatformImage.init)
            } else {
                p = nil
            }
            let l = logoData.flatMap { DetailImageDecoder.decodePlatformImage($0, maxPixelSize: 640) }.map(SendablePlatformImage.init)
            return (b, p, l)
        }.value
        guard !Task.isCancelled else { return }
        decodedBackdropImage = decodedBackdrop.map { DetailImageDecoder.swiftUIImage($0.image) }
        decodedPhoneHeroImage = decodedPhone.map { DetailImageDecoder.swiftUIImage($0.image) }
        decodedLogoImage = decodedLogo.map { DetailImageDecoder.swiftUIImage($0.image) }
    }

    @ViewBuilder
    private func tvSeasonEpisodesStrip(inset: CGFloat = 24) -> some View {
        let episodes = episodeSlotRepresentatives
        if !episodes.isEmpty {
            let currentSeason = selectedSeason ?? activeSeasonEpisode?.season ?? 1
            let allWatched = episodes.allSatisfy { resolvedWatchedState(for: $0) }
            let selectedSlotPath: String = {
                if let activeSE = parsedSeasonEpisodeByPath[activeEntry.relativePath],
                   let primary = episodeVersionsByKey[EpisodeLookupKey(season: activeSE.season, episode: activeSE.episode)]?.first {
                    return primary.relativePath
                }
                return activeEntry.relativePath
            }()
            EpisodeCarousel(
                season: currentSeason,
                episodes: episodes,
                selected: selectedSlotPath,
                availableSeasons: availableSeasons,
                onSelectSeason: onSelectSeason,
                onToggleSeasonWatched: onSetSeasonWatched.map { handler in
                    { watched in
                        handler(currentSeason, watched)
                        if isEntryWatched == nil {
                            for ep in siblingEntries where ep.isPlayableVideo {
                                localWatchedOverrides[ep.relativePath] = watched
                            }
                            isMarkedWatched = watched
                        }
                        watchedRefreshTick &+= 1
                    }
                },
                allEpisodesWatched: allWatched,
                inset: inset
            ) { item in
                let se = parsedSeasonEpisodeByPath[item.relativePath]
                let slotVersions = se.flatMap { episodeVersionsByKey[EpisodeLookupKey(season: $0.season, episode: $0.episode)] } ?? [item]
                let isSelected = slotVersions.contains(where: { $0.relativePath == activeEntry.relativePath })
                let targetEntry = isSelected ? activeEntry : item
                let epNum = se?.episode ?? 0
                let epMeta = episodeMetadata(for: item)
                let epTitle = episodeDisplayTitle(for: targetEntry, epMeta: epMeta, se: se)
                let cardLabel = epNum > 0 ? "\(epNum). \(epTitle)" : epTitle
                let epSeason = epMeta?.season ?? se?.season ?? 1
                let epIdentity = epMeta?.showIdentity ?? ""
                let stillKey = "\(epIdentity)#s\(epSeason)e\(epNum)#\(item.relativePath)#\(epMeta?.stillURLString ?? "")#\(metadataReloadToken)#\(stillGeneration)"

                EpisodeStillCardView(
                    item: targetEntry,
                    cardLabel: cardLabel,
                    isSelected: isSelected,
                    isWatched: resolvedWatchedState(for: targetEntry),
                    progressFraction: progressFraction(for: targetEntry),
                    versionCount: slotVersions.count,
                    stillKey: stillKey,
                    season: epSeason,
                    episode: epNum,
                    stillURLString: epMeta?.stillURLString,
                    showIdentity: epMeta?.showIdentity,
                    hasSeasonEpisode: se != nil,
                    onLoadStill: onLoadEpisodeStill,
                    onSelect: {
                        if !isSelected {
                            activeEntry = item
                        }
                    },
                    onPlay: {
                        if !isSelected {
                            activeEntry = item
                            onPlay(item)
                        } else {
                            onPlay(activeEntry)
                        }
                    },
                    onToggleWatched: onToggleWatched != nil ? { toggleWatched(for: targetEntry) } : nil,
                    onEditMetadata: (onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil) ? { editingMetadataEntry = targetEntry } : nil,
                    onInvalidateMetadata: onInvalidateMetadata.map { invalidate in
                        {
                            Task {
                                await invalidate(targetEntry)
                                DetailStillImageCache.shared.removeAll()
                                siblingPosters.removeValue(forKey: targetEntry.relativePath)
                                stillGeneration &+= 1
                                metadataReloadToken &+= 1
                            }
                        }
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func movieSiblingPostersStrip(inset: CGFloat = 24) -> some View {
        let items = (!movieRepresentativeSiblings.isEmpty || isSameTitleCollection)
            ? movieRepresentativeSiblings
            : siblingVideos
        if items.count > 1 {
            VStack(alignment: .leading, spacing: 12) {
                Text(folderTitle)
                    #if os(tvOS)
                    .font(.title3.weight(.semibold))
                    #else
                    .font(.system(size: 15, weight: .semibold))
                    #endif
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, inset)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(items) { item in
                            let groupVersions = versions(for: item)
                            let isSelected = groupVersions.contains(where: { $0.relativePath == activeEntry.relativePath })
                            let displayItem = isSelected ? activeEntry : item
                            let preloadedData = isSelected
                                ? (metadata?.posterData ?? siblingPosters[item.relativePath] ?? metadata?.backdropData)
                                : siblingPosters[item.relativePath]
                            SiblingPosterCardView(
                                item: item,
                                displayItem: displayItem,
                                isSelected: isSelected,
                                isMarkedWatched: resolvedWatchedState(for: displayItem),
                                selectedTitle: isSelected ? displayTitle : nil,
                                selectedYear: isSelected ? metadata?.year : nil,
                                preloadedPosterData: preloadedData,
                                reloadKey: "\(item.relativePath)#\(stillGeneration)#\(preloadedData?.count ?? 0)",
                                onLoadPoster: onLoadSiblingPoster,
                                onSelect: { activeEntry = item },
                                onEditMetadata: (onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil) ? { editingMetadataEntry = item } : nil,
                                onInvalidateMetadata: onInvalidateMetadata.map { invalidate -> () -> Void in
                                    {
                                        Task<Void, Never> {
                                            await invalidate(item)
                                            DetailStillImageCache.shared.removeAll()
                                            siblingPosters.removeValue(forKey: item.relativePath)
                                            stillGeneration &+= 1
                                            if versions(for: activeEntry).contains(where: { $0.relativePath == item.relativePath }) {
                                                metadataReloadToken &+= 1
                                            }
                                        }
                                    }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, inset)
                }
            }
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var heroBackdrop: some View {
        if let img = decodedBackdropImage {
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
            #if os(tvOS)
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isActive ? Color.orbirayAccent : Color.white.opacity(0.92))
                .frame(width: 44, height: 42)
            #else
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isActive ? Color.orbirayAccent : Color.white.opacity(0.88))
                .frame(width: 39, height: 34)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            #endif
        }
        #if os(tvOS)
        .buttonStyle(.bordered)
        #else
        .buttonStyle(.plain)
        .help(helpText)
        #endif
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
}

#if os(macOS)
private typealias DetailPlatformImage = NSImage
#else
private typealias DetailPlatformImage = UIImage
#endif

private struct SendablePlatformImage: @unchecked Sendable {
    let image: DetailPlatformImage
}

private enum DetailImageDecoder {
    /// 使用 ImageIO 在后台线程直接降采样并立即解压像素（`kCGImageSourceShouldCacheImmediately`），
    /// 彻底避免 CoreAnimation 在首帧渲染时阻塞主线程解压全尺寸大图。
    static func decodePlatformImage(_ data: Data, maxPixelSize: Int = 640) -> DetailPlatformImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(120, maxPixelSize)
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                #if os(macOS)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                #else
                return UIImage(cgImage: cgImage)
                #endif
            }
        }
        #if os(macOS)
        return NSImage(data: data)
        #else
        return UIImage(data: data)
        #endif
    }

    static func swiftUIImage(_ image: DetailPlatformImage) -> Image {
        #if os(macOS)
        return Image(nsImage: image)
        #else
        return Image(uiImage: image)
        #endif
    }
}

/// 三端共用的演职员圆形头像卡片（带内存缓存 + 点击跳转搜索关联作品）。
private struct CastMemberCardView: View {
    let person: VideoCastMember
    let avatarSize: CGFloat
    let itemWidth: CGFloat
    let placeholderIcon: String
    let onSelect: (() -> Void)?

    @State private var avatarImage: Image?

    private var cacheKey: String {
        "cast#\(person.profilePath ?? "")"
    }

    var body: some View {
        let card = VStack(alignment: .center, spacing: 6) {
            ZStack {
                Circle().fill(Color(white: 0.22))
                if let avatarImage {
                    avatarImage
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: placeholderIcon)
                        .font(.system(size: avatarSize * 0.38, weight: .light))
                        .foregroundStyle(Color(white: 0.56))
                }
            }
            .frame(width: avatarSize, height: avatarSize)
            .clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(0.14), lineWidth: 0.8))

            Text(person.name)
                #if os(tvOS)
                .font(.caption.weight(.medium))
                #else
                .font(.system(size: 11.5, weight: .medium))
                #endif
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
                .multilineTextAlignment(.center)

            Text(uiText(person.role))
                #if os(tvOS)
                .font(.caption2)
                #else
                .font(.system(size: 10))
                #endif
                .foregroundStyle(.white.opacity(0.54))
                .lineLimit(1)
                .multilineTextAlignment(.center)
        }
        .frame(width: itemWidth, alignment: .top)

        Group {
            if let onSelect {
                Button(action: onSelect) { card.contentShape(Rectangle()) }
                #if os(tvOS)
                .buttonStyle(.card)
                #else
                .buttonStyle(.plain)
                #endif
            } else {
                card
            }
        }
        .task(id: person.profilePath) {
            guard let path = person.profilePath, path.hasPrefix("/") else { return }
            if let cached = DetailStillImageCache.shared.image(forKey: cacheKey) {
                avatarImage = DetailImageDecoder.swiftUIImage(cached)
                return
            }
            guard let url = URL(string: "https://image.tmdb.org/t/p/w185" + path) else { return }
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !Task.isCancelled else { return }
            let decoded = await Task.detached(priority: .utility) {
                DetailImageDecoder.decodePlatformImage(data, maxPixelSize: 220).map(SendablePlatformImage.init)
            }.value
            guard !Task.isCancelled, let decoded else { return }
            DetailStillImageCache.shared.setImage(decoded.image, forKey: cacheKey)
            avatarImage = DetailImageDecoder.swiftUIImage(decoded.image)
        }
    }
}

/// 独立持有单张同目录电影海报 `@State` 的卡片：后台降采样异步解码并复用缓存，三端均支持焦点导航。
private struct SiblingPosterCardView: View {
    let item: VFSEntry
    let displayItem: VFSEntry
    let isSelected: Bool
    let isMarkedWatched: Bool
    let selectedTitle: String?
    let selectedYear: String?
    let preloadedPosterData: Data?
    let reloadKey: String
    let onLoadPoster: ((VFSEntry) async -> Data?)?
    let onSelect: () -> Void
    let onEditMetadata: (() -> Void)?
    let onInvalidateMetadata: (() -> Void)?

    @State private var posterImage: Image?
    @State private var posterLoadedKey: String = ""

    private var cacheKey: String {
        "sibling#\(reloadKey)"
    }

    var body: some View {
        let itemParsed = VideoFilenameMetadataParser.parse(filename: displayItem.name)
        let rendered: Image? = {
            if let hit = DetailStillImageCache.shared.image(forKey: cacheKey) {
                return DetailImageDecoder.swiftUIImage(hit)
            }
            return posterLoadedKey == cacheKey ? posterImage : nil
        }()
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let rendered {
                            rendered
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
                    #if os(tvOS)
                    .frame(width: 210, height: 315)
                    #else
                    .frame(width: 108, height: 162)
                    #endif
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isSelected ? Color.orbirayAccent : Color.white.opacity(0.1), lineWidth: isSelected ? 2 : 0.6)
                    )

                    if !isMarkedWatched {
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: 0))
                            path.addLine(to: CGPoint(x: 16, y: 0))
                            path.addLine(to: CGPoint(x: 16, y: 16))
                            path.closeSubpath()
                        }
                        .fill(Color.orbirayAccent)
                        .frame(width: 16, height: 16)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .padding(2)
                    }
                }

                Text(selectedTitle ?? TMDBMetadataCacheService.extractSearchQuery(from: item.name).title)
                    #if os(tvOS)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    #else
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    #endif
                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : 0.82))
                    .lineLimit(2)

                if let yr = selectedYear ?? itemParsed.year {
                    Text(yr)
                        #if os(tvOS)
                        .font(.caption)
                        #else
                        .font(.system(size: 10.5))
                        #endif
                        .foregroundStyle(.white.opacity(0.48))
                }
            }
            #if os(tvOS)
            .frame(width: 210, alignment: .topLeading)
            #else
            .frame(width: 108, alignment: .topLeading)
            #endif
            .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
        .contextMenu {
            if let onEditMetadata {
                Button(action: onEditMetadata) {
                    Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
                }
            }
            if let onInvalidateMetadata {
                Button(action: onInvalidateMetadata) {
                    Label(uiText("清除缓存并重新刮削"), systemImage: "arrow.clockwise")
                }
            }
        }
        .task(id: cacheKey) {
            let key = cacheKey
            if let cached = DetailStillImageCache.shared.image(forKey: key) {
                posterImage = DetailImageDecoder.swiftUIImage(cached)
                posterLoadedKey = key
                return
            }
            let rawData: Data?
            if let preloadedPosterData, !preloadedPosterData.isEmpty {
                rawData = preloadedPosterData
            } else if let loader = onLoadPoster {
                rawData = await loader(item)
            } else {
                rawData = nil
            }
            guard !Task.isCancelled, let rawData, !rawData.isEmpty else {
                posterImage = nil
                posterLoadedKey = key
                return
            }
            let decoded = await Task.detached(priority: .utility) {
                DetailImageDecoder.decodePlatformImage(rawData, maxPixelSize: 360).map(SendablePlatformImage.init)
            }.value
            guard !Task.isCancelled, let decoded else { return }
            DetailStillImageCache.shared.setImage(decoded.image, forKey: key)
            posterImage = DetailImageDecoder.swiftUIImage(decoded.image)
            posterLoadedKey = key
        }
    }
}

/// 线程安全已解码分集剧照内存缓存，避免往返滚动 200+ 集时重复解码与重复回源。
private final class DetailStillImageCache: @unchecked Sendable {
    static let shared = DetailStillImageCache()
    private let cache: NSCache<NSString, DetailPlatformImage> = {
        let c = NSCache<NSString, DetailPlatformImage>()
        c.countLimit = 180
        return c
    }()

    func image(forKey key: String) -> DetailPlatformImage? {
        cache.object(forKey: key as NSString)
    }

    func setImage(_ image: DetailPlatformImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// 独立持有单张剧照 `@State` 的分集卡片：单集图片加载完成仅局部刷新当前卡片，绝不触发整个详情页重建。
private struct EpisodeStillCardView: View {
    let item: VFSEntry
    let cardLabel: String
    let isSelected: Bool
    let isWatched: Bool
    let progressFraction: Double?
    let versionCount: Int
    let stillKey: String
    let season: Int
    let episode: Int
    let stillURLString: String?
    let showIdentity: String?
    let hasSeasonEpisode: Bool
    let onLoadStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)?
    let onSelect: () -> Void
    let onPlay: () -> Void
    let onToggleWatched: (() -> Void)?
    let onEditMetadata: (() -> Void)?
    let onInvalidateMetadata: (() -> Void)?

    @State private var stillImage: Image?

    var body: some View {
        #if os(tvOS)
        let cardHeight: CGFloat = 180
        #else
        let cardHeight: CGFloat = 104
        #endif
        Button {
            #if os(tvOS)
            onPlay()
            #else
            if isSelected {
                onPlay()
            } else {
                onSelect()
            }
            #endif
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let stillImage {
                            stillImage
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
                    .frame(width: EpisodePaging.card, height: cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 4) {
                            if versionCount > 1 {
                                HStack(spacing: 3) {
                                    Image(systemName: "square.stack.3d.up")
                                        .font(.system(size: 9, weight: .semibold))
                                    Text(uiText("\(versionCount) 版本", "\(versionCount) ver"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .foregroundStyle(.white.opacity(0.95))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(.black.opacity(0.66), in: Capsule())
                                .padding(.horizontal, 6)
                                .padding(.bottom, progressFraction != nil ? 2 : 6)
                            }
                            if let frac = progressFraction, !isWatched {
                                GeometryReader { g in
                                    Color.orbirayAccent.frame(width: g.size.width * frac)
                                }
                                .frame(height: 3.5)
                                .background(.black.opacity(0.55))
                            }
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isSelected ? Color.orbirayAccent : Color.white.opacity(0.1), lineWidth: isSelected ? 2 : 0.6)
                    )

                    if !isWatched {
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: 0))
                            path.addLine(to: CGPoint(x: 16, y: 0))
                            path.addLine(to: CGPoint(x: 16, y: 16))
                            path.closeSubpath()
                        }
                        .fill(Color.orbirayAccent)
                        .frame(width: 16, height: 16)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .padding(2)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.9))
                            .shadow(radius: 2)
                            .padding(5)
                    }
                }

                Text(cardLabel)
                    #if os(tvOS)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    #else
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    #endif
                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : 0.84))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: EpisodePaging.card, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
        .contextMenu {
            Button(uiText("立即播放"), action: onPlay)
            if let onToggleWatched {
                Button(isWatched ? uiText("标记为未观看") : uiText("标记为已观看"), action: onToggleWatched)
            }
            if let onEditMetadata {
                Button(action: onEditMetadata) {
                    Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
                }
            }
            if let onInvalidateMetadata {
                Button(action: onInvalidateMetadata) {
                    Label(uiText("清除缓存并重新刮削"), systemImage: "arrow.clockwise")
                }
            }
        }
        .task(id: stillKey) {
            if let cached = DetailStillImageCache.shared.image(forKey: stillKey) {
                stillImage = DetailImageDecoder.swiftUIImage(cached)
                return
            }
            stillImage = nil
            guard hasSeasonEpisode, let loader = onLoadStill else { return }
            guard let data = await loader(item, season, episode, stillURLString, showIdentity),
                  !Task.isCancelled else { return }
            let decoded = await Task.detached(priority: .utility) {
                DetailImageDecoder.decodePlatformImage(data, maxPixelSize: 420).map(SendablePlatformImage.init)
            }.value
            guard !Task.isCancelled, let decoded else { return }
            DetailStillImageCache.shared.setImage(decoded.image, forKey: stillKey)
            stillImage = DetailImageDecoder.swiftUIImage(decoded.image)
        }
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
                                    if item.season == detectedSeason { Text(uiText("推荐")).foregroundStyle(Color.orbirayAccent) }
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
                                        Text(item.isTV ? (detectedSeason.map { uiText("第 \($0) 季", "Season \($0)") } ?? uiText("选季 ›")) : uiText("电影", "Movie"))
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
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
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
