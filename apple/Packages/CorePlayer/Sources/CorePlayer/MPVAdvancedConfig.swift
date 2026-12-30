import Foundation

/// 已导入的自定义 GLSL 着色器条目（如 Anime4K / FSRCNNX / KrigBilateral）。
public struct GLSLShaderEntry: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var name: String
    public var filePath: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, name: String, filePath: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.filePath = filePath
        self.enabled = enabled
    }
}

public struct MPVConfOption: Equatable, Sendable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// 安全的 `mpv.conf` 文本解析器：支持注释、引号、布尔开关、过滤高危脚本/IPC/文件写入/Profile 注入键。
public enum MPVConfParser {
    /// 出于安全与稳定性考虑，禁止通过自定义文本、插件或命令透传的高危选项。
    public static let blockedKeys: Set<String> = [
        "vo", "wid", "gpu-context", "gpu-api", "ao",
        "input-ipc-server", "input-commands", "input-conf",
        "script", "scripts", "script-opts", "load-scripts", "load-stats-overlay",
        "ytdl", "ytdl-path", "ytdl-raw-options",
        "include", "config", "config-dir", "use-filedir-conf",
        "profile", "load-auto-profiles",
        "log-file", "dump-stats", "stream-dump", "stream-record",
        "ao-pcm-file", "screenshot-directory", "screenshot-template",
        "o", "of", "ovc", "oac", "watch-later-directory"
    ]

    private static let listModifierSuffixes: [String] = [
        "-append", "-add", "-pre", "-set", "-clr", "-remove", "-toggle", "-del"
    ]

    /// 剥离 `options/`、`file-local-options/` 前缀与列表操作符后缀后，判断是否命中高危黑名单。
    public static func isBlockedKey(_ rawKey: String) -> Bool {
        var key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.hasPrefix("--") { key.removeFirst(2) }
        for prefix in ["options/", "file-local-options/", "property-list/"] {
            if key.hasPrefix(prefix) {
                key.removeFirst(prefix.count)
            }
        }
        if key.contains("/") {
            return true
        }
        if blockedKeys.contains(key) {
            return true
        }
        for suffix in listModifierSuffixes where key.hasSuffix(suffix) {
            let base = String(key.dropLast(suffix.count))
            if blockedKeys.contains(base) || base.hasPrefix("script") || base.hasPrefix("ytdl") {
                return true
            }
        }
        if key.hasPrefix("script-") || key.hasPrefix("scripts-") || key.hasPrefix("ytdl-") {
            return true
        }
        return false
    }

    public struct ParseResult: Equatable, Sendable {
        public let options: [MPVConfOption]
        public let warnings: [String]
    }

    public static func parse(_ text: String) -> ParseResult {
        var options: [MPVConfOption] = []
        var warnings: [String] = []
        var inIgnoredProfile = false
        let lines = text.components(separatedBy: .newlines)
        for (lineIdx, rawLine) in lines.enumerated() {
            let stripped = stripInlineComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty else { continue }
            // 识别条件 Profile 块头（如 [extension.mkv]）：除 [default] 外跳过整个区块内所有选项，防止误全局生效
            if stripped.hasPrefix("[") && stripped.hasSuffix("]") {
                let profileName = String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if profileName == "default" {
                    inIgnoredProfile = false
                } else {
                    inIgnoredProfile = true
                    warnings.append("Line \(lineIdx + 1): profile section \(stripped) is ignored; use flat key=value options.")
                }
                continue
            }
            if inIgnoredProfile {
                continue
            }
            var body = stripped
            if body.hasPrefix("--") {
                body.removeFirst(2)
            }
            let key: String
            let value: String
            if let eq = body.firstIndex(of: "=") {
                key = String(body[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                value = unquote(String(body[body.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines))
            } else if body.hasPrefix("no-") && body.count > 3 {
                key = String(body.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                value = "no"
            } else {
                key = body
                value = "yes"
            }
            let lowerKey = key.lowercased()
            guard isValidOptionKey(lowerKey) else {
                warnings.append("Line \(lineIdx + 1): invalid option key '\(key)'.")
                continue
            }
            if isBlockedKey(lowerKey) {
                warnings.append("Line \(lineIdx + 1): option '\(lowerKey)' is managed by Orbiray and ignored.")
                continue
            }
            options.append(MPVConfOption(key: lowerKey, value: value))
        }
        return ParseResult(options: options, warnings: warnings)
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var out = ""
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                escaped = true
                out.append(ch)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                out.append(ch)
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
                out.append(ch)
            } else if ch == "#" && !inSingle && !inDouble {
                break
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func unquote(_ raw: String) -> String {
        guard raw.count >= 2, let first = raw.first, (first == "\"" || first == "'"), raw.last == first else {
            return raw
        }
        // 仅当整段被一对匹配引号完整包裹时才去引号（避免破坏 `"a","b"` 多段引号值），并还原双引号内转义。
        var out = ""
        var escaped = false
        var idx = raw.index(after: raw.startIndex)
        let lastIdx = raw.index(before: raw.endIndex)
        while idx < lastIdx {
            let ch = raw[idx]
            if first == "\"" {
                if escaped {
                    out.append(ch)
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    return raw
                } else {
                    out.append(ch)
                }
            } else {
                if ch == "'" {
                    return raw
                }
                out.append(ch)
            }
            idx = raw.index(after: idx)
        }
        if escaped { return raw }
        return out
    }

    private static func isValidOptionKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 80 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        return key.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// 跨端持久化管理 GLSL 着色器与自定义 `mpv.conf` 高级配置。
@MainActor
public final class MPVAdvancedConfigStore: ObservableObject {
    public static let shared = MPVAdvancedConfigStore()

    @Published public var shaders: [GLSLShaderEntry] {
        didSet { persist() }
    }
    @Published public var enableCustomMPVConf: Bool {
        didSet { persist() }
    }
    @Published public var customMPVConfText: String {
        didSet { persist() }
    }
    @Published public var customMPVConfFilePath: String {
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private let shadersDirectory: URL

    private static let shadersKey = "Orbiray.mpv.shaders.v1"
    private static let enableConfKey = "Orbiray.mpv.customConfEnabled.v1"
    private static let confTextKey = "Orbiray.mpv.customConfText.v1"
    private static let confFileKey = "Orbiray.mpv.customConfFile.v1"

    public init(defaults: UserDefaults = .standard, storageDirectory: URL? = nil) {
        self.defaults = defaults
        let baseDir = storageDirectory ?? Self.defaultShadersDirectory()
        self.shadersDirectory = baseDir
        if let data = defaults.data(forKey: Self.shadersKey),
           let decoded = try? JSONDecoder().decode([GLSLShaderEntry].self, from: data) {
            // 迁移旧绝对路径为相对文件名，防止 iOS/tvOS 更新容器 UUID 变化后着色器集体失效
            self.shaders = decoded.map { entry in
                if entry.filePath.contains("/"),
                   FileManager.default.fileExists(atPath: baseDir.appendingPathComponent(URL(fileURLWithPath: entry.filePath).lastPathComponent).path) {
                    var migrated = entry
                    migrated.filePath = URL(fileURLWithPath: entry.filePath).lastPathComponent
                    return migrated
                }
                return entry
            }
        } else {
            self.shaders = []
        }
        self.enableCustomMPVConf = defaults.bool(forKey: Self.enableConfKey)
        self.customMPVConfText = defaults.string(forKey: Self.confTextKey) ?? ""
        self.customMPVConfFilePath = defaults.string(forKey: Self.confFileKey) ?? ""
    }

    private static func defaultShadersDirectory() -> URL {
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
        return base.appendingPathComponent("Orbiray/Shaders", isDirectory: true)
    }

    public func resolvedPath(for entry: GLSLShaderEntry) -> String {
        if entry.filePath.hasPrefix("/") {
            if FileManager.default.fileExists(atPath: entry.filePath) {
                return entry.filePath
            }
            let fallback = shadersDirectory.appendingPathComponent(URL(fileURLWithPath: entry.filePath).lastPathComponent).path
            if FileManager.default.fileExists(atPath: fallback) {
                return fallback
            }
            return entry.filePath
        }
        return shadersDirectory.appendingPathComponent(entry.filePath).path
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(shaders) {
            defaults.set(data, forKey: Self.shadersKey)
        }
        defaults.set(enableCustomMPVConf, forKey: Self.enableConfKey)
        defaults.set(customMPVConfText, forKey: Self.confTextKey)
        defaults.set(customMPVConfFilePath, forKey: Self.confFileKey)
    }

    /// 导入本地 `.glsl` / `.hook` 着色器文件到应用持久目录，采用唯一相对文件名避免覆盖与 iOS 容器迁移失效。
    @discardableResult
    public func importShader(from sourceURL: URL) throws -> GLSLShaderEntry {
        let ext = sourceURL.pathExtension.lowercased()
        guard ["glsl", "hook", "frag"].contains(ext) else {
            throw PlayerError.unsupportedFeature(uiText("仅支持 .glsl / .hook 着色器文件", "Only .glsl / .hook shader files are supported"))
        }
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: shadersDirectory, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let rawName = sourceURL.deletingPathExtension().lastPathComponent
        let sanitizedStem = rawName
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = sanitizedStem.isEmpty ? "shader" : sanitizedStem
        let storedFileName = "\(id.prefix(8))-\(stem).\(ext)"
        let dest = shadersDirectory.appendingPathComponent(storedFileName)
        let data = try Data(contentsOf: sourceURL)
        try data.write(to: dest, options: .atomic)
        let entry = GLSLShaderEntry(id: id, name: rawName.isEmpty ? stem : rawName, filePath: storedFileName, enabled: true)
        shaders.append(entry)
        return entry
    }

    public func toggleShader(id: String) {
        guard let idx = shaders.firstIndex(where: { $0.id == id }) else { return }
        shaders[idx].enabled.toggle()
    }

    public func removeShader(id: String) {
        guard let idx = shaders.firstIndex(where: { $0.id == id }) else { return }
        let entry = shaders.remove(at: idx)
        let fullPath = resolvedPath(for: entry)
        if fullPath.hasPrefix(shadersDirectory.path) {
            try? FileManager.default.removeItem(atPath: fullPath)
        }
    }

    public func moveShaders(from source: IndexSet, to destination: Int) {
        let validSource = IndexSet(source.filter { shaders.indices.contains($0) })
        guard !validSource.isEmpty else { return }
        var copy = shaders
        let moving = validSource.sorted().map { copy[$0] }
        for idx in validSource.sorted(by: >) { copy.remove(at: idx) }
        let adjusted = min(destination - validSource.filter { $0 < destination }.count, copy.count)
        copy.insert(contentsOf: moving, at: max(0, adjusted))
        shaders = copy
    }

    /// 当前所有已启用且磁盘存在的 GLSL 着色器绝对路径列表。
    public var enabledShaderPaths: [String] {
        shaders.compactMap { entry -> String? in
            guard entry.enabled else { return nil }
            let path = resolvedPath(for: entry)
            return FileManager.default.fileExists(atPath: path) ? path : nil
        }
    }

    /// libmpv `glsl-shaders` 属性值（冒号分隔）。
    public var mpvGLSLShadersProperty: String {
        enabledShaderPaths.joined(separator: ":")
    }

    /// 分别解析外部 `mpv.conf` 文件与内置文本配置后合并结果，避免外部文件末尾的 `[profile]` 区块状态泄漏并吞掉内置文本选项。
    public func resolvedCustomMPVOptions() -> MPVConfParser.ParseResult {
        guard enableCustomMPVConf else {
            return MPVConfParser.ParseResult(options: [], warnings: [])
        }
        var allOptions: [MPVConfOption] = []
        var allWarnings: [String] = []
        let rawFilePath = customMPVConfFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawFilePath.isEmpty {
            let expandedPath = (rawFilePath as NSString).expandingTildeInPath
            do {
                let fileText = try String(contentsOfFile: expandedPath, encoding: .utf8)
                let fileParsed = MPVConfParser.parse(fileText)
                allOptions.append(contentsOf: fileParsed.options)
                allWarnings.append(contentsOf: fileParsed.warnings)
            } catch {
                allWarnings.append("Unable to read mpv.conf at '\(rawFilePath)': \(error.localizedDescription)")
            }
        }
        if !customMPVConfText.isEmpty {
            let inlineParsed = MPVConfParser.parse(customMPVConfText)
            allOptions.append(contentsOf: inlineParsed.options)
            allWarnings.append(contentsOf: inlineParsed.warnings)
        }
        return MPVConfParser.ParseResult(options: allOptions, warnings: allWarnings)
    }
}
