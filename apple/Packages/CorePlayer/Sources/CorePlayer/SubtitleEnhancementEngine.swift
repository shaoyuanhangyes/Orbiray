@preconcurrency import AVFoundation
import Foundation
import Security
#if canImport(Speech) && (os(macOS) || os(iOS))
@preconcurrency import Speech
#endif

/// 单条解析后的字幕时间轴条目（用于字幕浏览器、关键词跳转、单句复读与翻译导出）。
public struct SubtitleCue: Identifiable, Equatable, Hashable, Sendable, Codable {
    public let id: Int
    public let startTime: Double
    public let endTime: Double
    public let text: String
    public var translatedText: String?

    public init(id: Int, startTime: Double, endTime: Double, text: String, translatedText: String? = nil) {
        self.id = id
        self.startTime = max(0, startTime.isFinite ? startTime : 0)
        self.endTime = max(self.startTime + 0.05, endTime.isFinite ? endTime : self.startTime + 1.0)
        self.text = text
        self.translatedText = translatedText
    }

    public var displayText: String {
        if let translated = translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !translated.isEmpty {
            return "\(text)\n\(translated)"
        }
        return text
    }
}

/// 字幕帧率 / 时间轴拉伸预设（对应 libmpv `sub-speed`）。
public enum SubtitleSpeedPreset: String, CaseIterable, Identifiable, Sendable {
    case normal
    case palToFilm    // 25 -> 23.976 (放慢字幕 1.04271)
    case filmToPAL    // 23.976 -> 25 (加快字幕 0.95904)
    case filmTo24     // 23.976 -> 24 (0.999)
    case fps24ToFilm  // 24 -> 23.976 (1.001)

    public var id: String { rawValue }

    public var factor: Double {
        switch self {
        case .normal: return 1.0
        case .palToFilm: return 25.0 / (24000.0 / 1001.0)     // ~1.04271
        case .filmToPAL: return (24000.0 / 1001.0) / 25.0     // ~0.95904
        case .filmTo24: return (24000.0 / 1001.0) / 24.0      // ~0.99900
        case .fps24ToFilm: return 24.0 / (24000.0 / 1001.0)   // ~1.00100
        }
    }

    public var displayName: String {
        switch self {
        case .normal: return uiText("原速 (1.000x)", "Normal (1.000x)")
        case .palToFilm: return "25 → 23.976 fps (1.043x)"
        case .filmToPAL: return "23.976 → 25 fps (0.959x)"
        case .filmTo24: return "23.976 → 24 fps (0.999x)"
        case .fps24ToFilm: return "24 → 23.976 fps (1.001x)"
        }
    }
}

/// 解析 `.srt` / `.vtt` / `.ass` / `.ssa` 字幕为结构化 `SubtitleCue` 数组，并支持导出标准 `.srt`。
public enum SubtitleDocumentParser {
    public static func parse(fileURL: URL, forcedEncoding: SubtitleEncodingOption = .auto) -> [SubtitleCue] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty,
              let text = decodeText(data: data, forcedEncoding: forcedEncoding) else {
            return []
        }
        return parse(text: text, fileExtension: fileURL.pathExtension.lowercased())
    }

    public static func parse(text: String, fileExtension: String = "srt") -> [SubtitleCue] {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let normalized = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        switch fileExtension.lowercased() {
        case "ass", "ssa":
            return parseASS(normalized)
        case "vtt":
            return parseSRTOrVTT(normalized, isVTT: true)
        default:
            if normalized.contains("[Events]") && normalized.contains("Dialogue:") {
                return parseASS(normalized)
            }
            return parseSRTOrVTT(normalized, isVTT: normalized.hasPrefix("WEBVTT"))
        }
    }

    public static func serializeSRT(_ cues: [SubtitleCue], includeOriginalWithTranslation: Bool = true) -> String {
        var out: [String] = []
        out.reserveCapacity(cues.count)
        for (idx, cue) in cues.enumerated() {
            let body: String
            if let trans = cue.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !trans.isEmpty {
                body = includeOriginalWithTranslation ? "\(cue.text)\n\(trans)" : trans
            } else {
                body = cue.text
            }
            out.append("\(idx + 1)\n\(formatSRTTimestamp(cue.startTime)) --> \(formatSRTTimestamp(cue.endTime))\n\(body)")
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    public static func decodeText(data: Data, forcedEncoding: SubtitleEncodingOption = .auto) -> String? {
        guard !data.isEmpty else { return "" }
        let prefix = Array(data.prefix(512))
        var candidates: [String.Encoding] = []
        if let forced = forcedEncoding.swiftStringEncoding {
            candidates.append(forced)
        }
        // 切片安全 BOM 与无 BOM UTF-16 NUL 字节检测
        if prefix.count >= 3 && prefix[0] == 0xEF && prefix[1] == 0xBB && prefix[2] == 0xBF {
            candidates.append(.utf8)
        } else if prefix.count >= 2 && ((prefix[0] == 0xFF && prefix[1] == 0xFE) || (prefix[0] == 0xFE && prefix[1] == 0xFF)) {
            candidates.append(.utf16)
        } else if prefix.count >= 4 && prefix.contains(0x00) {
            var evenNul = 0
            var oddNul = 0
            for (idx, b) in prefix.enumerated() where b == 0x00 {
                if idx % 2 == 0 { evenNul += 1 } else { oddNul += 1 }
            }
            if oddNul > evenNul {
                candidates.append(.utf16LittleEndian)
                candidates.append(.utf16BigEndian)
            } else {
                candidates.append(.utf16BigEndian)
                candidates.append(.utf16LittleEndian)
            }
        }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            )
        )
        candidates.append(contentsOf: [.utf8, gb18030, big5, .shiftJIS, .windowsCP1252, .isoLatin1])
        return candidates.lazy.compactMap { String(data: data, encoding: $0) }.first
    }

    private static func parseSRTOrVTT(_ text: String, isVTT: Bool) -> [SubtitleCue] {
        // 先将仅含空白字符的空行归一化为真正空行，避免 "\n \n" 合并相邻条目。
        let normalizedBlankLines = text.replacingOccurrences(
            of: #"\n[ \t]+\n"#,
            with: "\n\n",
            options: .regularExpression
        )
        let blocks = normalizedBlankLines.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        var nextID = 1
        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            if isVTT && (lines[0].hasPrefix("WEBVTT") || lines[0].hasPrefix("NOTE") || lines[0].hasPrefix("STYLE")) {
                continue
            }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeLine = lines[arrowIdx]
            let parts = timeLine.components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1].split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? parts[1]) else {
                continue
            }
            let bodyLines = lines.dropFirst(arrowIdx + 1)
            let rawBody = bodyLines.joined(separator: "\n")
            let cleanBody = stripHTMLAndStyleTags(rawBody)
            guard !cleanBody.isEmpty else { continue }
            cues.append(SubtitleCue(id: nextID, startTime: start, endTime: max(end, start + 0.1), text: cleanBody))
            nextID += 1
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var nextID = 1
        var startCol = 1
        var endCol = 2
        var textCol = 9
        var formatColumnsCount = 10

        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("format:") {
                let cols = line.dropFirst(7)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = cols.firstIndex(of: "start"),
                   let e = cols.firstIndex(of: "end"),
                   let t = cols.firstIndex(of: "text") {
                    startCol = s
                    endCol = e
                    textCol = t
                    formatColumnsCount = cols.count
                }
                continue
            }
            guard line.hasPrefix("Dialogue:") else { continue }
            let payload = String(line.dropFirst("Dialogue:".count)).trimmingCharacters(in: .whitespaces)
            let fields = splitFixedFields(payload, maxFields: max(formatColumnsCount, textCol + 1))
            guard fields.count > max(startCol, max(endCol, textCol)),
                  let start = parseTimestamp(fields[startCol]),
                  let end = parseTimestamp(fields[endCol]) else {
                continue
            }
            let rawText = fields[textCol]
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            let stripped = stripASSOverrideTags(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty else { continue }
            cues.append(SubtitleCue(id: nextID, startTime: start, endTime: max(end, start + 0.1), text: stripped))
            nextID += 1
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func splitFixedFields(_ text: String, maxFields: Int) -> [String] {
        guard maxFields > 1 else { return [text] }
        var result: [String] = []
        result.reserveCapacity(maxFields)
        var currentStart = text.startIndex
        for _ in 0..<(maxFields - 1) {
            if let comma = text[currentStart...].firstIndex(of: ",") {
                result.append(String(text[currentStart..<comma]).trimmingCharacters(in: .whitespaces))
                currentStart = text.index(after: comma)
            } else {
                break
            }
        }
        result.append(String(text[currentStart...]))
        return result
    }

    /// 剥离 ASS `{...}` 样式标签并过滤 `{\p1}...{\p0}` 矢量绘图指令块，防止坐标数据污染字幕与翻译。
    private static func stripASSOverrideTags(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var depth = 0
        var tagBuf = ""
        var inDrawingMode = false
        for ch in input {
            if ch == "{" {
                if depth == 0 { tagBuf = "" }
                depth += 1
            } else if ch == "}" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0 {
                        // 检测 \p<n>（避免误匹配 \pos / \pbo / \pha）
                        let lowerTag = tagBuf.lowercased()
                        if let regex = try? NSRegularExpression(pattern: #"\\p(\d+)"#) {
                            let matches = regex.matches(in: lowerTag, range: NSRange(lowerTag.startIndex..., in: lowerTag))
                            if let last = matches.last,
                               let r = Range(last.range(at: 1), in: lowerTag),
                               let level = Int(lowerTag[r]) {
                                inDrawingMode = level > 0
                            }
                        }
                    }
                }
            } else if depth > 0 {
                tagBuf.append(ch)
            } else if !inDrawingMode {
                out.append(ch)
            }
        }
        return out
    }

    private static func stripHTMLAndStyleTags(_ input: String) -> String {
        let noAngle = input.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return stripASSOverrideTags(noAngle).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseTimestamp(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        if parts.count == 3,
           let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
           h.isFinite, m.isFinite, s.isFinite {
            return min(max(0, h * 3600 + m * 60 + s), 359_999.999)
        }
        if parts.count == 2,
           let m = Double(parts[0]), let s = Double(parts[1]),
           m.isFinite, s.isFinite {
            return min(max(0, m * 60 + s), 359_999.999)
        }
        return nil
    }

    public static func formatSRTTimestamp(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(max(0, seconds), 359_999.999) : 0
        let totalMillis = Int((clamped * 1000.0).rounded())
        let ms = totalMillis % 1000
        let totalSec = totalMillis / 1000
        let s = totalSec % 60
        let m = (totalSec / 60) % 60
        let h = totalSec / 3600
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    fileprivate static func sweepExpiredTempFiles(in directory: URL, olderThan maxAgeSeconds: TimeInterval = 24 * 3600) {
        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for f in files {
            if let mdate = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               mdate < cutoff {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }
}

// MARK: - 字幕实时 / 双语翻译服务

public enum SubtitleTranslationProvider: String, CaseIterable, Identifiable, Sendable, Codable {
    case openAICompatible
    case deepL
    case libreTranslate

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAICompatible: return uiText("OpenAI 兼容接口（含 DeepSeek / Ollama）", "OpenAI-Compatible (DeepSeek / Ollama)")
        case .deepL: return "DeepL API"
        case .libreTranslate: return uiText("LibreTranslate（自建/开源）", "LibreTranslate (Self-Hosted)")
        }
    }

    public var defaultEndpoint: String {
        switch self {
        case .openAICompatible: return "https://api.openai.com/v1/chat/completions"
        case .deepL: return "https://api-free.deepl.com/v2/translate"
        case .libreTranslate: return "http://127.0.0.1:5000/translate"
        }
    }
}

public struct SubtitleTranslationConfig: Equatable, Sendable, Codable {
    public var provider: SubtitleTranslationProvider = .openAICompatible
    public var endpointURL: String = SubtitleTranslationProvider.openAICompatible.defaultEndpoint
    public var modelName: String = "gpt-4o-mini"
    public var targetLanguage: String = "zh-Hans"
    public var keepBilingual: Bool = true

    public init() {}

    public static let persistenceKey = "Orbiray.subtitleTranslation.config.v1"
    private static let keychainService = "com.orbiray.subtitle.translation"

    private static func keychainAccount(for provider: SubtitleTranslationProvider) -> String {
        "apiKey.\(provider.rawValue)"
    }

    public static func load(defaults: UserDefaults = .standard) -> SubtitleTranslationConfig {
        guard let data = defaults.data(forKey: persistenceKey),
              let decoded = try? JSONDecoder().decode(SubtitleTranslationConfig.self, from: data) else {
            return SubtitleTranslationConfig()
        }
        return decoded
    }

    public func save(defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.persistenceKey)
        }
    }

    /// 按翻译服务商严格隔离读取 Keychain API 密钥，避免跨服务商泄露密钥。
    public static func loadAPIKey(for provider: SubtitleTranslationProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(for: provider),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            return nil
        }
        return str
    }

    @discardableResult
    public static func saveAPIKey(_ key: String, for provider: SubtitleTranslationProvider) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(for: provider)
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return true }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }
}

public enum SubtitleTranslationService {
    public static func deepLTargetLanguage(for code: String) -> String {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "zh-hant" || lower == "zh-tw" || lower == "zh-hk" { return "ZH-HANT" }
        if lower.hasPrefix("zh") { return "ZH-HANS" }
        if lower == "en-gb" { return "EN-GB" }
        if lower.hasPrefix("en") { return "EN-US" }
        if lower == "pt-br" { return "PT-BR" }
        if lower.hasPrefix("pt") { return "PT-PT" }
        if lower.hasPrefix("ja") { return "JA" }
        if lower.hasPrefix("ko") { return "KO" }
        return code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    public static func libreTranslateTargetLanguage(for code: String) -> String {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "zh-hant" || lower == "zh-tw" || lower == "zh-hk" { return "zt" }
        if lower.hasPrefix("zh") { return "zh" }
        return String(lower.prefix(2))
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]"
    }

    public static func translateCues(
        _ cues: [SubtitleCue],
        config: SubtitleTranslationConfig,
        apiKey: String?,
        session: URLSession = .shared,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [SubtitleCue] {
        guard !cues.isEmpty else { return [] }
        let trimmedEndpoint = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedEndpoint),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host, !host.isEmpty else {
            throw PlayerError.invalidMediaURL(uiText("翻译接口地址无效", "Invalid translation endpoint URL"))
        }
        let hasKey = !(apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if scheme == "http" && hasKey && !isLoopbackHost(host) {
            throw PlayerError.unsupportedFeature(
                uiText(
                    "为防止密钥明文泄露，携带 API 密钥的远程翻译接口必须使用 HTTPS（仅本机 localhost / 127.0.0.1 允许 HTTP）",
                    "Remote translation endpoints with an API key must use HTTPS (HTTP is allowed only for localhost/127.0.0.1)"
                )
            )
        }

        let batchSize = config.provider == .libreTranslate ? 10 : 24
        var result = cues
        var completed = 0
        for batchStart in stride(from: 0, to: cues.count, by: batchSize) {
            try Task.checkCancellation()
            let batchEnd = min(batchStart + batchSize, cues.count)
            let slice = Array(cues[batchStart..<batchEnd])
            let translatedTexts = try await translateBatch(
                slice.map(\.text),
                url: url,
                config: config,
                apiKey: apiKey,
                session: session
            )
            for offset in 0..<slice.count {
                if offset < translatedTexts.count {
                    result[batchStart + offset].translatedText = translatedTexts[offset]
                }
            }
            completed = batchEnd
            onProgress?(completed, cues.count)
        }
        return result
    }

    /// 导出双语/译文 `.srt` 到临时目录供播放器直接挂载（顺带清理 24 小时前旧临时字幕）。
    public static func writeTranslatedSRT(_ cues: [SubtitleCue], keepBilingual: Bool) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-translated-subtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SubtitleDocumentParser.sweepExpiredTempFiles(in: dir)
        let outURL = dir.appendingPathComponent("translated-\(UUID().uuidString.prefix(8)).srt")
        let srt = SubtitleDocumentParser.serializeSRT(cues, includeOriginalWithTranslation: keepBilingual)
        try srt.write(to: outURL, atomically: true, encoding: .utf8)
        return outURL
    }

    private static func translateBatch(
        _ texts: [String],
        url: URL,
        config: SubtitleTranslationConfig,
        apiKey: String?,
        session: URLSession
    ) async throws -> [String] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        switch config.provider {
        case .openAICompatible:
            if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            let indexedPayload = texts.enumerated().map { "[\($0.offset)] \($0.element.replacingOccurrences(of: "\n", with: " "))" }.joined(separator: "\n")
            let body: [String: Any] = [
                "model": config.modelName.isEmpty ? "gpt-4o-mini" : config.modelName,
                "temperature": 0.2,
                "messages": [
                    [
                        "role": "system",
                        "content": "You are a concise subtitle translator. Translate each numbered line into \(config.targetLanguage). Return ONLY the translated lines with matching [index] prefixes, one per line, no explanations."
                    ],
                    ["role": "user", "content": indexedPayload]
                ]
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await session.data(for: request)
            try validateHTTP(response)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                throw PlayerError.loadFailed(uiText("翻译服务返回格式无法解析", "Unexpected translation response"))
            }
            return parseNumberedTranslationLines(content, expectedCount: texts.count)

        case .deepL:
            guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                throw PlayerError.unsupportedFeature(uiText("请先在设置中填写 DeepL API 密钥", "Please configure DeepL API key in Settings"))
            }
            request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
            let deepLLang = deepLTargetLanguage(for: config.targetLanguage)
            let body: [String: Any] = ["text": texts, "target_lang": deepLLang]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await session.data(for: request)
            try validateHTTP(response)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let translations = json["translations"] as? [[String: Any]] else {
                throw PlayerError.loadFailed(uiText("DeepL 返回格式无法解析", "Unexpected DeepL response"))
            }
            return translations.map { ($0["text"] as? String) ?? "" }

        case .libreTranslate:
            let targetCode = libreTranslateTargetLanguage(for: config.targetLanguage)
            var out: [String] = []
            for text in texts {
                try Task.checkCancellation()
                var body: [String: Any] = [
                    "q": text,
                    "source": "auto",
                    "target": targetCode,
                    "format": "text"
                ]
                if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                    body["api_key"] = key
                }
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                let (data, response) = try await session.data(for: request)
                try validateHTTP(response)
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                out.append((json?["translatedText"] as? String) ?? "")
            }
            return out
        }
    }

    private static func validateHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            throw PlayerError.loadFailed(uiText("翻译接口返回错误 HTTP \(http.statusCode)", "Translation API HTTP \(http.statusCode)"))
        }
    }

    public static func parseNumberedTranslationLines(_ content: String, expectedCount: Int) -> [String] {
        var mapped = Array(repeating: "", count: expectedCount)
        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let regex = try? NSRegularExpression(pattern: #"^\[(\d+)\]\s*(.+)$"#)
        var unindexed: [String] = []
        for line in lines {
            if let regex,
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let idxRange = Range(match.range(at: 1), in: line),
               let txtRange = Range(match.range(at: 2), in: line),
               let idx = Int(line[idxRange]), idx >= 0, idx < expectedCount {
                mapped[idx] = String(line[txtRange])
            } else {
                unindexed.append(line)
            }
        }
        if mapped.allSatisfy(\.isEmpty) {
            for i in 0..<min(expectedCount, unindexed.count) {
                mapped[i] = unindexed[i]
            }
        }
        return mapped
    }
}

// MARK: - 本地 AI 语音转字幕（Apple Speech / macOS Whisper CLI）

#if canImport(Speech) && (os(macOS) || os(iOS))
private final class SpeechRecognitionCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var continuation: CheckedContinuation<[SubtitleCue], Error>?
    private var resumed = false
    private var cancelled = false

    func attach(continuation: CheckedContinuation<[SubtitleCue], Error>) -> Bool {
        lock.withLock {
            if cancelled {
                resumed = true
                continuation.resume(throwing: CancellationError())
                return false
            }
            self.continuation = continuation
            return true
        }
    }

    func setTask(_ task: SFSpeechRecognitionTask) {
        let shouldCancelNow: Bool = lock.withLock {
            self.task = task
            return cancelled
        }
        if shouldCancelNow {
            task.cancel()
        }
    }

    func finish(with result: Result<[SubtitleCue], Error>) {
        let cont: CheckedContinuation<[SubtitleCue], Error>? = lock.withLock {
            guard !resumed else { return nil }
            resumed = true
            let c = continuation
            continuation = nil
            task = nil
            return c
        }
        cont?.resume(with: result)
    }

    func cancel() {
        let (taskToCancel, cont): (SFSpeechRecognitionTask?, CheckedContinuation<[SubtitleCue], Error>?) = lock.withLock {
            cancelled = true
            let t = task
            task = nil
            guard !resumed else { return (t, nil) }
            resumed = true
            let c = continuation
            continuation = nil
            return (t, c)
        }
        taskToCancel?.cancel()
        cont?.resume(throwing: CancellationError())
    }
}
#endif

public enum LocalSpeechSubtitleGenerator {
    public static var isAppleSpeechSupported: Bool {
        #if canImport(Speech) && (os(macOS) || os(iOS))
        return true
        #else
        return false
        #endif
    }

    public static func locateWhisperCLI() -> String? {
        #if os(macOS)
        let candidates = [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper",
            "/usr/local/bin/whisper"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
        #else
        return nil
        #endif
    }

    private static let speechNativeExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m4a", "mp3", "wav", "caf", "aiff", "aif", "flac", "aac"
    ]

    /// 从本地视频提取音轨并通过 Apple 设备端 `SFSpeechRecognizer` 生成带时间轴的 `.srt` 文件（全程支持任务取消）。
    public static func generateSubtitles(
        for mediaURL: URL,
        localeIdentifier: String = Locale.current.identifier
    ) async throws -> (srtURL: URL, cues: [SubtitleCue]) {
        guard mediaURL.isFileURL else {
            throw PlayerError.unsupportedFeature(uiText("本地语音转字幕仅支持本地或已缓存文件", "On-device speech subtitles require a local or cached file"))
        }
        try Task.checkCancellation()
        #if canImport(Speech) && (os(macOS) || os(iOS))
        let authStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        try Task.checkCancellation()
        guard authStatus == .authorized else {
            throw PlayerError.unsupportedFeature(uiText("请在系统设置中授予 Orbiray 语音识别权限", "Please grant Speech Recognition permission in System Settings"))
        }
        let locale = Locale(identifier: localeIdentifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else {
            throw PlayerError.unsupportedFeature(uiText("当前语言暂不支持系统语音识别", "Speech recognizer is unavailable for this locale"))
        }

        // 先尝试提取 M4A 音频轨供 Speech 识别；若容器不被 AVFoundation 读取（如 MKV），清晰报错而不误喂原生容器。
        let tempAudioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-asr-\(UUID().uuidString.prefix(8)).m4a")
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let asset = AVURLAsset(url: mediaURL)
        let recognitionInputURL: URL
        if let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) {
            export.outputURL = tempAudioURL
            export.outputFileType = .m4a
            await withTaskCancellationHandler {
                await export.export()
            } onCancel: {
                export.cancelExport()
            }
            try Task.checkCancellation()
            if export.status == .completed && FileManager.default.fileExists(atPath: tempAudioURL.path) {
                recognitionInputURL = tempAudioURL
            } else if speechNativeExtensions.contains(mediaURL.pathExtension.lowercased()) {
                recognitionInputURL = mediaURL
            } else {
                throw PlayerError.unsupportedFeature(
                    uiText(
                        "当前封装格式（.\(mediaURL.pathExtension.lowercased())）暂不支持直接调用 Apple 语音识别，建议先转为 MP4/M4A 或使用在线字幕",
                        "Container .\(mediaURL.pathExtension.lowercased()) is not natively readable by Apple Speech; use MP4/M4A or online subtitles"
                    )
                )
            }
        } else if speechNativeExtensions.contains(mediaURL.pathExtension.lowercased()) {
            recognitionInputURL = mediaURL
        } else {
            throw PlayerError.unsupportedFeature(
                uiText(
                    "当前封装格式暂不支持直接调用 Apple 语音识别，请使用 MP4/MOV/M4A 文件",
                    "This container format is not supported by Apple Speech; please use MP4/MOV/M4A"
                )
            )
        }

        let request = SFSpeechURLRecognitionRequest(url: recognitionInputURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let box = SpeechRecognitionCancelBox()
        let cues: [SubtitleCue] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard box.attach(continuation: continuation) else { return }
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        box.finish(with: .failure(PlayerError.loadFailed(error.localizedDescription)))
                        return
                    }
                    if let result, result.isFinal {
                        let grouped = Self.groupTranscriptionSegments(result.bestTranscription.segments)
                        box.finish(with: .success(grouped))
                    } else if result == nil {
                        box.finish(with: .failure(PlayerError.loadFailed(uiText("语音识别意外中断", "Speech recognition ended unexpectedly"))))
                    }
                }
                box.setTask(task)
            }
        } onCancel: {
            box.cancel()
        }

        try Task.checkCancellation()
        guard !cues.isEmpty else {
            throw PlayerError.loadFailed(uiText("未识别到可生成字幕的语音内容", "No speech segments recognized"))
        }
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-asr-subtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        SubtitleDocumentParser.sweepExpiredTempFiles(in: outDir)
        let srtURL = outDir.appendingPathComponent("\(mediaURL.deletingPathExtension().lastPathComponent)_asr_\(UUID().uuidString.prefix(6)).srt")
        let srtText = SubtitleDocumentParser.serializeSRT(cues)
        try srtText.write(to: srtURL, atomically: true, encoding: .utf8)
        return (srtURL, cues)
        #else
        throw PlayerError.unsupportedFeature(uiText("tvOS 暂不支持本地语音识别生成字幕", "On-device speech subtitle generation is not available on tvOS"))
        #endif
    }

    #if canImport(Speech) && (os(macOS) || os(iOS))
    private static func groupTranscriptionSegments(_ segments: [SFTranscriptionSegment]) -> [SubtitleCue] {
        guard !segments.isEmpty else { return [] }
        var cues: [SubtitleCue] = []
        var bufText = ""
        var cueStart: Double = segments[0].timestamp
        var cueEnd: Double = segments[0].timestamp + max(0.2, segments[0].duration)
        var nextID = 1

        for seg in segments {
            let token = seg.substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            let segStart = seg.timestamp
            let segEnd = seg.timestamp + max(0.15, seg.duration)
            let gap = segStart - cueEnd
            let span = segEnd - cueStart
            let shouldSplit = !bufText.isEmpty && (gap > 0.85 || span > 5.5 || bufText.count >= 36)
            if shouldSplit {
                cues.append(SubtitleCue(id: nextID, startTime: cueStart, endTime: max(cueEnd, cueStart + 0.3), text: bufText.trimmingCharacters(in: .whitespaces)))
                nextID += 1
                bufText = token
                cueStart = segStart
                cueEnd = segEnd
            } else {
                if bufText.isEmpty {
                    bufText = token
                    cueStart = segStart
                } else {
                    let needsSpace = token.unicodeScalars.first.map { $0.isASCII } == true
                        && bufText.unicodeScalars.last.map { $0.isASCII } == true
                    bufText += (needsSpace ? " " : "") + token
                }
                cueEnd = max(cueEnd, segEnd)
            }
        }
        if !bufText.isEmpty {
            cues.append(SubtitleCue(id: nextID, startTime: cueStart, endTime: max(cueEnd, cueStart + 0.3), text: bufText.trimmingCharacters(in: .whitespaces)))
        }
        return cues
    }
    #endif
}
