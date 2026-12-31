import CorePlayer
import PlatformHUD
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// 截图与播放外观/触控板手势设置（对标 IINA）。
struct ScreenshotAndAppearanceSettingsView: View {
    @State private var prefs: ScreenshotPreferences = .load()
    @AppStorage(MacOSCStyle.storageKey) private var oscStyleRaw = MacOSCStyle.floating.rawValue
    @AppStorage(MacScrollAction.horizontalKey) private var horizontalScrollRaw = MacScrollAction.seek.rawValue
    @AppStorage(MacScrollAction.verticalKey) private var verticalScrollRaw = MacScrollAction.volume.rawValue
    @AppStorage("Orbiray.mac.autoResizeWindow") private var autoResizeWindow = false

    var body: some View {
        Form {
            Section(uiText("视频截屏", "Screenshots")) {
                Picker(uiText("图片格式", "Format"), selection: $prefs.format) {
                    ForEach(ScreenshotFormat.writableCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .onAppear {
                    if !prefs.format.isEncodingSupported {
                        prefs.format = prefs.format.effectiveWritableFormat
                    }
                }
                Toggle(uiText("截屏包含字幕", "Include Subtitles"), isOn: $prefs.includeSubtitles)
                #if !os(tvOS)
                Toggle(uiText("截屏后自动复制到剪贴板", "Copy to Clipboard Automatically"), isOn: $prefs.copyToClipboard)
                #endif
                #if os(macOS)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(uiText("保存目录", "Save Folder"))
                        Text(prefs.resolvedDirectoryURL().path)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button(uiText("选择…", "Choose…")) {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            prefs.customDirectoryPath = url.path
                        }
                    }
                    if !prefs.customDirectoryPath.isEmpty {
                        Button(uiText("默认", "Default")) {
                            prefs.customDirectoryPath = ""
                        }
                    }
                }
                #endif
                Text(uiText(
                    "PNG 格式采用 16-bit 原分辨率无损保存，完整保留 HDR（PQ/HLG）与广色域（Display P3/BT.2020）色彩配置，剪贴板同步写入原始无损文件字节。",
                    "PNG saves lossless 16-bit full-resolution frames preserving HDR (PQ/HLG) and wide-gamut (Display P3/BT.2020) profiles, and copies raw lossless bytes to the clipboard."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            #if os(macOS)
            Section(uiText("macOS 播放栏与窗口", "macOS OSC & Window")) {
                Picker(uiText("播控栏风格 (OSC)", "On-Screen Controller Style"), selection: $oscStyleRaw) {
                    ForEach(MacOSCStyle.allCases) { style in
                        Text(style.displayName).tag(style.rawValue)
                    }
                }
                Toggle(uiText("独立窗口按视频分辨率自动适配尺寸", "Auto-Resize Standalone Window to Video"), isOn: $autoResizeWindow)
            }

            Section(uiText("触控板与滚轮手势", "Trackpad & Scroll Gestures")) {
                Picker(uiText("双指左右滑动", "Horizontal Scroll / Swipe"), selection: $horizontalScrollRaw) {
                    ForEach(MacScrollAction.allCases) { act in
                        Text(act.displayName).tag(act.rawValue)
                    }
                }
                Picker(uiText("双指上下滑动 / 滚轮", "Vertical Scroll / Wheel"), selection: $verticalScrollRaw) {
                    ForEach(MacScrollAction.allCases) { act in
                        Text(act.displayName).tag(act.rawValue)
                    }
                }
                Text(uiText("双指捏合可直接缩放视频画面；在播放画面任意位置右键即可唤出完整功能菜单。", "Pinch to zoom video; right-click anywhere on the video for the full context menu."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("截屏、外观与手势", "Screenshots & Interface"))
        .onChange(of: prefs) { _, updated in
            updated.save()
        }
    }
}

#if os(macOS)
/// macOS 快捷键方案与按键录制编辑器（支持 Orbiray / IINA / mpv / VLC 预设 + 自定义 mpv 命令 + `input.conf` 导出）。
struct KeyBindingsSettingsView: View {
    @ObservedObject private var store = KeyBindingStore.shared
    @State private var search = ""
    @State private var recordingEntryID: String?
    @State private var customMPVCommand = ""
    @State private var pendingNewAction: PlayerCommandAction = .screenshot
    @State private var statusMessage: String?

    private var filtered: [KeyBindingEntry] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.bindings }
        return store.bindings.filter {
            $0.action.displayName.localizedCaseInsensitiveContains(q)
                || $0.chord.displayString.localizedCaseInsensitiveContains(q)
                || ($0.customCommand?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        Form {
            Section(uiText("快捷键方案预设", "Key Binding Preset")) {
                Picker(uiText("当前方案", "Active Preset"), selection: Binding(
                    get: { store.activePreset },
                    set: { store.applyPreset($0); statusMessage = uiText("已切换到 \($0.displayName)", "Switched to \($0.displayName)") }
                )) {
                    ForEach(KeyBindingPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                HStack(spacing: 10) {
                    Button(uiText("恢复当前方案默认", "Reset Preset")) {
                        store.resetToCurrentPreset()
                        statusMessage = uiText("已恢复默认按键映射", "Reset to preset defaults")
                    }
                    Button(uiText("导出 input.conf…", "Export input.conf…")) {
                        exportInputConf()
                    }
                }
                if let statusMessage {
                    Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(uiText("添加播放器动作或自定义 mpv 命令", "Add Action or Custom mpv Binding")) {
                HStack(spacing: 8) {
                    Picker(uiText("内置动作", "Built-in Action"), selection: $pendingNewAction) {
                        ForEach(PlayerCommandAction.allCases.filter { $0 != .customMPVCommand }) { action in
                            Text(action.displayName).tag(action)
                        }
                    }
                    Button(uiText("添加并录制", "Add & Record")) {
                        let entry = KeyBindingEntry(
                            chord: KeyChord(keyCode: KeyChord.unassignedKeyCode, keyLabel: uiText("未绑定", "Unassigned")),
                            action: pendingNewAction
                        )
                        store.upsert(entry)
                        recordingEntryID = entry.id
                    }
                }
                HStack(spacing: 8) {
                    TextField(uiText("自定义 mpv 命令，如 add contrast 5 或 cycle deband", "Custom mpv command, e.g. add contrast 5"), text: $customMPVCommand)
                        .adaptiveTextFieldStyle()
                    Button(uiText("添加并录制按键", "Add & Record")) {
                        let cmd = customMPVCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cmd.isEmpty else { return }
                        let entry = KeyBindingEntry(
                            chord: KeyChord(keyCode: KeyChord.unassignedKeyCode, keyLabel: uiText("未绑定", "Unassigned")),
                            action: .customMPVCommand,
                            customCommand: cmd
                        )
                        store.upsert(entry)
                        recordingEntryID = entry.id
                        customMPVCommand = ""
                    }
                    .disabled(customMPVCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section(uiText("按键映射表（\(filtered.count)）", "Bindings (\(filtered.count))")) {
                TextField(uiText("搜索动作或按键…", "Filter actions or keys…"), text: $search)
                    .adaptiveTextFieldStyle()
                ForEach(filtered) { entry in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.action.displayName)
                                .font(.subheadline)
                            if let cmd = entry.customCommand, !cmd.isEmpty {
                                Text(cmd)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if recordingEntryID == entry.id {
                            KeyChordRecorderField(
                                onCaptured: { chord in
                                    var updated = entry
                                    updated.chord = chord
                                    store.upsert(updated)
                                    if recordingEntryID == entry.id {
                                        recordingEntryID = nil
                                    }
                                    statusMessage = uiText("已绑定 \(chord.displayString) → \(entry.action.displayName)", "Bound \(chord.displayString)")
                                },
                                onCancel: {
                                    if recordingEntryID == entry.id {
                                        recordingEntryID = nil
                                    }
                                }
                            )
                            .frame(width: 140, height: 24)
                        } else {
                            Button(entry.chord.displayString) {
                                recordingEntryID = entry.id
                            }
                            .buttonStyle(.bordered)
                            .font(.caption.monospaced())
                        }
                        Button {
                            store.remove(id: entry.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("快捷键", "Key Bindings"))
    }

    private func exportInputConf() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbiray-input.conf"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try store.exportInputConf().write(to: url, atomically: true, encoding: .utf8)
                statusMessage = uiText("已导出到 \(url.lastPathComponent)", "Exported to \(url.lastPathComponent)")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }
}

private struct KeyChordRecorderField: NSViewRepresentable {
    let onCaptured: (KeyChord) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.onCaptured = onCaptured
        view.onCancel = onCancel
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ nsView: RecorderView, context: Context) {
        nsView.onCaptured = onCaptured
        nsView.onCancel = onCancel
    }

    final class RecorderView: NSView {
        var onCaptured: ((KeyChord) -> Void)?
        var onCancel: (() -> Void)?
        private var didFinish = false
        override var acceptsFirstResponder: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            let str = NSAttributedString(
                string: uiText("请按下快捷键…", "Press shortcut…"),
                attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 11, weight: .medium)]
            )
            let size = str.size()
            str.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
        }

        override func keyDown(with event: NSEvent) {
            guard !didFinish else { return }
            didFinish = true
            if event.keyCode == 53 {
                onCancel?()
                return
            }
            onCaptured?(KeyChord.from(event: event))
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else {
                return super.performKeyEquivalent(with: event)
            }
            guard !didFinish else { return true }
            didFinish = true
            if event.keyCode == 53 {
                onCancel?()
                return true
            }
            onCaptured?(KeyChord.from(event: event))
            return true
        }

        override func resignFirstResponder() -> Bool {
            let ok = super.resignFirstResponder()
            if ok && !didFinish {
                didFinish = true
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            }
            return ok
        }
    }
}
#endif

/// 自定义 GLSL 着色器（Anime4K / FSRCNNX / KrigBilateral）与 `mpv.conf` 高级配置页。
struct ShadersAndMPVConfSettingsView: View {
    @ObservedObject private var store = MPVAdvancedConfigStore.shared
    @State private var statusMessage: String?
    #if os(iOS)
    @State private var importingShader = false
    #endif

    private var parsePreview: MPVConfParser.ParseResult {
        store.resolvedCustomMPVOptions()
    }

    var body: some View {
        Form {
            Section(uiText("自定义 GLSL 着色器（Anime4K / FSRCNNX 等）", "Custom GLSL Shaders (Anime4K / FSRCNNX)")) {
                if store.shaders.isEmpty {
                    Text(uiText("尚未导入着色器。可导入 .glsl 或 .hook 着色器文件，在 libmpv 播放时自动挂载并支持实时开关。", "No shaders imported. Import .glsl or .hook shader files to apply in libmpv."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.shaders) { shader in
                        HStack {
                            Toggle(shader.name, isOn: Binding(
                                get: { shader.enabled },
                                set: { _ in store.toggleShader(id: shader.id) }
                            ))
                            Spacer()
                            Button(role: .destructive) {
                                store.removeShader(id: shader.id)
                            } label: {
                                Image(systemName: "trash").font(.caption)
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                    .onMove { store.moveShaders(from: $0, to: $1) }
                }

                #if os(macOS)
                Button(uiText("导入 .glsl / .hook 着色器…", "Import .glsl / .hook Shader…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.allowsMultipleSelection = true
                    panel.allowedContentTypes = ["glsl", "hook", "frag"].compactMap { UTType(filenameExtension: $0) } + [.plainText]
                    if panel.runModal() == .OK {
                        var imported = 0
                        for url in panel.urls {
                            if (try? store.importShader(from: url)) != nil { imported += 1 }
                        }
                        statusMessage = uiText("已导入 \(imported) 个着色器", "Imported \(imported) shader(s)")
                    }
                }
                #elseif os(iOS)
                Button(uiText("导入 .glsl / .hook 着色器…", "Import .glsl / .hook Shader…")) {
                    importingShader = true
                }
                .fileImporter(
                    isPresented: $importingShader,
                    allowedContentTypes: ["glsl", "hook"].compactMap { UTType(filenameExtension: $0) } + [.plainText],
                    allowsMultipleSelection: true
                ) { result in
                    if case .success(let urls) = result {
                        var imported = 0
                        for url in urls {
                            if (try? store.importShader(from: url)) != nil { imported += 1 }
                        }
                        statusMessage = uiText("已导入 \(imported) 个着色器", "Imported \(imported) shader(s)")
                    }
                }
                #endif
                if let statusMessage {
                    Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(uiText("自定义 mpv.conf 高级参数", "Custom mpv.conf")) {
                Toggle(uiText("启用自定义 mpv.conf 透传", "Enable Custom mpv.conf"), isOn: $store.enableCustomMPVConf)
                if store.enableCustomMPVConf {
                    #if os(macOS)
                    HStack {
                        TextField(uiText("可选外部 mpv.conf 路径…", "Optional external mpv.conf path…"), text: $store.customMPVConfFilePath)
                            .adaptiveTextFieldStyle()
                        Button(uiText("选择…", "Browse…")) {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.allowedContentTypes = [.plainText, .data]
                            if panel.runModal() == .OK, let url = panel.url {
                                store.customMPVConfFilePath = url.path
                            }
                        }
                    }
                    #endif
                    #if !os(tvOS)
                    TextEditor(text: $store.customMPVConfText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 110)
                    #endif
                    Text(uiText("每行一条 key=value（如 deband-iterations=2、dither-depth=auto），下次加载影片生效。核心渲染与脚本注入键已自动安全隔离。", "One key=value per line (e.g. deband-iterations=2). Unsafe script/VO overrides are filtered automatically."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if !parsePreview.options.isEmpty {
                        Text(uiText("已解析 \(parsePreview.options.count) 条有效选项", "Parsed \(parsePreview.options.count) valid option(s)"))
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                    ForEach(parsePreview.warnings, id: \.self) { warn in
                        Text(warn)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("GLSL 着色器与 mpv.conf", "Shaders & mpv.conf"))
    }
}

/// 跨三端 JavaScript 插件管理与日志面板（基于系统原生 JavaScriptCore 沙箱）。
struct PluginsSettingsView: View {
    @ObservedObject private var manager = OrbirayPluginManager.shared
    @State private var statusMessage: String?
    #if os(iOS)
    @State private var importingJS = false
    #endif

    var body: some View {
        Form {
            Section(uiText("已安装插件（\(manager.plugins.count)）", "Installed Plugins (\(manager.plugins.count))")) {
                if manager.plugins.isEmpty {
                    Text(uiText("暂无插件。支持导入 .js 脚本或包含 manifest.json 的插件目录，也可一键创建内置示例插件体验 API。", "No plugins installed. Import a .js script or create the built-in sample plugin."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(manager.plugins) { plugin in
                        HStack(spacing: 10) {
                            Toggle(isOn: Binding(
                                get: { plugin.enabled },
                                set: { manager.setPluginEnabled(id: plugin.id, enabled: $0) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(plugin.manifest.name)  v\(plugin.manifest.version)")
                                        .font(.subheadline.weight(.medium))
                                    if !plugin.manifest.description.isEmpty {
                                        Text(plugin.manifest.description)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Button(role: .destructive) {
                                manager.uninstallPlugin(id: plugin.id)
                            } label: {
                                Image(systemName: "trash").font(.caption)
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                }

                HStack(spacing: 10) {
                    #if os(macOS)
                    Button(uiText("导入插件…", "Import Plugin…")) {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.allowedContentTypes = [.javaScript, .folder]
                        if panel.runModal() == .OK, let url = panel.url {
                            do {
                                let installed = try manager.installPlugin(from: url)
                                statusMessage = uiText("已安装插件：\(installed.manifest.name)", "Installed: \(installed.manifest.name)")
                            } catch {
                                statusMessage = error.localizedDescription
                            }
                        }
                    }
                    #elseif os(iOS)
                    Button(uiText("导入 .js 插件…", "Import .js Plugin…")) {
                        importingJS = true
                    }
                    .fileImporter(isPresented: $importingJS, allowedContentTypes: [.javaScript, .plainText]) { result in
                        if case .success(let url) = result {
                            do {
                                let installed = try manager.installPlugin(from: url)
                                statusMessage = uiText("已安装插件：\(installed.manifest.name)", "Installed: \(installed.manifest.name)")
                            } catch {
                                statusMessage = error.localizedDescription
                            }
                        }
                    }
                    #endif

                    Button(uiText("生成示例插件", "Create Sample Plugin")) {
                        do {
                            let sample = try manager.createSamplePlugin()
                            statusMessage = uiText("已创建并启用：\(sample.manifest.name)", "Created: \(sample.manifest.name)")
                        } catch {
                            statusMessage = error.localizedDescription
                        }
                    }
                    Button(uiText("重载", "Reload")) {
                        manager.scanPlugins()
                        manager.reloadAllRuntimes()
                        statusMessage = uiText("已重新加载全部插件", "Reloaded plugins")
                    }
                }
                if let statusMessage {
                    Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(uiText("插件运行日志", "Plugin Console")) {
                if manager.logs.isEmpty {
                    Text(uiText("暂无插件输出日志。", "No console output yet."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(manager.logs.prefix(20).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Button(uiText("清空日志", "Clear Logs")) { manager.clearLogs() }
                        .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("JavaScript 插件", "Plugins"))
    }
}

/// 网络流（`yt-dlp`）、命令行工具（`orbiray-cli`）、默认播放器关联与最近播放历史页。
struct IntegrationsAndHistorySettingsView: View {
    var onOpenNetworkStreamURL: (() -> Void)?
    var onPlayHistoryItem: ((PlaybackHistoryItem) -> Void)?

    @ObservedObject private var history = PlaybackHistoryStore.shared
    @AppStorage(NetworkStreamResolver.ytdlpCustomPathKey) private var ytdlpCustomPath = ""
    @State private var cliStatus: String?
    @State private var defaultAppStatus: String?

    var body: some View {
        Form {
            if let onOpenNetworkStreamURL {
                Section(uiText("网络流媒体", "Network Streams")) {
                    Button {
                        onOpenNetworkStreamURL()
                    } label: {
                        Label(uiText("打开网络流 URL（HTTP / HLS / RTSP / yt-dlp）…", "Open Network Stream URL…"), systemImage: "link.badge.plus")
                    }
                }
            }

            #if os(macOS)
            Section(uiText("yt-dlp 网页视频解析", "yt-dlp Integration")) {
                if let found = NetworkStreamResolver.locateYTDLP() {
                    Label(uiText("已就绪：\(found)", "Ready: \(found)"), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Label(uiText("未检测到 yt-dlp（可运行 brew install yt-dlp）", "yt-dlp not detected (run 'brew install yt-dlp')"), systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    TextField(uiText("自定义 yt-dlp 路径（留空自动查找）", "Custom yt-dlp binary path (optional)"), text: $ytdlpCustomPath)
                        .adaptiveTextFieldStyle()
                    Button(uiText("选择…", "Browse…")) {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            ytdlpCustomPath = url.path
                        }
                    }
                }
            }

            Section(uiText("命令行工具与默认播放器", "CLI Tool & Default App")) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(uiText("命令行工具 (orbiray-cli)", "Command-Line Tool (orbiray-cli)"))
                        Text(uiText("支持终端运行 orbiray-cli <文件或URL> [--start 秒] [--music] [--new-window]", "Run orbiray-cli <file|url> [--start sec] [--music] from Terminal"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(uiText("安装到 ~/.local/bin", "Install CLI")) {
                        installCLITool()
                    }
                }
                if let cliStatus {
                    Text(cliStatus).font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(uiText("设为系统默认视频播放器", "Set as Default Video Player"))
                        Text(uiText("将 .mkv / .mp4 / .mov / .m4v / .webm / .avi / .ts 等常见格式默认关联到 Orbiray", "Register Orbiray as default handler for MKV, MP4, MOV, WebM, AVI, TS"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(uiText("一键关联", "Set as Default")) {
                        registerAsDefaultVideoPlayer()
                    }
                }
                if let defaultAppStatus {
                    Text(defaultAppStatus).font(.caption).foregroundStyle(.secondary)
                }
            }
            #endif

            Section(uiText("最近播放历史（\(history.items.count)）", "Recent Playback History (\(history.items.count))")) {
                if history.items.isEmpty {
                    Text(uiText("暂无最近播放记录。", "No recent playback history."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(history.items) { item in
                        HStack {
                            Button {
                                onPlayHistoryItem?(item)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text(item.url?.isFileURL == true ? (item.url?.path ?? item.urlString) : item.urlString)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                            Button {
                                history.remove(id: item.id)
                            } label: {
                                Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                    Button(uiText("清除全部历史记录", "Clear All History"), role: .destructive) {
                        history.clearAll()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("网络流、工具与历史", "Integrations & History"))
    }

    #if os(macOS)
    private func installCLITool() {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/orbiray-cli")
        let targetDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        let target = targetDir.appendingPathComponent("orbiray-cli")
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            // 使用 attributesOfItem（lstat 语义）检测并清理失效悬空软链，防止升级移动 App 后报 File exists。
            if (try? FileManager.default.attributesOfItem(atPath: target.path)) != nil {
                try FileManager.default.removeItem(at: target)
            }
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                try FileManager.default.createSymbolicLink(at: target, withDestinationURL: bundled)
            } else {
                // 若当前在 SwiftPM 调试环境中未打包 bundled 脚本，则写入不依赖 python3 的深链包装脚本
                let script = """
                #!/bin/sh
                LINK="$(/usr/bin/osascript -l JavaScript - "$1" <<'JXA'
                function run(argv) { return "orbiray://open?url=" + encodeURIComponent(argv[0]); }
                JXA
                )"
                exec /usr/bin/open "$LINK"
                """
                try Data(script.utf8).write(to: target, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            }
            cliStatus = uiText("已安装到 \(target.path)（请确保 ~/.local/bin 在 PATH 中）", "Installed to \(target.path)")
        } catch {
            cliStatus = uiText("安装失败：\(error.localizedDescription)", "Install failed: \(error.localizedDescription)")
        }
    }

    private func registerAsDefaultVideoPlayer() {
        let appURL = Bundle.main.bundleURL
        let extensions = ["mkv", "mp4", "mov", "m4v", "webm", "avi", "ts", "m2ts", "flv", "wmv"]
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        Task { @MainActor in
            var okCount = 0
            for ut in types {
                do {
                    try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: ut)
                    okCount += 1
                } catch {
                    continue
                }
            }
            defaultAppStatus = okCount > 0
                ? uiText("已将 \(okCount)/\(types.count) 种视频格式默认关联到 Orbiray", "Associated \(okCount)/\(types.count) video formats with Orbiray")
                : uiText("系统拒绝自动更改默认关联，请在访达右键文件 → 显示简介 → 打开方式中全部更改。", "macOS blocked automatic association; use Finder → Get Info → Open With → Change All.")
        }
    }
    #endif
}

// MARK: - 4 档跳转步长、固定片头片尾跳过、常驻 OSD 与桌面窗口控制设置

struct PlaybackControlAndWindowSettingsView: View {
    @State private var seekPrefs = SeekStepPreferences.load()
    @State private var windowPrefs = DesktopWindowPreferences.load()
    @State private var osdPrefs = StatusOSDOverlayPreferences.load()
    @ObservedObject private var skipStore = IntroOutroSkipRuleStore.shared

    @State private var newRuleScope = "global"
    @State private var newRuleName = ""
    @State private var newIntroSeconds: Double = 90
    @State private var newOutroSeconds: Double = 90
    @State private var newAutoSkipIntro = false

    var body: some View {
        Form {
            Section(uiText("4 档自定义跳转步长与倍速", "4-Tier Seek Steps & Speed")) {
                adaptiveStepRow(
                    title: uiText("短跳转（方向键 / HUD 快进退）：\(Int(seekPrefs.shortSeconds)) 秒", "Short Seek: \(Int(seekPrefs.shortSeconds))s"),
                    value: $seekPrefs.shortSeconds,
                    range: 1...60,
                    step: 1
                )
                adaptiveStepRow(
                    title: uiText("中跳转：\(Int(seekPrefs.mediumSeconds)) 秒", "Medium Seek: \(Int(seekPrefs.mediumSeconds))s"),
                    value: $seekPrefs.mediumSeconds,
                    range: 5...180,
                    step: 5
                )
                adaptiveStepRow(
                    title: uiText("长跳转：\(Int(seekPrefs.longSeconds)) 秒", "Long Seek: \(Int(seekPrefs.longSeconds))s"),
                    value: $seekPrefs.longSeconds,
                    range: 15...600,
                    step: 15
                )
                adaptiveStepRow(
                    title: uiText("超长跳转：\(Int(seekPrefs.extraLongSeconds)) 秒", "Extra-Long Seek: \(Int(seekPrefs.extraLongSeconds))s"),
                    value: $seekPrefs.extraLongSeconds,
                    range: 60...1800,
                    step: 30
                )
                Toggle(uiText("大幅跳转（>20s）优先关键帧（更快起画；短步长始终精确）", "Prefer Keyframe Seek for Large Jumps (>20s)"), isOn: $seekPrefs.preferKeyframeSeek)
                #if os(macOS)
                Picker(uiText("快捷键倍速微调步进", "Speed Step"), selection: $seekPrefs.speedStep) {
                    Text("0.1x").tag(Float(0.1))
                    Text("0.25x").tag(Float(0.25))
                    Text("0.5x").tag(Float(0.5))
                }
                #elseif os(iOS)
                Picker(uiText("长按画面临时加速倍率", "Long-Press Boost Rate"), selection: $seekPrefs.longPressBoostRate) {
                    Text("1.5x").tag(Float(1.5))
                    Text("2.0x").tag(Float(2.0))
                    Text("2.5x").tag(Float(2.5))
                    Text("3.0x").tag(Float(3.0))
                    Text("4.0x").tag(Float(4.0))
                }
                #endif
            }

            #if os(macOS)
            Section(uiText("macOS 窗口与鼠标按键策略", "macOS Window & Mouse Controls")) {
                Picker(uiText("默认窗口置顶", "Default Always on Top"), selection: $windowPrefs.alwaysOnTop) {
                    ForEach(AlwaysOnTopMode.allCases) { m in Text(m.displayName).tag(m) }
                }
                HStack {
                    Text(uiText("窗口不透明度 \(Int((windowPrefs.windowOpacity * 100).rounded()))%", "Window Opacity \(Int((windowPrefs.windowOpacity * 100).rounded()))%"))
                    Slider(value: $windowPrefs.windowOpacity, in: 0.25...1.0, step: 0.05)
                }
                Toggle(uiText("无边框精简播放窗口模式", "Borderless Minimal Window"), isOn: $windowPrefs.borderlessMode)
                Picker(uiText("播完自动动作", "After Playback Ends"), selection: $windowPrefs.postPlaybackAction) {
                    ForEach(PostPlaybackAction.allCases) { act in Text(act.displayName).tag(act) }
                }
                Picker(uiText("画面单击动作", "Single Click"), selection: $windowPrefs.singleClickAction) {
                    ForEach(MacMouseClickAction.allCases) { act in Text(act.displayName).tag(act) }
                }
                Picker(uiText("画面双击动作", "Double Click"), selection: $windowPrefs.doubleClickAction) {
                    ForEach(MacMouseClickAction.allCases) { act in Text(act.displayName).tag(act) }
                }
                Picker(uiText("鼠标中键动作", "Middle Click"), selection: $windowPrefs.middleClickAction) {
                    ForEach(MacMouseClickAction.allCases) { act in Text(act.displayName).tag(act) }
                }
            }
            #endif

            Section(uiText("常驻右上角状态 OSD", "Persistent Status OSD")) {
                Toggle(uiText("启用常驻状态浮层", "Enable Persistent Status OSD"), isOn: $osdPrefs.enabled)
                if osdPrefs.enabled {
                    Toggle(uiText("显示系统时钟", "Show System Clock"), isOn: $osdPrefs.showSystemClock)
                    Toggle(uiText("显示剩余时长与预计结束时间", "Show Remaining & End Time"), isOn: $osdPrefs.showRemainingAndEndTime)
                    #if !os(tvOS)
                    Toggle(uiText("显示电池电量", "Show Battery Level"), isOn: $osdPrefs.showBatteryLevel)
                    #endif
                    Toggle(uiText("显示实时编码与帧率", "Show Codec & FPS"), isOn: $osdPrefs.showPlaybackSpecs)
                }
            }

            Section(uiText("自定义固定片头 / 片尾跳过（无章节片源适用）", "Custom Intro / Outro Skip Seconds")) {
                ForEach(skipStore.rules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.displayName).font(.subheadline)
                            Text(uiText(
                                "匹配：\(rule.scopeKey) · 片头 \(Int(rule.introSkipSeconds))s · 片尾 \(Int(rule.outroSkipSeconds))s\(rule.autoSkipIntro ? " · 自动跳片头" : "")",
                                "Match: \(rule.scopeKey) · Intro \(Int(rule.introSkipSeconds))s · Outro \(Int(rule.outroSkipSeconds))s"
                            ))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            skipStore.remove(id: rule.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
                    }
                }
                TextField(uiText("剧集关键字（填 global 为全局默认）", "Series keyword or 'global'"), text: $newRuleScope)
                    .adaptiveTextFieldStyle()
                TextField(uiText("规则名称（如：名侦探柯南）", "Rule label"), text: $newRuleName)
                    .adaptiveTextFieldStyle()
                adaptiveStepRow(
                    title: uiText("跳过片头：\(Int(newIntroSeconds)) 秒", "Intro Skip: \(Int(newIntroSeconds))s"),
                    value: $newIntroSeconds,
                    range: 0...300,
                    step: 5
                )
                adaptiveStepRow(
                    title: uiText("跳过片尾：\(Int(newOutroSeconds)) 秒", "Outro Skip: \(Int(newOutroSeconds))s"),
                    value: $newOutroSeconds,
                    range: 0...300,
                    step: 5
                )
                Toggle(uiText("进入片头区间自动跳过（无需点击按钮）", "Auto-Skip Intro Automatically"), isOn: $newAutoSkipIntro)
                Button(uiText("添加 / 更新跳过规则", "Save Skip Rule")) {
                    let key = newRuleScope.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { return }
                    let label = newRuleName.trimmingCharacters(in: .whitespacesAndNewlines)
                    skipStore.upsert(IntroOutroSkipRule(
                        scopeKey: key,
                        displayName: label.isEmpty ? key : label,
                        introSkipSeconds: newIntroSeconds,
                        outroSkipSeconds: newOutroSeconds,
                        autoSkipIntro: newAutoSkipIntro
                    ))
                    newRuleName = ""
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("跳转、跳过规则与窗口控制", "Playback & Window Controls"))
        .onAppear {
            seekPrefs = SeekStepPreferences.load()
            windowPrefs = DesktopWindowPreferences.load()
            osdPrefs = StatusOSDOverlayPreferences.load()
        }
        .onChange(of: seekPrefs) { _, v in v.save() }
        .onChange(of: windowPrefs) { _, v in v.save() }
        .onChange(of: osdPrefs) { _, v in v.save() }
    }

    @ViewBuilder
    private func adaptiveStepRow(title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        #if os(tvOS)
        HStack {
            Text(title)
            Spacer()
            Button("-") {
                value.wrappedValue = max(range.lowerBound, value.wrappedValue - step)
            }
            Button("+") {
                value.wrappedValue = min(range.upperBound, value.wrappedValue + step)
            }
        }
        #else
        Stepper(title, value: value, in: range, step: step)
        #endif
    }
}

// MARK: - 条件自动配置方案（Auto-Profile）与字幕翻译接口配置

struct AutoProfileAndTranslationSettingsView: View {
    @ObservedObject private var profileStore = PlaybackAutoProfileStore.shared
    @State private var transConfig = SubtitleTranslationConfig.load()
    @State private var apiKeyInput = ""
    @State private var hasStoredKey = false
    @State private var keyStatus: String?

    var body: some View {
        Form {
            Section(uiText("条件自动配置方案 (Auto-Profile)", "Conditional Auto-Profiles")) {
                ForEach($profileStore.rules) { $rule in
                    Toggle(isOn: $rule.enabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.name).font(.subheadline)
                            Text(profileSummary(rule))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text(uiText("启用后，在 MPV 加载影片时会自动按分辨率、HDR 与帧率应用对应画质预设或补帧方案。", "When enabled, matching rules apply enhancement presets or motion interpolation automatically on MPV load."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(uiText("AI 字幕双语翻译接口", "Subtitle Translation API")) {
                Picker(uiText("翻译服务", "Provider"), selection: $transConfig.provider) {
                    ForEach(SubtitleTranslationProvider.allCases) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .onChange(of: transConfig.provider) { _, p in
                    transConfig.endpointURL = p.defaultEndpoint
                    hasStoredKey = SubtitleTranslationConfig.loadAPIKey(for: p) != nil
                    apiKeyInput = ""
                    keyStatus = nil
                }
                TextField(uiText("接口 URL", "Endpoint URL"), text: $transConfig.endpointURL)
                    .adaptiveTextFieldStyle()
                if transConfig.provider == .openAICompatible {
                    TextField(uiText("模型名称（如 gpt-4o-mini / deepseek-chat / qwen2.5）", "Model Name"), text: $transConfig.modelName)
                        .adaptiveTextFieldStyle()
                }
                Picker(uiText("目标语言", "Target Language"), selection: $transConfig.targetLanguage) {
                    Text(uiText("简体中文", "Simplified Chinese")).tag("zh-Hans")
                    Text(uiText("繁体中文", "Traditional Chinese")).tag("zh-Hant")
                    Text("English").tag("en")
                    Text("日本語").tag("ja")
                    Text("한국어").tag("ko")
                }
                Toggle(uiText("保留双语显示（原文 + 译文）", "Keep Bilingual (Original + Translation)"), isOn: $transConfig.keepBilingual)

                HStack(spacing: 8) {
                    SecureField(
                        hasStoredKey ? uiText("已为当前服务保存密钥（输入新密钥可覆盖）", "Key stored for this provider (enter to replace)") : uiText("输入 API 密钥（按服务商隔离存入钥匙串）", "API Key (stored per-provider in Keychain)"),
                        text: $apiKeyInput
                    )
                    .adaptiveTextFieldStyle()
                    Button(uiText("保存", "Save")) {
                        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if SubtitleTranslationConfig.saveAPIKey(trimmed, for: transConfig.provider) {
                            hasStoredKey = true
                            apiKeyInput = ""
                            keyStatus = uiText("API 密钥已安全存入系统钥匙串", "API key saved to Keychain")
                        } else {
                            keyStatus = uiText("保存失败，请检查系统钥匙串权限", "Failed to save API key to Keychain")
                        }
                    }
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if hasStoredKey {
                        Button(uiText("清除", "Clear"), role: .destructive) {
                            _ = SubtitleTranslationConfig.saveAPIKey("", for: transConfig.provider)
                            hasStoredKey = false
                            keyStatus = uiText("已清除当前服务商密钥", "API key cleared")
                        }
                    }
                }
                if let keyStatus {
                    Text(keyStatus).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("自动配置与字幕翻译", "Auto-Profiles & Translation"))
        .onAppear {
            hasStoredKey = SubtitleTranslationConfig.loadAPIKey(for: transConfig.provider) != nil
        }
        .onChange(of: transConfig) { _, v in v.save() }
    }

    private func profileSummary(_ rule: PlaybackAutoProfileRule) -> String {
        var parts: [String] = []
        if let maxH = rule.maxHeight { parts.append("≤\(maxH)p") }
        if let minH = rule.minHeight { parts.append("≥\(minH)p") }
        if let hdr = rule.requireHDR { parts.append(hdr ? "HDR" : "SDR") }
        if let fps = rule.maxFPS { parts.append("≤\(Int(fps))fps") }
        if let enh = rule.enhancementPreset { parts.append(enh.displayName) }
        if rule.enableMotionInterpolation == true { parts.append(uiText("补帧开", "Interpolation On")) }
        return parts.joined(separator: " · ")
    }
}
