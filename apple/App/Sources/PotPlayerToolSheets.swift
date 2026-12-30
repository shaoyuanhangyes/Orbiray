@preconcurrency import AVFoundation
import CorePlayer
import PlatformHUD
import SharedUI
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - 跨端通用卡片容器（兼容 macOS / iOS / tvOS，避免 tvOS unavailable 的 GroupBox）

private struct ToolSectionCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - 字幕浏览器（搜索 / 点击跳台词 / 单句复读 / 双语翻译 / 本地语音转字幕）

struct SubtitleBrowserSheet: View {
    @ObservedObject var controller: PlayerSessionController
    var onClose: () -> Void

    @State private var searchText = ""
    @State private var isTranslating = false
    @State private var translateProgress: String?
    @State private var translationTask: Task<Void, Never>?
    @State private var isGeneratingASR = false
    @State private var asrTask: Task<Void, Never>?
    @State private var asrLocale = Locale.current.identifier
    @State private var statusMessage: String?
    @State private var importingSubtitleFile = false

    private var filteredCues: [SubtitleCue] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return controller.activeSubtitleCues }
        return controller.activeSubtitleCues.filter {
            $0.text.localizedCaseInsensitiveContains(q)
                || ($0.translatedText?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(uiText("字幕浏览器（\(controller.activeSubtitleCues.count) 条）", "Subtitle Browser (\(controller.activeSubtitleCues.count))"), systemImage: "text.alignleft")
                    .font(.headline)
                Spacer()
                #if !os(tvOS)
                Button(uiText("导入字幕…", "Import…")) {
                    importingSubtitleFile = true
                }
                .controlSize(.small)
                #endif
                Button(uiText("完成", "Done"), action: onClose)
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField(uiText("搜索台词关键词…", "Search dialogue…"), text: $searchText)
                    .adaptiveTextFieldStyle()
                Button {
                    _ = controller.seekSubtitle(delta: -1)
                } label: {
                    Label(uiText("上一句", "Prev"), systemImage: "chevron.left")
                }
                .controlSize(.small)
                Button {
                    _ = controller.toggleSentenceRepeat()
                } label: {
                    Label(
                        controller.sentenceRepeatCue != nil ? uiText("停止复读", "Stop Loop") : uiText("单句复读", "Repeat Line"),
                        systemImage: "repeat.1"
                    )
                }
                .controlSize(.small)
                .tint(controller.sentenceRepeatCue != nil ? Color.accentColor : nil)
                Button {
                    _ = controller.seekSubtitle(delta: 1)
                } label: {
                    Label(uiText("下一句", "Next"), systemImage: "chevron.right")
                }
                .controlSize(.small)
            }

            // 翻译与本地 AI 语音转字幕工具条
            HStack(spacing: 10) {
                Button {
                    startTranslation()
                } label: {
                    if isTranslating {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(uiText("AI 双语翻译字幕", "Translate Bilingual"), systemImage: "character.book.closed")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(controller.activeSubtitleCues.isEmpty || isTranslating)

                if LocalSpeechSubtitleGenerator.isAppleSpeechSupported {
                    Button {
                        startSpeechRecognition()
                    } label: {
                        if isGeneratingASR {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(uiText("本地语音转字幕", "Speech to Subtitle"), systemImage: "waveform.badge.mic")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.currentMediaURL?.isFileURL != true || isGeneratingASR)
                }

                Spacer()
                if let translateProgress {
                    Text(translateProgress)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if filteredCues.isEmpty {
                ContentUnavailableView(
                    uiText("暂无已解析台词", "No Subtitle Cues Loaded"),
                    systemImage: "captions.bubble",
                    description: Text(uiText("加载外挂 .srt / .vtt / .ass 字幕，或点击“本地语音转字幕”直接从视频语音生成。", "Load an external .srt/.vtt/.ass file or generate subtitles from speech."))
                )
                .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                let currentCue = controller.currentSubtitleCue()
                List(filteredCues) { cue in
                    let isActive = currentCue?.id == cue.id
                    let isLooping = controller.sentenceRepeatCue?.id == cue.id
                    HStack(alignment: .top, spacing: 10) {
                        Button {
                            controller.seek(to: cue.startTime, exact: true)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Text(PlaybackTimeFormatter.format(cue.startTime))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                    .frame(width: 56, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cue.text)
                                        .font(.subheadline.weight(isActive ? .semibold : .regular))
                                        .foregroundStyle(isActive ? Color.accentColor : .primary)
                                    if let trans = cue.translatedText, !trans.isEmpty {
                                        Text(trans)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .contentShape(Rectangle())
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif

                        Button {
                            controller.repeatSubtitleCue(isLooping ? nil : cue)
                        } label: {
                            Image(systemName: isLooping ? "repeat.1.circle.fill" : "repeat.1")
                                .foregroundStyle(isLooping ? Color.accentColor : .secondary)
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
                    }
                }
                #if !os(tvOS)
                .listStyle(.inset)
                #endif
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 640, height: 500)
        #endif
        .onDisappear {
            translationTask?.cancel()
            translationTask = nil
            asrTask?.cancel()
            asrTask = nil
        }
        #if !os(tvOS)
        .fileImporter(isPresented: $importingSubtitleFile, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try controller.importSubtitle(url)
                    statusMessage = uiText("已导入并解析 \(controller.activeSubtitleCues.count) 条台词", "Loaded \(controller.activeSubtitleCues.count) cues")
                } catch {
                    statusMessage = uiText("字幕导入失败：\(error.localizedDescription)", "Subtitle import failed: \(error.localizedDescription)")
                }
            case .failure(let error):
                statusMessage = uiText("选择文件失败：\(error.localizedDescription)", "File selection failed: \(error.localizedDescription)")
            }
        }
        #endif
    }

    private func startTranslation() {
        let cues = controller.activeSubtitleCues
        let capturedMediaURL = controller.currentMediaURL
        guard !cues.isEmpty, let capturedMediaURL else { return }
        translationTask?.cancel()
        let config = SubtitleTranslationConfig.load()
        let key = SubtitleTranslationConfig.loadAPIKey(for: config.provider)
        isTranslating = true
        statusMessage = uiText("正在调用 \(config.provider.displayName) 翻译字幕…", "Translating subtitles…")
        translationTask = Task {
            do {
                let translated = try await SubtitleTranslationService.translateCues(
                    cues,
                    config: config,
                    apiKey: key,
                    onProgress: { done, total in
                        Task { @MainActor in
                            translateProgress = "\(done)/\(total)"
                        }
                    }
                )
                try Task.checkCancellation()
                let srtURL = try SubtitleTranslationService.writeTranslatedSRT(translated, keepBilingual: config.keepBilingual)
                await MainActor.run {
                    isTranslating = false
                    translateProgress = nil
                    guard controller.currentMediaURL == capturedMediaURL else {
                        try? FileManager.default.removeItem(at: srtURL)
                        return
                    }
                    controller.setSubtitleBrowserCues(translated)
                    controller.loadExternalSubtitle(url: srtURL, preserveExistingBrowserCues: true)
                    statusMessage = uiText("翻译完成并已加载双语字幕", "Translation complete & loaded")
                }
            } catch is CancellationError {
                await MainActor.run {
                    isTranslating = false
                    translateProgress = nil
                }
            } catch {
                await MainActor.run {
                    isTranslating = false
                    translateProgress = nil
                    statusMessage = uiText("翻译失败：\(error.localizedDescription)（请在设置 → 字幕翻译中检查接口与密钥）", "Translation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func startSpeechRecognition() {
        guard let url = controller.currentMediaURL else { return }
        asrTask?.cancel()
        isGeneratingASR = true
        statusMessage = uiText("正在离线识别视频语音并生成时间轴字幕…", "Transcribing speech on-device…")
        asrTask = Task {
            do {
                let result = try await LocalSpeechSubtitleGenerator.generateSubtitles(for: url, localeIdentifier: asrLocale)
                try Task.checkCancellation()
                await MainActor.run {
                    isGeneratingASR = false
                    guard controller.currentMediaURL == url else {
                        try? FileManager.default.removeItem(at: result.srtURL)
                        return
                    }
                    controller.setSubtitleBrowserCues(result.cues)
                    controller.loadExternalSubtitle(url: result.srtURL, preserveExistingBrowserCues: true)
                    statusMessage = uiText("已生成 \(result.cues.count) 条字幕并自动挂载", "Generated \(result.cues.count) subtitle cues")
                }
            } catch is CancellationError {
                await MainActor.run {
                    isGeneratingASR = false
                }
            } catch {
                await MainActor.run {
                    isGeneratingASR = false
                    statusMessage = uiText("语音转字幕失败：\(error.localizedDescription)", "Speech transcription failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - 高阶采集、故事板拼图、片段裁剪与 GIF 导出弹窗

struct CaptureAndExportSheet: View {
    @ObservedObject var controller: PlayerSessionController
    var mediaTitle: String
    var onClose: () -> Void

    @State private var continuousInterval: Double = 2.0
    @State private var storyboardLayout: StoryboardGridLayout = .grid4x4
    @State private var clipStart: Double = 0
    @State private var clipEnd: Double = 10
    @State private var gifFPS: Int = 10
    @State private var gifWidth: Int = 480
    @State private var isWorking = false
    @State private var activeExportTask: Task<Void, Never>?
    @State private var statusMessage: String?

    private func defaultClipEnd(from start: Double, preferredSpan: Double) -> Double {
        let dur = controller.duration
        if dur.isFinite && dur > 0.5 {
            return min(dur, max(start + 0.5, start + preferredSpan))
        }
        return start + preferredSpan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(uiText("高阶采集与片段导出", "Capture, Storyboard & Export"), systemImage: "scissors")
                    .font(.headline)
                Spacer()
                Button(uiText("完成", "Done"), action: onClose)
                    .controlSize(.small)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // 1. 连续定时截屏
                    ToolSectionCard(title: uiText("连续定时截屏（无损 PNG）", "Continuous Interval Screenshot")) {
                        HStack(spacing: 10) {
                            Picker(uiText("间隔", "Interval"), selection: $continuousInterval) {
                                Text("0.5s").tag(0.5)
                                Text("1s").tag(1.0)
                                Text("2s").tag(2.0)
                                Text("5s").tag(5.0)
                                Text("10s").tag(10.0)
                            }
                            .frame(maxWidth: 150)
                            Spacer()
                            if controller.isContinuousScreenshotActive {
                                Text(uiText("已拍 \(controller.continuousScreenshotCount) 张", "\(controller.continuousScreenshotCount) captured"))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Color.accentColor)
                                Button(uiText("停止连拍", "Stop"), role: .destructive) {
                                    controller.stopContinuousScreenshot()
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button(uiText("开始连拍", "Start Burst")) {
                                    controller.startContinuousScreenshot(intervalSeconds: continuousInterval)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }

                    // 2. 故事板缩略图拼图
                    ToolSectionCard(title: uiText("故事板缩略图拼图 (Contact Sheet)", "Storyboard Contact Sheet")) {
                        HStack(spacing: 10) {
                            Picker(uiText("网格", "Grid"), selection: $storyboardLayout) {
                                ForEach(StoryboardGridLayout.allCases) { layout in
                                    Text(layout.displayName).tag(layout)
                                }
                            }
                            .frame(maxWidth: 180)
                            Spacer()
                            Button(uiText("生成拼图 PNG", "Generate Storyboard")) {
                                runStoryboard()
                            }
                            .buttonStyle(.bordered)
                            .disabled(isWorking || controller.currentMediaURL?.isFileURL != true)
                        }
                    }

                    // 3. 片段无损裁剪 / 音频提取 / 动态 GIF
                    ToolSectionCard(title: uiText("片段裁剪、音频提取与动态 GIF", "Clip Trim, Audio Extract & GIF")) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Text(uiText("起点 \(PlaybackTimeFormatter.format(clipStart))", "Start \(PlaybackTimeFormatter.format(clipStart))"))
                                    .font(.caption.monospacedDigit())
                                Button(uiText("设为当前", "Set Current")) {
                                    clipStart = max(0, controller.currentTime)
                                    if clipEnd <= clipStart + 0.5 {
                                        clipEnd = defaultClipEnd(from: clipStart, preferredSpan: 8)
                                    }
                                }
                                .controlSize(.mini)
                                Spacer()
                                Text(uiText("终点 \(PlaybackTimeFormatter.format(clipEnd))", "End \(PlaybackTimeFormatter.format(clipEnd))"))
                                    .font(.caption.monospacedDigit())
                                Button(uiText("设为当前", "Set Current")) {
                                    let dur = controller.duration
                                    let clamped = (dur.isFinite && dur > 0) ? min(dur, controller.currentTime) : controller.currentTime
                                    clipEnd = max(clipStart + 0.5, clamped)
                                }
                                .controlSize(.mini)
                                if let a = controller.abLoopA, let b = controller.abLoopB, b > a {
                                    Button(uiText("取 A-B 段", "Use A-B")) {
                                        clipStart = a
                                        clipEnd = b
                                    }
                                    .controlSize(.mini)
                                }
                            }

                            HStack(spacing: 10) {
                                Picker("GIF FPS", selection: $gifFPS) {
                                    Text("8 fps").tag(8)
                                    Text("10 fps").tag(10)
                                    Text("12 fps").tag(12)
                                    Text("15 fps").tag(15)
                                }
                                .frame(maxWidth: 140)
                                Picker(uiText("宽度", "Width"), selection: $gifWidth) {
                                    Text("360px").tag(360)
                                    Text("480px").tag(480)
                                    Text("640px").tag(640)
                                }
                                .frame(maxWidth: 140)
                            }

                            HStack(spacing: 10) {
                                Button(uiText("裁剪视频 MP4", "Trim MP4")) {
                                    runClipExport(audioOnly: false)
                                }
                                .buttonStyle(.bordered)
                                .disabled(isWorking || controller.currentMediaURL?.isFileURL != true)

                                Button(uiText("提取音频 M4A", "Extract M4A")) {
                                    runClipExport(audioOnly: true)
                                }
                                .buttonStyle(.bordered)
                                .disabled(isWorking || controller.currentMediaURL?.isFileURL != true)

                                Button(uiText("导出动态 GIF", "Export GIF")) {
                                    runGIFExport()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(isWorking || controller.currentMediaURL?.isFileURL != true)
                            }
                        }
                    }

                    if isWorking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(uiText("正在处理导出任务…", "Exporting…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(uiText("取消", "Cancel"), role: .destructive) {
                                activeExportTask?.cancel()
                                activeExportTask = nil
                                isWorking = false
                                statusMessage = uiText("已取消导出", "Export cancelled")
                            }
                            .controlSize(.mini)
                        }
                    }
                    if let statusMessage {
                        #if !os(tvOS)
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        #else
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        #endif
                    }
                }
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 560, height: 470)
        #endif
        .onAppear {
            if let a = controller.abLoopA, let b = controller.abLoopB, b > a {
                clipStart = a
                clipEnd = b
            } else {
                clipStart = max(0, controller.currentTime)
                clipEnd = defaultClipEnd(from: clipStart, preferredSpan: 6)
            }
        }
        .onDisappear {
            activeExportTask?.cancel()
            activeExportTask = nil
        }
    }

    private func runStoryboard() {
        guard let url = controller.currentMediaURL else { return }
        activeExportTask?.cancel()
        let outDir = ScreenshotPreferences.load().resolvedDirectoryURL()
        isWorking = true
        statusMessage = uiText("正在抽取 \(storyboardLayout.totalFrames) 帧生成故事板拼图…", "Generating storyboard…")
        activeExportTask = Task {
            do {
                let saved = try await StoryboardGenerator.generate(
                    from: url,
                    title: mediaTitle,
                    duration: controller.duration,
                    options: StoryboardOptions(layout: storyboardLayout),
                    outputDirectory: outDir,
                    thumbnailGenerator: controller.thumbnailGenerator
                )
                await MainActor.run {
                    isWorking = false
                    statusMessage = uiText("故事板已保存：\(saved.path)", "Storyboard saved: \(saved.path)")
                }
            } catch is CancellationError {
                await MainActor.run { isWorking = false }
            } catch {
                await MainActor.run {
                    isWorking = false
                    statusMessage = uiText("生成失败：\(error.localizedDescription)", "Failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func runClipExport(audioOnly: Bool) {
        guard let url = controller.currentMediaURL else { return }
        activeExportTask?.cancel()
        let outDir = ScreenshotPreferences.load().resolvedDirectoryURL()
        isWorking = true
        statusMessage = audioOnly ? uiText("正在提取音频…", "Extracting audio…") : uiText("正在裁剪视频片段…", "Trimming clip…")
        activeExportTask = Task {
            do {
                let saved = try await MediaClipExporter.exportClip(
                    from: url,
                    startTime: clipStart,
                    endTime: clipEnd,
                    audioOnly: audioOnly,
                    outputDirectory: outDir
                )
                await MainActor.run {
                    isWorking = false
                    statusMessage = uiText("已导出：\(saved.path)", "Exported: \(saved.path)")
                }
            } catch is CancellationError {
                await MainActor.run { isWorking = false }
            } catch {
                await MainActor.run {
                    isWorking = false
                    statusMessage = uiText("导出失败：\(error.localizedDescription)", "Export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func runGIFExport() {
        guard let url = controller.currentMediaURL else { return }
        activeExportTask?.cancel()
        let outDir = ScreenshotPreferences.load().resolvedDirectoryURL()
        isWorking = true
        statusMessage = uiText("正在生成动态 GIF…", "Generating GIF…")
        activeExportTask = Task {
            do {
                let saved = try await MediaClipExporter.exportAnimatedGIF(
                    from: url,
                    startTime: clipStart,
                    endTime: clipEnd,
                    fps: gifFPS,
                    maxWidth: gifWidth,
                    outputDirectory: outDir,
                    thumbnailGenerator: controller.thumbnailGenerator
                )
                await MainActor.run {
                    isWorking = false
                    statusMessage = uiText("动态 GIF 已保存：\(saved.path)", "GIF saved: \(saved.path)")
                }
            } catch is CancellationError {
                await MainActor.run { isWorking = false }
            } catch {
                await MainActor.run {
                    isWorking = false
                    statusMessage = uiText("GIF 导出失败：\(error.localizedDescription)", "GIF failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - 全片场景缩略图网格浏览器（支持本地 MKV/MP4 及远程 Emby/Jellyfin Trickplay / Plex BIF）

struct SceneBrowserSheet: View {
    @ObservedObject var controller: PlayerSessionController
    var onClose: () -> Void

    @State private var items: [SceneThumbnailItem] = []
    @State private var finishedTileIDs: Set<Int> = []
    @State private var isLoading = false

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 10)]

    private var allFailedAfterLoad: Bool {
        !isLoading && (items.isEmpty || items.allSatisfy { $0.image == nil })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(uiText("场景缩略图浏览", "Scene Browser"), systemImage: "square.grid.3x3")
                    .font(.headline)
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button(uiText("完成", "Done"), action: onClose)
                    .controlSize(.small)
            }

            if allFailedAfterLoad {
                ContentUnavailableView(
                    uiText("暂未加载到场景缩略图", "No Scene Thumbnails"),
                    systemImage: "photo.on.rectangle.angled",
                    description: Text(uiText("本地文件与支持 Trickplay / BIF 的媒体服务器将自动展示全片关键场景。", "Local videos and media servers with Trickplay/BIF display full-timeline scene tiles."))
                )
                .frame(maxWidth: .infinity, minHeight: 240)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(items) { tile in
                            Button {
                                controller.seek(to: tile.timestamp, exact: true)
                                onClose()
                            } label: {
                                VStack(spacing: 4) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(.black.opacity(0.4))
                                        if let cg = tile.image {
                                            Image(decorative: cg, scale: 1)
                                                .resizable()
                                                .scaledToFill()
                                        } else if finishedTileIDs.contains(tile.id) || !isLoading {
                                            Image(systemName: "film")
                                                .font(.title3)
                                                .foregroundStyle(.secondary)
                                        } else {
                                            ProgressView().controlSize(.mini)
                                        }
                                    }
                                    .frame(height: 92)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    Text(PlaybackTimeFormatter.format(tile.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 680, height: 500)
        #endif
        .task {
            await loadScenes()
        }
    }

    private func loadScenes() async {
        guard let url = controller.currentMediaURL, controller.duration > 1 else { return }
        isLoading = true
        finishedTileIDs = []
        let count = 16
        let step = controller.duration / Double(count + 1)
        items = (1...count).map { idx in
            SceneThumbnailItem(id: idx, timestamp: step * Double(idx), image: nil)
        }
        for idx in 0..<items.count {
            if Task.isCancelled { break }
            let ts = items[idx].timestamp
            let tileID = items[idx].id
            let cg = await controller.thumbnailGenerator.exactThumbnail(for: url, at: ts, maxSize: CGSize(width: 240, height: 135))
            items[idx] = SceneThumbnailItem(id: tileID, timestamp: ts, image: cg)
            finishedTileIDs.insert(tileID)
        }
        isLoading = false
    }
}

// MARK: - 摄像头 / 外接采集卡实时画面预览（macOS / iOS）

struct CaptureDeviceLiveSheet: View {
    var onClose: () -> Void
    #if os(macOS) || os(iOS)
    @StateObject private var captureModel = LiveCaptureSessionModel()
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(uiText("外接采集设备 / 摄像头输入", "Capture Device / Camera"), systemImage: "video.badge.waveform")
                    .font(.headline)
                Spacer()
                Button(uiText("关闭", "Close"), action: onClose)
                    .controlSize(.small)
            }
            #if os(macOS) || os(iOS)
            if captureModel.permissionDenied {
                ContentUnavailableView(
                    uiText("未获得相机访问权限", "Camera Permission Denied"),
                    systemImage: "lock.shield",
                    description: Text(uiText("请在系统设置 → 隐私与安全性 → 相机中授予 Orbiray 权限后再试。", "Grant Camera permission to Orbiray in System Settings → Privacy & Security → Camera."))
                )
                .frame(maxWidth: .infinity, minHeight: 260)
            } else if captureModel.devices.isEmpty {
                ContentUnavailableView(
                    uiText("未检测到摄像头或 UVC 采集设备", "No Capture Device Found"),
                    systemImage: "video.slash",
                    description: Text(uiText("请连接摄像头或 USB HDMI 采集卡，并在系统设置中授予相机权限。", "Connect a camera or USB capture card and grant Camera permission."))
                )
                .frame(maxWidth: .infinity, minHeight: 260)
            } else {
                Picker(uiText("输入设备", "Input Device"), selection: $captureModel.selectedDeviceID) {
                    ForEach(captureModel.devices, id: \.uniqueID) { dev in
                        Text(dev.localizedName).tag(dev.uniqueID)
                    }
                }
                CapturePreviewHostView(session: captureModel.session)
                    .frame(minHeight: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if let err = captureModel.errorMessage {
                Text(err).font(.caption).foregroundStyle(.orange)
            }
            #else
            ContentUnavailableView(
                uiText("tvOS 不支持摄像头/采集卡输入", "Capture Devices Unavailable on tvOS"),
                systemImage: "video.slash"
            )
            #endif
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 640, height: 480)
        #endif
        #if os(macOS) || os(iOS)
        .onAppear { captureModel.start() }
        .onDisappear { captureModel.stop() }
        .onChange(of: captureModel.selectedDeviceID) { oldID, newID in
            guard !oldID.isEmpty, oldID != newID else { return }
            captureModel.selectDevice(id: newID)
        }
        #endif
    }
}

#if os(macOS) || os(iOS)
/// 串行管理 AVCaptureSession 的全生命周期（授权检查 -> 输入切换 -> 启动/停止全部串行化在 sessionQueue，彻底消除竞态与硬件泄漏）。
@MainActor
private final class LiveCaptureSessionModel: ObservableObject {
    let session = AVCaptureSession()
    @Published var devices: [AVCaptureDevice] = []
    @Published var selectedDeviceID: String = ""
    @Published var errorMessage: String?
    @Published var permissionDenied: Bool = false

    private let sessionQueue = DispatchQueue(label: "com.orbiray.capture-session.serial")
    private var isActive = false
    private var startTask: Task<Void, Never>?

    func start() {
        isActive = true
        permissionDenied = false
        errorMessage = nil
        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let authorized = await self.ensureCameraAuthorization()
            guard !Task.isCancelled, self.isActive else { return }
            guard authorized else {
                self.permissionDenied = true
                return
            }
            let found = self.discoverDevices()
            self.devices = found
            guard let first = found.first else { return }
            self.selectedDeviceID = first.uniqueID
            self.configureAndStartOnQueue(device: first)
        }
    }

    func selectDevice(id: String) {
        guard isActive, let dev = devices.first(where: { $0.uniqueID == id }) else { return }
        configureAndStartOnQueue(device: dev)
    }

    func stop() {
        isActive = false
        startTask?.cancel()
        startTask = nil
        let activeSession = session
        sessionQueue.async {
            if activeSession.isRunning {
                activeSession.stopRunning()
            }
            activeSession.beginConfiguration()
            for existing in activeSession.inputs {
                activeSession.removeInput(existing)
            }
            activeSession.commitConfiguration()
        }
    }

    private func ensureCameraAuthorization() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    cont.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    private func discoverDevices() -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType]
        #if os(macOS)
        if #available(macOS 14.0, *) {
            types = [.builtInWideAngleCamera, .external]
        } else {
            types = [.builtInWideAngleCamera]
        }
        #else
        if #available(iOS 17.0, *) {
            types = [.builtInWideAngleCamera, .external]
        } else {
            types = [.builtInWideAngleCamera]
        }
        #endif
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    private func configureAndStartOnQueue(device: AVCaptureDevice) {
        let activeSession = session
        sessionQueue.async { [weak self] in
            do {
                let input = try AVCaptureDeviceInput(device: device)
                activeSession.beginConfiguration()
                for existing in activeSession.inputs {
                    activeSession.removeInput(existing)
                }
                if activeSession.canAddInput(input) {
                    activeSession.addInput(input)
                }
                activeSession.commitConfiguration()
                if !activeSession.isRunning {
                    activeSession.startRunning()
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.isActive {
                        self.stop()
                    } else {
                        self.errorMessage = nil
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }
}

#if os(macOS)
private struct CapturePreviewHostView: NSViewRepresentable {
    let session: AVCaptureSession

    final class PreviewNSView: NSView {
        let previewLayer: AVCaptureVideoPreviewLayer
        init(session: AVCaptureSession) {
            self.previewLayer = AVCaptureVideoPreviewLayer(session: session)
            self.previewLayer.videoGravity = .resizeAspect
            super.init(frame: .zero)
            // AppKit layer-hosting view 规范：先赋值 layer，再置 wantsLayer = true，并在 layout() 同步尺寸。
            self.layer = previewLayer
            self.wantsLayer = true
            self.previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            previewLayer.frame = bounds
        }
    }

    func makeNSView(context: Context) -> PreviewNSView {
        PreviewNSView(session: session)
    }

    func updateNSView(_ nsView: PreviewNSView, context: Context) {
        nsView.previewLayer.session = session
    }
}
#else
private struct CapturePreviewHostView: UIViewRepresentable {
    let session: AVCaptureSession
    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        return v
    }
    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.session = session
    }
}
#endif
#endif
