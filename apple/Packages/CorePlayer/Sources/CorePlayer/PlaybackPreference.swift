import Foundation

/// 每片/每集的持久化音轨、字幕（含显式关闭）与播放偏好。
public struct PlaybackTrackPreference: Codable, Equatable, Sendable {
    public var audioTrackId: Int?
    public var audioLanguage: String?
    public var audioTitle: String?
    /// 区分“从未配置字幕偏好”与“用户显式关闭字幕”。
    public var subtitleDisabled: Bool
    public var subtitleTrackId: Int?
    public var subtitleLanguage: String?
    public var subtitleTitle: String?
    public var playbackRate: Double?
    public var subtitleDelay: Double?
    public var audioDelay: Double?
    public var updated: Date

    public init(
        audioTrackId: Int? = nil,
        audioLanguage: String? = nil,
        audioTitle: String? = nil,
        subtitleDisabled: Bool = false,
        subtitleTrackId: Int? = nil,
        subtitleLanguage: String? = nil,
        subtitleTitle: String? = nil,
        playbackRate: Double? = nil,
        subtitleDelay: Double? = nil,
        audioDelay: Double? = nil,
        updated: Date = Date()
    ) {
        self.audioTrackId = audioTrackId
        self.audioLanguage = audioLanguage
        self.audioTitle = audioTitle
        self.subtitleDisabled = subtitleDisabled
        self.subtitleTrackId = subtitleTrackId
        self.subtitleLanguage = subtitleLanguage
        self.subtitleTitle = subtitleTitle
        self.playbackRate = playbackRate
        self.subtitleDelay = subtitleDelay
        self.audioDelay = audioDelay
        self.updated = updated
    }

    public var hasAudioPreference: Bool {
        audioTrackId != nil || !(audioLanguage ?? "").isEmpty || !(audioTitle ?? "").isEmpty
    }

    public var hasSubtitlePreference: Bool {
        subtitleDisabled || subtitleTrackId != nil || !(subtitleLanguage ?? "").isEmpty || !(subtitleTitle ?? "").isEmpty
    }

    /// 优先按语言+标题匹配（防止切换播放器或重加载时复用轨道 ID 错选），仅在无语义字段或无冲突时才按 ID 兜底。
    public func matchedAudioTrackId(in tracks: [MediaTrack]) -> Int? {
        guard hasAudioPreference, !tracks.isEmpty else { return nil }
        return Self.matchTrack(
            in: tracks,
            preferredId: audioTrackId,
            preferredLanguage: audioLanguage,
            preferredTitle: audioTitle
        )
    }

    /// 返回 `-1` 表示显式关闭字幕；返回 `>= 0` 表示选中对应字幕轨道；返回 `nil` 表示无需覆盖默认选择。
    public func matchedSubtitleTrackId(in tracks: [MediaTrack]) -> Int? {
        if subtitleDisabled { return -1 }
        guard hasSubtitlePreference, !tracks.isEmpty else { return nil }
        return Self.matchTrack(
            in: tracks,
            preferredId: subtitleTrackId,
            preferredLanguage: subtitleLanguage,
            preferredTitle: subtitleTitle
        )
    }

    private static func matchTrack(
        in tracks: [MediaTrack],
        preferredId: Int?,
        preferredLanguage: String?,
        preferredTitle: String?
    ) -> Int? {
        let prefLang = normalizedLanguageTag(preferredLanguage)
        let prefTitle = normalized(preferredTitle)

        // 1. 语言 + 标题同时存在：精确语言码+标题优先，同语言同标题优先原 ID，其次语言别名+标题。
        if let prefLang, let prefTitle {
            let exactBoth = tracks.filter {
                exactLanguageMatch(prefLang, $0.language) && normalized($0.title) == prefTitle
            }
            if let picked = pickPreferred(from: exactBoth, preferredId: preferredId) {
                return picked.id
            }
            let aliasBoth = tracks.filter {
                aliasLanguageMatch(prefLang, $0.language) && normalized($0.title) == prefTitle
            }
            if let picked = pickPreferred(from: aliasBoth, preferredId: preferredId) {
                return picked.id
            }
        }

        // 2. 仅匹配标题（且轨道语言不与偏好冲突）：优先精确语言或无语言，其次兼容别名，均优先原 ID。
        if let prefTitle {
            let exactTitleAndLang = tracks.filter { track in
                guard normalized(track.title) == prefTitle else { return false }
                guard let prefLang else { return true }
                guard let trackLang = normalizedLanguageTag(track.language) else { return true }
                return trackLang == prefLang
            }
            if let picked = pickPreferred(from: exactTitleAndLang, preferredId: preferredId) {
                return picked.id
            }
            if let prefLang {
                let aliasTitleAndLang = tracks.filter { track in
                    guard normalized(track.title) == prefTitle else { return false }
                    guard let trackLang = normalizedLanguageTag(track.language) else { return true }
                    return aliasLanguageMatch(prefLang, trackLang)
                }
                if let picked = pickPreferred(from: aliasTitleAndLang, preferredId: preferredId) {
                    return picked.id
                }
            }
        }

        // 3. 匹配语言：精确语言码优先（避免 zh-Hans / zh-Hant 反选），同语言优先原 ID，其次兼容别名。
        if let prefLang {
            let exactLangs = tracks.filter { exactLanguageMatch(prefLang, $0.language) }
            if let picked = pickPreferred(from: exactLangs, preferredId: preferredId) {
                return picked.id
            }
            let aliasLangs = tracks.filter { aliasLanguageMatch(prefLang, $0.language) }
            if let picked = pickPreferred(from: aliasLangs, preferredId: preferredId) {
                return picked.id
            }
        }

        // 4. 原 ID 兜底（仅当语言和标题均不冲突时）。
        if let preferredId,
           let exact = tracks.first(where: { $0.id == preferredId }) {
            let trackLang = normalizedLanguageTag(exact.language)
            let trackTitle = normalized(exact.title)
            let langConflict = (prefLang != nil && trackLang != nil && !aliasLanguageMatch(prefLang, trackLang))
            let titleConflict = (prefTitle != nil && trackTitle != nil && prefTitle != trackTitle)
            if !langConflict && !titleConflict {
                return exact.id
            }
        }
        return nil
    }

    private static func pickPreferred(from candidates: [MediaTrack], preferredId: Int?) -> MediaTrack? {
        guard !candidates.isEmpty else { return nil }
        if let preferredId, let sameId = candidates.first(where: { $0.id == preferredId }) {
            return sameId
        }
        return candidates.first
    }

    // 严格区分粤语 yue 与中文 zh（chi/zho），避免把粤语音轨误换成普通话。
    private static let iso639CanonicalMap: [String: String] = [
        "jpn": "ja", "ja": "ja",
        "eng": "en", "en": "en",
        "chi": "zh", "zho": "zh", "zh": "zh",
        "yue": "yue",
        "kor": "ko", "ko": "ko",
        "fre": "fr", "fra": "fr", "fr": "fr",
        "ger": "de", "deu": "de", "de": "de",
        "spa": "es", "es": "es",
        "ita": "it", "it": "it",
        "por": "pt", "pt": "pt",
        "rus": "ru", "ru": "ru",
        "ara": "ar", "ar": "ar",
        "hin": "hi", "hi": "hi",
        "tha": "th", "th": "th",
        "vie": "vi", "vi": "vi",
        "dut": "nl", "nld": "nl", "nl": "nl",
        "pol": "pl", "pl": "pl",
        "swe": "sv", "sv": "sv",
        "tur": "tr", "tr": "tr",
        "ukr": "uk", "uk": "uk",
        "cze": "cs", "ces": "cs", "cs": "cs",
        "dan": "da", "da": "da",
        "fin": "fi", "fi": "fi",
        "gre": "el", "ell": "el", "el": "el",
        "heb": "he", "he": "he",
        "hun": "hu", "hu": "hu",
        "ind": "id", "id": "id",
        "may": "ms", "msa": "ms", "ms": "ms",
        "nor": "no", "nob": "no", "nno": "no", "no": "no",
        "rum": "ro", "ron": "ro", "ro": "ro",
        "slo": "sk", "slk": "sk", "sk": "sk"
    ]

    private enum ChineseScriptVariant {
        case simplified
        case traditional
    }

    private static func chineseScriptVariant(of normalizedTag: String) -> ChineseScriptVariant? {
        let subtags = normalizedTag.split(separator: "-").dropFirst().map(String.init)
        for tag in subtags {
            if tag == "hans" || tag == "cn" || tag == "sg" { return .simplified }
            if tag == "hant" || tag == "tw" || tag == "hk" || tag == "mo" { return .traditional }
        }
        return nil
    }

    private static func normalizedLanguageTag(_ raw: String?) -> String? {
        guard let value = normalized(raw) else { return nil }
        return value.replacingOccurrences(of: "_", with: "-")
    }

    /// 双向兼容 AVFoundation（ISO 639-1 如 `ja`/`en`/`zh`）与 libmpv（ISO 639-2 如 `jpn`/`eng`/`chi`/`zho`）语言码。
    private static func canonicalLanguage(_ raw: String?) -> String? {
        guard let value = normalizedLanguageTag(raw) else { return nil }
        let primary = value.split(separator: "-").first.map(String.init) ?? value
        if let mapped = iso639CanonicalMap[primary] {
            return mapped
        }
        if let alpha2 = Locale.LanguageCode(primary).identifier(.alpha2)?.lowercased(), !alpha2.isEmpty {
            return alpha2
        }
        return primary
    }

    private static func exactLanguageMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = normalizedLanguageTag(lhs), let b = normalizedLanguageTag(rhs) else { return false }
        return a == b
    }

    private static func aliasLanguageMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = normalizedLanguageTag(lhs), let b = normalizedLanguageTag(rhs) else { return false }
        if a == b { return true }
        guard let ca = canonicalLanguage(a), let cb = canonicalLanguage(b), ca == cb else { return false }
        if ca == "zh" {
            let va = chineseScriptVariant(of: a)
            let vb = chineseScriptVariant(of: b)
            if let va, let vb, va != vb { return false }
        }
        return true
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else { return nil }
        return value
    }
}
