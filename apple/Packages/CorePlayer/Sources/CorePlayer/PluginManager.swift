import Foundation
import JavaScriptCore

public struct OrbirayPluginManifest: Equatable, Sendable, Codable {
    public var id: String
    public var name: String
    public var version: String
    public var author: String
    public var description: String
    public var entry: String

    public init(
        id: String,
        name: String,
        version: String = "1.0.0",
        author: String = "",
        description: String = "",
        entry: String = "main.js"
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.description = description
        self.entry = entry
    }
}

public struct InstalledOrbirayPlugin: Identifiable, Equatable, Sendable, Codable {
    public var id: String { manifest.id }
    public var manifest: OrbirayPluginManifest
    public var directoryPath: String
    public var enabled: Bool

    public init(manifest: OrbirayPluginManifest, directoryPath: String, enabled: Bool = true) {
        self.manifest = manifest
        self.directoryPath = directoryPath
        self.enabled = enabled
    }
}

public struct PluginMenuAction: Identifiable, Sendable {
    public let id: String
    public let pluginID: String
    public let pluginName: String
    public let title: String
}

/// 跨三端（macOS / iOS / tvOS）原生 `JavaScriptCore` 沙箱插件引擎：
/// - 零外部运行时依赖、禁止直接执行系统命令；
/// - 暴露 `orbiray.core` / `orbiray.mpv` / `orbiray.event` / `orbiray.menu` / `orbiray.console` API；
/// - 支持导入 `.js` 单文件或标准插件目录（含 `manifest.json`）、一键生成示例插件、启停、热重载与日志查看。
@MainActor
public final class OrbirayPluginManager: ObservableObject {
    public static let shared = OrbirayPluginManager()

    @Published public private(set) var plugins: [InstalledOrbirayPlugin] = []
    @Published public private(set) var menuActions: [PluginMenuAction] = []
    @Published public private(set) var logs: [String] = []

    private let defaults: UserDefaults
    private let pluginsRoot: URL
    private static let stateKey = "Orbiray.plugins.enabledMap.v1"
    private static let loadingMarkerKey = "Orbiray.plugins.inFlightLoadID.v1"

    private final class WeakControllerBox {
        weak var controller: PlayerSessionController?
        let id: ObjectIdentifier
        let onOSD: (String) -> Void
        init(_ controller: PlayerSessionController, onOSD: @escaping (String) -> Void) {
            self.controller = controller
            self.id = ObjectIdentifier(controller)
            self.onOSD = onOSD
        }
    }

    private var attachedSessions: [WeakControllerBox] = []
    private var activeController: PlayerSessionController? {
        pruneDeadSessions()
        return attachedSessions.last?.controller
    }
    private var activeOSDHandler: ((String) -> Void)? {
        pruneDeadSessions()
        return attachedSessions.last?.onOSD
    }

    private final class LoadedRuntime {
        let context: JSContext
        var eventHandlers: [String: [JSValue]] = [:]
        var menuCallbacks: [String: JSValue] = [:]
        init(context: JSContext) { self.context = context }
    }

    private var runtimes: [String: LoadedRuntime] = [:]

    public init(defaults: UserDefaults = .standard, pluginsDirectory: URL? = nil) {
        self.defaults = defaults
        self.pluginsRoot = pluginsDirectory ?? Self.defaultPluginsDirectory()
        // 若上次启动期间某插件加载未完成（崩溃/卡死），本次自动停用防止永久阻塞播放。
        if let crashedID = defaults.string(forKey: Self.loadingMarkerKey), !crashedID.isEmpty {
            defaults.removeObject(forKey: Self.loadingMarkerKey)
            var map = (defaults.dictionary(forKey: Self.stateKey) as? [String: Bool]) ?? [:]
            map[crashedID] = false
            defaults.set(map, forKey: Self.stateKey)
            appendLog(crashedID, "Auto-disabled after incomplete load on previous launch.")
        }
        scanPlugins()
    }

    private static func defaultPluginsDirectory() -> URL {
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
        return base.appendingPathComponent("Orbiray/Plugins", isDirectory: true)
    }

    private func pruneDeadSessions() {
        attachedSessions.removeAll { $0.controller == nil }
    }

    public var pluginsDirectoryURL: URL { pluginsRoot }

    private func loadEnabledMap() -> [String: Bool] {
        (defaults.dictionary(forKey: Self.stateKey) as? [String: Bool]) ?? [:]
    }

    private func saveEnabledMap(_ map: [String: Bool]) {
        defaults.set(map, forKey: Self.stateKey)
    }

    private func appendLog(_ pluginName: String, _ message: String) {
        let entry = "[\(pluginName)] \(message)"
        logs.insert(entry, at: 0)
        if logs.count > 100 { logs.removeLast() }
    }

    public func clearLogs() {
        logs.removeAll()
    }

    public func scanPlugins() {
        let fm = FileManager.default
        try? fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
        let enabledMap = loadEnabledMap()
        guard let children = try? fm.contentsOfDirectory(
            at: pluginsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            plugins = []
            return
        }
        var found: [InstalledOrbirayPlugin] = []
        var seenIDs = Set<String>()
        for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard isDir else { continue }
            let manifestURL = url.appendingPathComponent("manifest.json")
            let manifest: OrbirayPluginManifest
            if let data = try? Data(contentsOf: manifestURL),
               let decoded = try? JSONDecoder().decode(OrbirayPluginManifest.self, from: data) {
                manifest = decoded
            } else {
                let fallbackJS = url.appendingPathComponent("main.js")
                guard fm.fileExists(atPath: fallbackJS.path) else { continue }
                manifest = OrbirayPluginManifest(id: url.lastPathComponent, name: url.lastPathComponent)
            }
            guard !manifest.id.isEmpty, seenIDs.insert(manifest.id).inserted else { continue }
            let enabled = enabledMap[manifest.id] ?? true
            found.append(InstalledOrbirayPlugin(manifest: manifest, directoryPath: url.path, enabled: enabled))
        }
        plugins = found
    }

    private static func sanitizedFolderID(from raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        let lowered = raw.lowercased().replacingOccurrences(of: " ", with: "-")
        let filtered = String(lowered.unicodeScalars.filter { allowed.contains($0) })
        let trimmed = filtered.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
            return "plugin-\(UUID().uuidString.prefix(6).lowercased())"
        }
        return String(trimmed.prefix(48))
    }

    private static func resolvedSafeEntryURL(directoryPath: String, entry: String) -> URL? {
        let dirURL = URL(fileURLWithPath: directoryPath).resolvingSymlinksInPath().standardizedFileURL
        let candidate = dirURL.appendingPathComponent(entry).resolvingSymlinksInPath().standardizedFileURL
        let prefix = dirURL.path.hasSuffix("/") ? dirURL.path : (dirURL.path + "/")
        guard candidate.path.hasPrefix(prefix) else { return nil }
        return candidate
    }

    /// 导入单个 `.js` 文件或插件文件夹（禁止路径穿越、同目录自删与无效目录污染）。
    @discardableResult
    public func installPlugin(from sourceURL: URL) throws -> InstalledOrbirayPlugin {
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)

        let canonicalRoot = pluginsRoot.resolvingSymlinksInPath().standardizedFileURL
        let canonicalSource = sourceURL.resolvingSymlinksInPath().standardizedFileURL
        let isDir = (try? sourceURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let destDir: URL
        if isDir {
            // 先校验源目录是否包含有效插件入口，再决定覆盖
            let srcManifestURL = canonicalSource.appendingPathComponent("manifest.json")
            let srcEntryName: String
            if let data = try? Data(contentsOf: srcManifestURL),
               let decoded = try? JSONDecoder().decode(OrbirayPluginManifest.self, from: data) {
                srcEntryName = decoded.entry
            } else {
                srcEntryName = "main.js"
            }
            guard let safeSrcEntry = Self.resolvedSafeEntryURL(directoryPath: canonicalSource.path, entry: srcEntryName),
                  fm.fileExists(atPath: safeSrcEntry.path) else {
                throw PlayerError.unsupportedFeature(uiText("插件目录缺少有效的 manifest.json 或入口脚本", "Plugin folder is missing a valid manifest.json or entry script"))
            }
            let safeFolder = Self.sanitizedFolderID(from: sourceURL.lastPathComponent)
            destDir = canonicalRoot.appendingPathComponent(safeFolder, isDirectory: true).standardizedFileURL
            if canonicalSource != destDir {
                let staging = canonicalRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: canonicalSource, to: staging)
                if fm.fileExists(atPath: destDir.path) { try fm.removeItem(at: destDir) }
                try fm.moveItem(at: staging, to: destDir)
            }
        } else {
            guard sourceURL.pathExtension.lowercased() == "js" else {
                throw PlayerError.unsupportedFeature(uiText("仅支持 .js 插件脚本或插件文件夹", "Only .js scripts or plugin folders are supported"))
            }
            let rawName = sourceURL.deletingPathExtension().lastPathComponent
            let safeId = Self.sanitizedFolderID(from: rawName)
            destDir = canonicalRoot.appendingPathComponent(safeId, isDirectory: true).standardizedFileURL
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let code = try Data(contentsOf: sourceURL)
            try code.write(to: destDir.appendingPathComponent("main.js"), options: .atomic)
            let manifest = OrbirayPluginManifest(
                id: safeId,
                name: rawName.isEmpty ? safeId : rawName,
                version: "1.0.0",
                description: uiText("用户导入的 JavaScript 插件", "User-imported JavaScript plugin")
            )
            let mData = try JSONEncoder().encode(manifest)
            try mData.write(to: destDir.appendingPathComponent("manifest.json"), options: .atomic)
        }
        scanPlugins()
        reloadAllRuntimes()
        let resolvedDestPath = destDir.resolvingSymlinksInPath().standardizedFileURL.path
        guard let installed = plugins.first(where: {
            URL(fileURLWithPath: $0.directoryPath).resolvingSymlinksInPath().standardizedFileURL.path == resolvedDestPath
        }) else {
            if canonicalSource != destDir {
                try? fm.removeItem(at: destDir)
            }
            throw PlayerError.loadFailed("Failed to register plugin")
        }
        return installed
    }

    /// 创建内置示例插件（展示自定义菜单、OSD 提示、倍速切换与事件监听）。
    @discardableResult
    public func createSamplePlugin() throws -> InstalledOrbirayPlugin {
        let fm = FileManager.default
        try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
        let dir = pluginsRoot.appendingPathComponent("orbiray-sample-helper", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = OrbirayPluginManifest(
            id: "orbiray-sample-helper",
            name: "Quick Speed & Jump Helper",
            version: "1.0.0",
            author: "Orbiray",
            description: "Sample JS plugin adding custom menu commands and playback event logging."
        )
        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        let script = """
        orbiray.console.log("Sample plugin loaded.");
        orbiray.menu.addItem("跳过片头 +90s", function() {
            orbiray.core.seekBy(90);
            orbiray.core.osd("插件：已快进 90 秒");
        });
        orbiray.menu.addItem("1.25x 精看模式", function() {
            orbiray.core.setSpeed(1.25);
            orbiray.core.osd("插件：已切换 1.25x");
        });
        orbiray.event.on("file-loaded", function(info) {
            orbiray.console.log("Loaded: " + (info && info.url ? info.url : ""));
        });
        """
        try Data(script.utf8).write(to: dir.appendingPathComponent("main.js"), options: .atomic)
        scanPlugins()
        reloadAllRuntimes()
        return plugins.first(where: { $0.id == manifest.id })!
    }

    public func setPluginEnabled(id: String, enabled: Bool) {
        var map = loadEnabledMap()
        map[id] = enabled
        saveEnabledMap(map)
        if let idx = plugins.firstIndex(where: { $0.id == id }) {
            plugins[idx].enabled = enabled
        }
        reloadAllRuntimes()
    }

    public func uninstallPlugin(id: String) {
        guard let plugin = plugins.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(atPath: plugin.directoryPath)
        var map = loadEnabledMap()
        map.removeValue(forKey: id)
        saveEnabledMap(map)
        scanPlugins()
        reloadAllRuntimes()
    }

    /// 绑定当前活动播放器会话并加载所有已启用的插件（支持多窗口独立聚焦与关闭恢复）。
    public func attach(controller: PlayerSessionController, onOSD: @escaping (String) -> Void) {
        pruneDeadSessions()
        let key = ObjectIdentifier(controller)
        attachedSessions.removeAll { $0.id == key }
        attachedSessions.append(WeakControllerBox(controller, onOSD: onOSD))
        controller.onPlaybackEvent = { [weak self, weak controller] name, payload in
            guard let self, let controller, self.activeController === controller else { return }
            self.dispatchEvent(name, payload: payload)
        }
        if runtimes.isEmpty {
            reloadAllRuntimes()
        }
    }

    /// 多窗口聚焦时将指定窗口的播放器会话提升为当前插件目标。
    public func activate(controller: PlayerSessionController) {
        pruneDeadSessions()
        let key = ObjectIdentifier(controller)
        guard let idx = attachedSessions.firstIndex(where: { $0.id == key }) else { return }
        let box = attachedSessions.remove(at: idx)
        attachedSessions.append(box)
    }

    public func detach(controller: PlayerSessionController) {
        controller.onPlaybackEvent = nil
        let key = ObjectIdentifier(controller)
        attachedSessions.removeAll { $0.id == key || $0.controller == nil }
        if attachedSessions.isEmpty {
            runtimes.removeAll()
            menuActions.removeAll()
        }
    }

    public func reloadAllRuntimes() {
        runtimes.removeAll()
        menuActions.removeAll()
        for plugin in plugins where plugin.enabled {
            loadRuntime(for: plugin)
        }
    }

    public func invokeMenuAction(id: String) {
        for (pluginID, runtime) in runtimes {
            if let callback = runtime.menuCallbacks[id] {
                _ = callback.call(withArguments: [])
                if let err = runtime.context.exception {
                    appendLog(pluginID, "Menu error: \(err.toString() ?? "unknown")")
                    runtime.context.exception = nil
                }
                return
            }
        }
    }

    public func dispatchEvent(_ name: String, payload: [String: Any] = [:]) {
        for (pluginID, runtime) in runtimes {
            guard let handlers = runtime.eventHandlers[name], !handlers.isEmpty else { continue }
            for cb in handlers {
                _ = cb.call(withArguments: [payload])
                if let err = runtime.context.exception {
                    appendLog(pluginID, "Event(\(name)) error: \(err.toString() ?? "unknown")")
                    runtime.context.exception = nil
                }
            }
        }
    }

    private func loadRuntime(for plugin: InstalledOrbirayPlugin) {
        guard let entryURL = Self.resolvedSafeEntryURL(directoryPath: plugin.directoryPath, entry: plugin.manifest.entry),
              let script = try? String(contentsOf: entryURL, encoding: .utf8),
              let ctx = JSContext() else {
            appendLog(plugin.manifest.name, "Failed to read safe entry \(plugin.manifest.entry)")
            return
        }
        let runtime = LoadedRuntime(context: ctx)
        let pluginName = plugin.manifest.name
        let pluginID = plugin.id

        ctx.exceptionHandler = { [weak self] _, exception in
            let msg = exception?.toString() ?? "JS exception"
            Task { @MainActor [weak self] in
                self?.appendLog(pluginName, "Error: \(msg)")
            }
        }

        let coreObj = JSValue(newObjectIn: ctx)!
        let pauseFn: @convention(block) () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.activeController?.pause() }
        }
        let resumeFn: @convention(block) () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.activeController?.play() }
        }
        let seekFn: @convention(block) (Double) -> Void = { [weak self] sec in
            guard sec.isFinite else { return }
            Task { @MainActor [weak self] in self?.activeController?.seek(to: sec, exact: true) }
        }
        let seekByFn: @convention(block) (Double) -> Void = { [weak self] delta in
            guard delta.isFinite else { return }
            Task { @MainActor [weak self] in self?.activeController?.seekBy(delta: delta, exact: false) }
        }
        let speedFn: @convention(block) (Double) -> Void = { [weak self] rate in
            guard rate.isFinite else { return }
            Task { @MainActor [weak self] in self?.activeController?.setRate(Float(rate)) }
        }
        let osdFn: @convention(block) (String) -> Void = { [weak self] msg in
            Task { @MainActor [weak self] in self?.activeOSDHandler?(msg) }
        }
        let statusFn: @convention(block) () -> [String: Any] = { [weak self] in
            guard let c = self?.activeController else { return [:] }
            return [
                "time": c.currentTime,
                "duration": c.duration,
                "rate": Double(c.playbackRate),
                "paused": !c.state.isPlaying,
                "url": c.currentMediaURL?.absoluteString ?? ""
            ]
        }
        coreObj.setObject(pauseFn, forKeyedSubscript: "pause" as NSString)
        coreObj.setObject(resumeFn, forKeyedSubscript: "resume" as NSString)
        coreObj.setObject(seekFn, forKeyedSubscript: "seek" as NSString)
        coreObj.setObject(seekByFn, forKeyedSubscript: "seekBy" as NSString)
        coreObj.setObject(speedFn, forKeyedSubscript: "setSpeed" as NSString)
        coreObj.setObject(osdFn, forKeyedSubscript: "osd" as NSString)
        coreObj.setObject(statusFn, forKeyedSubscript: "getStatus" as NSString)

        let mpvObj = JSValue(newObjectIn: ctx)!
        let mpvGetFn: @convention(block) (String) -> String? = { [weak self] key in
            self?.activeController?.queryMPVStringProperty(key)
        }
        let mpvSetFn: @convention(block) (String, JSValue?) -> Bool = { [weak self] key, val in
            guard let str = val?.toString() else { return false }
            return self?.activeController?.setMPVStringProperty(key, value: str) ?? false
        }
        // 使用 JSValue 显式转换数组元素，避免 JS 传入数字（如 ["seek", 10]）时触发 Swift [String] 桥接 SIGTRAP 崩溃。
        let mpvCmdFn: @convention(block) (JSValue?) -> Bool = { [weak self] argsVal in
            guard let argsVal, argsVal.isArray else { return false }
            let count = Int(argsVal.objectForKeyedSubscript("length")?.toInt32() ?? 0)
            guard count > 0 && count <= 32 else { return false }
            var converted: [String] = []
            converted.reserveCapacity(count)
            for i in 0..<count {
                guard let elem = argsVal.atIndex(i), !elem.isUndefined, !elem.isNull,
                      let text = elem.toString() else { return false }
                converted.append(text)
            }
            return self?.activeController?.executeMPVCommand(converted) ?? false
        }
        mpvObj.setObject(mpvGetFn, forKeyedSubscript: "getString" as NSString)
        mpvObj.setObject(mpvSetFn, forKeyedSubscript: "set" as NSString)
        mpvObj.setObject(mpvCmdFn, forKeyedSubscript: "command" as NSString)

        let eventObj = JSValue(newObjectIn: ctx)!
        let onEventFn: @convention(block) (String, JSValue) -> Void = { [weak runtime] eventName, callback in
            guard let runtime, callback.isObject else { return }
            runtime.eventHandlers[eventName, default: []].append(callback)
        }
        eventObj.setObject(onEventFn, forKeyedSubscript: "on" as NSString)

        let menuObj = JSValue(newObjectIn: ctx)!
        let addMenuFn: @convention(block) (String, JSValue) -> Void = { [weak self, weak runtime] title, callback in
            guard let self, let runtime, callback.isObject else { return }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let actionID = "\(pluginID)#\(runtime.menuCallbacks.count)#\(trimmed)"
            runtime.menuCallbacks[actionID] = callback
            self.menuActions.append(PluginMenuAction(id: actionID, pluginID: pluginID, pluginName: pluginName, title: trimmed))
        }
        menuObj.setObject(addMenuFn, forKeyedSubscript: "addItem" as NSString)

        let consoleObj = JSValue(newObjectIn: ctx)!
        let logFn: @convention(block) (String) -> Void = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(pluginName, msg) }
        }
        consoleObj.setObject(logFn, forKeyedSubscript: "log" as NSString)

        let rootObj = JSValue(newObjectIn: ctx)!
        rootObj.setObject(coreObj, forKeyedSubscript: "core" as NSString)
        rootObj.setObject(mpvObj, forKeyedSubscript: "mpv" as NSString)
        rootObj.setObject(eventObj, forKeyedSubscript: "event" as NSString)
        rootObj.setObject(menuObj, forKeyedSubscript: "menu" as NSString)
        rootObj.setObject(consoleObj, forKeyedSubscript: "console" as NSString)
        ctx.setObject(rootObj, forKeyedSubscript: "orbiray" as NSString)

        runtimes[pluginID] = runtime
        defaults.set(pluginID, forKey: Self.loadingMarkerKey)
        _ = ctx.evaluateScript(script)
        defaults.removeObject(forKey: Self.loadingMarkerKey)
    }
}
