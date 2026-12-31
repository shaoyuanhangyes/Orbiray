import SharedUI
import VFSKit
import CorePlayer
import PlatformHUD
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
import AVFoundation

private extension Notification.Name {
    static let videoStarted = Notification.Name("Orbiray.videoStarted")
    static let bossKeyTriggered = Notification.Name("Orbiray.bossKeyTriggered")
}

struct PlaybackActions {
    var standalone = false
    var retry: () -> Void
    var open: (URL) -> Void
    var move: (Int) -> Void
    var hasPrevious: Bool = false
    var hasNext: Bool = false
    var autoPlayNext: Bool = false
    var nextTitle: String? = nil
    var openPlaylist: (() -> Void)? = nil
    var advanceForLoopMode: ((PlaybackLoopMode) -> Bool)? = nil
}

private enum ActionsKey: EnvironmentKey {
    static let defaultValue: PlaybackActions? = nil
}

extension EnvironmentValues {
    var playbackActions: PlaybackActions? {
        get { self[ActionsKey.self] }
        set { self[ActionsKey.self] = newValue }
    }
}

struct PlaybackFailure: View {
    let message: String
    let standalone: Bool
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.yellow)
            Text(uiText("播放失败")).font(.title2.bold())
            ScrollView { Text(message).textSelection(.enabled).multilineTextAlignment(.center) }
                .frame(maxHeight: 88)
            HStack {
                Button(standalone ? uiText("关闭窗口") : uiText("返回媒体库"), action: close).keyboardShortcut(.cancelAction)
                Button(uiText("重新尝试"), action: retry).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .padding().colorScheme(.dark)
    }
}

private struct PlaybackControlsPanel: View {
    @ObservedObject var controller: PlayerSessionController
    let driver: DynamicLibMPVDriver
    let tracks: [MediaTrack]
    let section: Int
    @ObservedObject private var advConfig = MPVAdvancedConfigStore.shared
    @State private var rejected = false
    @State private var match = false
    @State private var status = ""
    @State private var newFilterName = ""
    @State private var newFilterExpr = ""
    @State private var customEQPresets: [CustomAudioEQPreset] = CustomAudioEQPreset.loadAll()
    @State private var newEQPresetName = ""
    @State private var customCropDraft = ""

    private var settings: PlaybackTuning { controller.tuning }

    private func value<T>(_ key: WritableKeyPath<PlaybackTuning, T>) -> Binding<T> {
        Binding(get: { controller.tuning[keyPath: key] }, set: { newValue in
            var next = controller.tuning
            next[keyPath: key] = newValue
            rejected = !controller.applyTuning(next, persist: true)
        })
    }

    private func sessionValue<T>(_ key: WritableKeyPath<PlaybackTuning, T>) -> Binding<T> {
        Binding(get: { controller.tuning[keyPath: key] }, set: { newValue in
            var next = controller.tuning
            next[keyPath: key] = newValue
            rejected = !controller.applyTuning(next, persist: false)
        })
    }

    private func applyCustomCropDraft() {
        let trimmed = customCropDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard VideoCropPreset.isValidCustomCrop(trimmed) else {
            rejected = true
            return
        }
        var next = controller.tuning
        next.videoCrop = .custom
        next.customCrop = trimmed
        rejected = !controller.applyTuning(next, persist: false)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if section == 1 {
                    videoControlsSection
                } else if section == 2 {
                    audioControlsSection
                } else {
                    subtitleControlsSection
                }
                if rejected { Text(uiText("当前内核未接受该设置")).foregroundStyle(.orange) }
                Divider()
                Button(uiText("恢复全部画面、音效与字幕默认值")) {
                    rejected = !controller.applyTuning(PlaybackTuning(), persist: true)
                    controller.setVideoAspectMode(.fit)
                    match = false
                }
            }
            .padding(.trailing, 4)
        }
        .frame(maxHeight: 460)
        .onAppear {
            match = driver.matchingRefresh
            status = driver.refreshStatus
        }
    }

    @ViewBuilder
    private var videoControlsSection: some View {
                Picker(uiText("画面比例", "Aspect Ratio"), selection: Binding(
                    get: { controller.videoAspectMode },
                    set: { controller.setVideoAspectMode($0) }
                )) {
                    ForEach(VideoAspectMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                HStack(spacing: 8) {
                    Text(uiText("几何变换", "Geometry")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { _ = controller.rotateVideoClockwise() } label: {
                        Label("\(settings.videoRotation)°", systemImage: "rotate.right")
                    }.controlSize(.small)
                    Button { _ = controller.toggleFlipHorizontal() } label: {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }.controlSize(.small).tint(settings.flipHorizontal ? .accentColor : nil)
                    Button { _ = controller.toggleFlipVertical() } label: {
                        Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                    }.controlSize(.small).tint(settings.flipVertical ? .accentColor : nil)
                    Button(uiText("重置", "Reset")) { controller.resetVideoGeometry() }.controlSize(.small)
                }
                Picker(uiText("画面裁剪", "Crop"), selection: sessionValue(\.videoCrop)) {
                    ForEach(VideoCropPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                if settings.videoCrop == .custom {
                    HStack(spacing: 6) {
                        TextField(uiText("如 1920x800+0+140 或 2.35:1", "e.g. 1920x800+0+140 or 2.35:1"), text: $customCropDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                applyCustomCropDraft()
                            }
                        Button(uiText("应用", "Apply")) {
                            applyCustomCropDraft()
                        }
                        .controlSize(.small)
                        .disabled(!VideoCropPreset.isValidCustomCrop(customCropDraft))
                    }
                    .onAppear {
                        if customCropDraft.isEmpty && !settings.customCrop.isEmpty {
                            customCropDraft = settings.customCrop
                        }
                    }
                    .onChange(of: settings.customCrop) { _, latest in
                        if customCropDraft != latest {
                            customCropDraft = latest
                        }
                    }
                }
                LabeledContent(uiText("缩放", "Zoom")) {
                    Slider(value: sessionValue(\.videoZoom), in: -1.0...2.0, step: 0.05)
                    Text("\(Int((pow(2.0, settings.videoZoom) * 100).rounded()))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                Divider()
                HStack {
                    Text(uiText("色彩均衡器", "Color Equalizer")).font(.headline)
                    Spacer()
                    Button(uiText("重置色彩", "Reset")) { controller.resetVideoColorEQ() }.controlSize(.small)
                }
                colorSlider(uiText("亮度", "Brightness"), \.brightness)
                colorSlider(uiText("对比度", "Contrast"), \.contrast)
                colorSlider(uiText("饱和度", "Saturation"), \.saturation)
                colorSlider(uiText("伽马", "Gamma"), \.gamma)
                colorSlider(uiText("色调", "Hue"), \.hue)
                Divider()
                Picker(uiText("HDR 映射"), selection: value(\.mapping)) {
                    Text(uiText("自动")).tag("auto")
                    ForEach(["bt.2390", "bt.2446a", "reinhard", "mobius", "hable", "clip"], id: \.self) { Text($0) }
                }
                Picker(uiText("目标峰值"), selection: value(\.peak)) {
                    Text(uiText("自动")).tag(0)
                    ForEach([100, 203, 300, 400, 600, 800, 1000, 1600, 2000, 4000], id: \.self) { Text("\($0) nit") }
                }
                Picker(uiText("放大算法"), selection: value(\.scaler)) {
                    Text("Lanczos").tag("lanczos")
                    Text("EWA Lanczos Sharp").tag("ewa_lanczossharp")
                    Text("Spline36").tag("spline36")
                    Text(uiText("双线性")).tag("bilinear")
                }
                Picker(uiText("反交错", "Deinterlace"), selection: value(\.deinterlace)) {
                    Text(uiText("自动", "Auto")).tag("auto")
                    Text(uiText("开启", "On")).tag("yes")
                    Text(uiText("关闭", "Off")).tag("no")
                }
                LabeledContent(uiText("锐化")) {
                    Slider(value: value(\.sharpen), in: 0...1, step: 0.1)
                    Text(settings.sharpen, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
                Toggle(uiText("时域降噪"), isOn: value(\.denoise))
                Toggle(uiText("消除色带"), isOn: value(\.deband))
                Divider()
                Toggle(uiText("自动匹配显示器刷新率"), isOn: $match)
                    .onChange(of: match) { _, enabled in
                        guard driver.matchingRefresh != enabled else { return }
                        driver.matchRefresh(enabled)
                        status = driver.refreshStatus
                    }
                Text(status.isEmpty ? uiText("仅切换相同分辨率的模式，停止播放时恢复。") : status)
                    .foregroundStyle(.secondary).font(.caption)
                Divider()
                customFilterSection(isAudio: false)
                if !advConfig.shaders.isEmpty {
                    Divider()
                    HStack {
                        Text(uiText("GLSL 着色器", "GLSL Shaders")).font(.headline)
                        Spacer()
                        Button(uiText("应用", "Apply")) {
                            rejected = !controller.applyGLSLShaders()
                        }.controlSize(.small)
                    }
                    ForEach(advConfig.shaders) { shader in
                        Toggle(shader.name, isOn: Binding(
                            get: { shader.enabled },
                            set: { _ in
                                advConfig.toggleShader(id: shader.id)
                                _ = controller.applyGLSLShaders()
                            }
                        ))
                        .font(.caption)
                    }
                }
    }

    @ViewBuilder
    private var audioControlsSection: some View {
        audioCoreToggles
        Divider()
        audioEqualizerControls
        Text(uiText("音效仅用于 PCM，启用音效前请关闭直通。"))
            .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
        Divider()
        customFilterSection(isAudio: true)
    }

    @ViewBuilder
    private var audioCoreToggles: some View {
        Picker(uiText("音量增强", "Volume Boost"), selection: value(\.audioBoostPercent)) {
            ForEach([100, 150, 200, 300], id: \.self) { pct in
                Text("\(pct)%").tag(pct)
            }
        }
        Toggle(uiText("动态音量标准化"), isOn: value(\.normalize))
        Toggle(uiText("夜间模式（动态范围压缩）", "Night Mode (DRC)"), isOn: value(\.compression))
        Toggle(uiText("对白人声增强", "Dialogue Enhancement"), isOn: Binding(
            get: { settings.dialogueEnhancement },
            set: { rejected = !controller.setDialogueEnhancement($0) }
        ))
        Picker(uiText("音频直通（含 TrueHD / DTS-HD）", "Audio Passthrough"), selection: value(\.passthroughCodec)) {
            ForEach(AudioPassthroughCodec.allCases) { codec in
                Text(codec.displayName).tag(codec)
            }
        }
        Toggle(uiText("CoreAudio 独占模式", "CoreAudio Exclusive Mode"), isOn: Binding(
            get: { settings.exclusiveAudioOutput },
            set: { rejected = !controller.setExclusiveAudioOutput($0) }
        ))
        HStack {
            Text(uiText("蓝牙延迟补偿", "Bluetooth Sync")).font(.caption)
            Spacer()
            Button("-0.05") { controller.setBluetoothAudioDelayOffset(AudioRouteLatencyManager.shared.bluetoothDelayOffset - 0.05) }
                .controlSize(.mini)
            Text(String(format: "%+.2fs", AudioRouteLatencyManager.shared.bluetoothDelayOffset))
                .font(.caption2.monospacedDigit())
                .frame(width: 48, alignment: .center)
            Button("+0.05") { controller.setBluetoothAudioDelayOffset(AudioRouteLatencyManager.shared.bluetoothDelayOffset + 0.05) }
                .controlSize(.mini)
        }
    }

    @ViewBuilder
    private var audioEqualizerControls: some View {
        HStack {
            Text(uiText("10 段图形均衡器", "10-Band Equalizer")).font(.headline)
            Spacer()
            Menu(uiText("预设", "Presets")) {
                ForEach(AudioEQPreset.allCases) { preset in
                    Button(preset.displayName) {
                        rejected = !controller.applyAudioEQPreset(preset)
                    }
                }
                if !customEQPresets.isEmpty {
                    Divider()
                    ForEach(customEQPresets) { custom in
                        Button(custom.name) {
                            var next = controller.tuning
                            next.eqBands = custom.bands
                            rejected = !controller.applyTuning(next, persist: true)
                        }
                    }
                }
            }
            .controlSize(.small)
        }
        ForEach(0..<10, id: \.self) { idx in
            HStack(spacing: 8) {
                Text("\(PlaybackTuning.eqFrequencyLabels[idx])Hz")
                    .font(.caption2.monospacedDigit())
                    .frame(width: 42, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(settings.eqBands.indices.contains(idx) ? settings.eqBands[idx] : 0) },
                        set: { val in
                            var next = controller.tuning
                            next.eqBands = PlaybackTuning.normalizedEQBands(next.eqBands)
                            next.eqBands[idx] = Int(val.rounded())
                            rejected = !controller.applyTuning(next, persist: true)
                        }
                    ),
                    in: -12...12,
                    step: 1
                )
                .controlSize(.mini)
                let gain = settings.eqBands.indices.contains(idx) ? settings.eqBands[idx] : 0
                Text(String(format: "%+d dB", gain))
                    .font(.caption2.monospacedDigit())
                    .frame(width: 44, alignment: .trailing)
            }
        }
        HStack(spacing: 6) {
            TextField(uiText("保存当前 EQ 预设名…", "Save EQ preset name…"), text: $newEQPresetName)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            Button(uiText("保存", "Save")) {
                let name = newEQPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                customEQPresets.append(CustomAudioEQPreset(name: name, bands: settings.eqBands))
                CustomAudioEQPreset.saveAll(customEQPresets)
                newEQPresetName = ""
            }
            .controlSize(.small)
            .disabled(newEQPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder
    private var subtitleControlsSection: some View {
                Picker(uiText("第二字幕 · 顶部"), selection: value(\.secondary)) {
                    Text(uiText("关闭")).tag(-1)
                    ForEach(tracks.filter { !$0.isSelected }) { track in
                        Text("\(track.id) · \(MediaTrackFormatter.displayTitle(for: track))").tag(track.id)
                    }
                }
                if settings.secondary >= 0 {
                    LabeledContent(uiText("第二字幕延迟", "2nd Sub Delay")) {
                        Stepper(String(format: "%+.1fs", settings.secondarySubtitleDelay), value: value(\.secondarySubtitleDelay), in: -30...30, step: 0.1)
                    }
                    Stepper(uiText("第二字幕位置 \(settings.secondarySubtitlePos)%", "2nd Sub Pos \(settings.secondarySubtitlePos)%"), value: value(\.secondarySubtitlePos), in: 0...50, step: 2)
                }
                Text(uiText("主字幕从播放栏选择，第二字幕使用另一条现有轨道。"))
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                Picker(uiText("字幕字体", "Font Family"), selection: value(\.subtitleFontFamily)) {
                    Text(uiText("内置 Noto Sans CJK", "Bundled Noto Sans CJK")).tag("")
                    ForEach(["PingFang SC", "Hiragino Sans GB", "Heiti SC", "Songti SC", "SF Pro", "Helvetica Neue", "Arial"], id: \.self) { fam in
                        Text(fam).tag(fam)
                    }
                }
                Picker(uiText("字符编码", "Text Encoding"), selection: value(\.subtitleEncoding)) {
                    ForEach(SubtitleEncodingOption.allCases) { enc in
                        Text(enc.displayName).tag(enc)
                    }
                }
                Stepper(uiText("字号比例  \(settings.subtitleSize)%", "Size  \(settings.subtitleSize)%"), value: value(\.subtitleSize), in: 50...200, step: 10)
                Stepper(uiText("描边  \(settings.border)", "Outline  \(settings.border)"), value: value(\.border), in: 0...8)
                Stepper(uiText("背景不透明度  \(settings.subtitleBackOpacity)%", "Background  \(settings.subtitleBackOpacity)%"), value: value(\.subtitleBackOpacity), in: 0...100, step: 25)
                Stepper(uiText("垂直位置  \(settings.subtitlePos)%", "Position  \(settings.subtitlePos)%"), value: value(\.subtitlePos), in: 50...100, step: 2)
                Stepper(uiText("底部边距  \(settings.subtitleMarginY)", "Bottom Margin  \(settings.subtitleMarginY)"), value: value(\.subtitleMarginY), in: 0...120, step: 6)
                Picker(uiText("文字颜色"), selection: value(\.subtitleColor)) {
                    Text(uiText("白色", "White")).tag("#FFFFFF")
                    Text(uiText("暖黄", "Yellow")).tag("#FFE066")
                    Text(uiText("青蓝", "Cyan")).tag("#66E0FF")
                    Text(uiText("浅绿", "Green")).tag("#7AE582")
                }
                Toggle(uiText("粗体字幕", "Bold Subtitles"), isOn: value(\.subtitleBold))
                Toggle(uiText("覆盖 ASS 原始样式"), isOn: value(\.overrideASS))
                Text(uiText("位图字幕保留原始字形与颜色。")).font(.caption).foregroundStyle(.secondary)
    }

    private func colorSlider(_ name: String, _ key: WritableKeyPath<PlaybackTuning, Int>) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption).frame(width: 48, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(settings[keyPath: key]) },
                    set: { val in
                        var next = controller.tuning
                        next[keyPath: key] = Int(val.rounded())
                        rejected = !controller.applyTuning(next, persist: true)
                    }
                ),
                in: -100...100,
                step: 1
            )
            .controlSize(.mini)
            Text("\(settings[keyPath: key])").font(.caption2.monospacedDigit()).frame(width: 30, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func customFilterSection(isAudio: Bool) -> some View {
        let rules = isAudio ? settings.customAudioFilters : settings.customVideoFilters
        let presets = isAudio ? CustomFilterRule.builtInAudioPresets : CustomFilterRule.builtInVideoPresets
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(isAudio ? uiText("自定义音频滤镜 (af)", "Custom Audio Filters") : uiText("自定义视频滤镜 (vf)", "Custom Video Filters"))
                    .font(.headline)
                Spacer()
                Menu(uiText("预设", "Add Preset")) {
                    ForEach(presets) { preset in
                        Button(preset.name) {
                            var next = controller.tuning
                            let entry = CustomFilterRule(name: preset.name, expression: preset.expression, enabled: true)
                            if isAudio { next.customAudioFilters.append(entry) } else { next.customVideoFilters.append(entry) }
                            rejected = !controller.applyTuning(next, persist: true)
                        }
                    }
                }
                .controlSize(.small)
            }
            ForEach(rules) { rule in
                HStack(spacing: 6) {
                    Toggle(rule.name, isOn: Binding(
                        get: { rule.enabled },
                        set: { on in
                            var next = controller.tuning
                            if isAudio {
                                if let i = next.customAudioFilters.firstIndex(where: { $0.id == rule.id }) { next.customAudioFilters[i].enabled = on }
                            } else {
                                if let i = next.customVideoFilters.firstIndex(where: { $0.id == rule.id }) { next.customVideoFilters[i].enabled = on }
                            }
                            rejected = !controller.applyTuning(next, persist: true)
                        }
                    ))
                    .font(.caption)
                    Spacer()
                    Button {
                        var next = controller.tuning
                        if isAudio { next.customAudioFilters.removeAll { $0.id == rule.id } }
                        else { next.customVideoFilters.removeAll { $0.id == rule.id } }
                        rejected = !controller.applyTuning(next, persist: true)
                    } label: {
                        Image(systemName: "trash").font(.caption2).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 6) {
                TextField(uiText("名称", "Name"), text: $newFilterName).textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 82)
                TextField(isAudio ? "lavfi=[...]" : "lavfi=[...]", text: $newFilterExpr).textFieldStyle(.roundedBorder).controlSize(.small)
                Button(uiText("添加", "Add")) {
                    let name = newFilterName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let expr = newFilterExpr.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !expr.isEmpty else { return }
                    let rule = CustomFilterRule(name: name.isEmpty ? expr : name, expression: expr, enabled: true)
                    guard rule.sanitizedExpression != nil else { rejected = true; return }
                    var next = controller.tuning
                    if isAudio { next.customAudioFilters.append(rule) } else { next.customVideoFilters.append(rule) }
                    rejected = !controller.applyTuning(next, persist: true)
                    if !rejected { newFilterName = ""; newFilterExpr = "" }
                }
                .controlSize(.small)
                .disabled(newFilterExpr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}

private struct SignalPanel: View {
    @State private var section = 0
    @ObservedObject var controller: PlayerSessionController
    var mediaDirectoryURL: URL? = nil
    @State private var signal = PlaybackSignal()
    @State private var rejected = false
    @State private var audioRejected = false
    @State private var metrics = ""
    @State private var devices: [(id: String, title: String)] = []
    @State private var device = "auto"
    @State private var layout = "auto"
    @State private var assessment = ""
    @State private var logs: [String] = []
    @State private var adaptive = true
    @State private var preference = "auto"
    @State private var ac3 = false
    @State private var canPass = false
    @State private var importMessage = ""

    private func importTracks(audio: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        if let mediaDirectoryURL {
            panel.directoryURL = mediaDirectoryURL
        }
        let extensions = audio ? ["mka","ac3","eac3","dts","wav","flac","mp3","aac","m4a","opus","ogg"] :
            ["srt","ass","ssa","vtt","idx","sub","sup","smi","sami"]
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            guard response == .OK else { return }
            Task { @MainActor in
                let urls = panel.urls.filter { url in
                    url.pathExtension.lowercased() != "sub" || !panel.urls.contains(url.deletingPathExtension().appendingPathExtension("idx"))
                }
                let added = urls.filter { controller.appendExternalTrack($0, audio: audio) }.count
                importMessage = uiText("已载入 ") + String(added) + " / " + String(urls.count) + uiText(" 条轨道")
            }
        }
    }

    private func refresh(_ driver: DynamicLibMPVDriver) {
        func get(_ key: String) -> String? { driver.queryStringProperty(key) }
        func number(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }
        let decoded = get("estimated-vf-fps").flatMap(Double.init)
        let rate = get("video-bitrate").flatMap(Double.init).map { $0 / 1e6 }
        let drops = (get("decoder-frame-drop-count") ?? "—") + " / " + (get("frame-drop-count") ?? "—")
        let fields = get("deinterlace-active") == "yes" ? uiText("开启") : uiText("关闭")
        metrics = uiText("解码后估算 ") + number(decoded) + uiText(" · 呈现 ") + number(driver.renderFPS) + uiText(" fps\n视频 ") + number(rate) + uiText(" Mbps · 反交错 ") + fields + uiText("\n丢帧（解码 / 输出） ") + drops
        logs = driver.diagnostics
        adaptive = driver.adaptiveFilters
        preference = driver.decoderPreference
        ac3 = get("audio-spdif") == "ac3"
        metrics += "\nGPU " + (driver.gpuLoad.map { String($0) + "%" } ?? uiText("不可用"))
        devices = driver.outputDevices
        device = get("audio-device") ?? "auto"
        layout = get("audio-channels") ?? "auto"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if controller.activeBackendType == .mpv {
                Picker(uiText("播放设置"), selection: $section) {
                    Text(uiText("信号")).tag(0)
                    Text(uiText("画面")).tag(1)
                    Text(uiText("音效")).tag(2)
                    Text(uiText("字幕")).tag(3)
                    Text(uiText("诊断")).tag(4)
                }.labelsHidden().pickerStyle(.segmented)
            }
            if section != 0, controller.activeBackendType == .mpv,
               let driver = controller.mpvBackend.driver as? DynamicLibMPVDriver {
                if section == 4 {
                    Text(metrics).font(.caption).monospacedDigit()
                    Toggle(uiText("高负载时自动降低画质滤镜"), isOn: Binding(get: { adaptive }, set: {
                        adaptive = $0
                        driver.adaptiveFilters = $0
                    }))
                    Divider()
                    Text(uiText("本次播放记录")).font(.headline)
                    ScrollView {
                        VStack(alignment: .leading) {
                            if logs.isEmpty { Text(uiText("暂无异常或策略调整")).foregroundStyle(.secondary) }
                            ForEach(logs.indices, id: \.self) { index in Text(logs[index]).font(.caption) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 150)
                } else {
                    PlaybackControlsPanel(controller: controller, driver: driver, tracks: controller.subtitleTracks, section: section)
                        .id(section)

                    if section == 2 || section == 3 {
                        Button(section == 2 ? uiText("添加独立音轨…") : uiText("追加外挂字幕…")) { importTracks(audio: section == 2) }
                        if !importMessage.isEmpty { Text(importMessage).font(.caption) }
                    }
                }
            } else {
                summary
            }
        }
        .padding(18).frame(width: 400)
        .task {
            while !Task.isCancelled {
                signal = await PlaybackSignal.read(controller)
                if controller.activeBackendType == .mpv, let driver = controller.mpvBackend.driver as? DynamicLibMPVDriver {
                    refresh(driver)
                }
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !signal.resolution.isEmpty || !signal.videoCodec.isEmpty {
                LabeledContent(
                    uiText("视频", "Video"),
                    value: [signal.resolution, signal.videoCodec, signal.fps].filter { !$0.isEmpty }.joined(separator: " · ")
                )
            }
            LabeledContent(uiText("片源"), value: signal.source)
            LabeledContent(uiText("渲染目标"), value: signal.target)
            LabeledContent(uiText("视频解码"), value: signal.decoding)
            if controller.activeBackendType == .avPlayer, controller.mpvBackend.isAvailable {
                Button(uiText("切换到 MPV · 高级音频与统计")) { controller.enableAdvancedPlayback() }
            }
            if controller.activeBackendType == .mpv,
               let driver = controller.mpvBackend.driver as? DynamicLibMPVDriver {
                Text(metrics).monospacedDigit().font(.caption).fixedSize(horizontal: false, vertical: true)
                if let notice = driver.decoderNotice { Text(notice).font(.caption) }
                Picker(driver.codecName.uppercased() + uiText(" 解码偏好"), selection: Binding(get: { preference }, set: {
                    rejected = !driver.rememberDecoder($0)
                    refresh(driver)
                })) {
                    Text(uiText("自动")).tag("auto")
                    Text(uiText("优先硬解")).tag("hardware")
                    Text(uiText("软件解码")).tag("software")
                }
                Toggle(uiText("本次播放强制软解"), isOn: Binding(
                    get: { driver.queryStringProperty("hwdec") == "no" },
                    set: { rejected = !driver.setSoftwareDecoding($0) }
                ))
                if rejected { Text(uiText("切换失败，已保留原解码方式")).foregroundStyle(.orange) }
            }
            Divider()
            LabeledContent(uiText("音轨"), value: signal.audio)
            LabeledContent(uiText("音频输出"), value: signal.output)
            if controller.activeBackendType == .mpv,
               let driver = controller.mpvBackend.driver as? DynamicLibMPVDriver {
                if !devices.isEmpty {
                    Picker(uiText("设备"), selection: Binding(get: { device }, set: {
                        audioRejected = !driver.selectAudio(device: $0)
                        refresh(driver)
                    })) {
                        ForEach(devices, id: \.id) { entry in Text(entry.title).tag(entry.id) }
                    }
                }
                Picker(uiText("声道"), selection: Binding(get: { layout }, set: {
                    audioRejected = !driver.selectAudio(channels: $0)
                    refresh(driver)
                })) {
                    Text(uiText("自动")).tag("auto")
                    Text(uiText("立体声")).tag("stereo")
                    Text("5.1").tag("5.1")
                    Text("7.1").tag("7.1")
                }
                Text(assessment).font(.caption).foregroundStyle(.secondary)
                    .task(id: device) {
                        let result = DigitalOutput.capabilities(device: device)
                        assessment = result.text
                        canPass = result.ac3
                    }
                if canPass || ac3 {
                    Toggle(uiText("请求 AC-3 直通"), isOn: Binding(get: { ac3 }, set: {
                        audioRejected = !driver.requestAC3($0)
                        refresh(driver)
                    })).disabled(!ac3 && (driver.queryStringProperty("audio-codec-name") != "ac3" || !driver.tuning.audioGraph.isEmpty))
                }
                if audioRejected { Text(uiText("音频设置未生效")).foregroundStyle(.orange) }
            }
            LabeledContent(uiText("字幕"), value: signal.subtitle)
            Text(uiText("渲染目标不代表显示器实测亮度。声道数不代表 Atmos 或原码直通。"))
                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
        }

    }
}

private enum PinMode: String, CaseIterable {
    case off = "关闭"
    case playing = "仅播放时置顶"
    case always = "始终置顶"
}

private final class VideoPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class PanelOverlay: NSHostingView<MiniControls> {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { rootView.restore() }
        else { window?.performDrag(with: event) }
    }
}

private struct MiniControls: View {
    @ObservedObject var controller: PlayerSessionController
    let restore: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack {
            HStack {
                Button(action: close) { Image(systemName: "xmark.circle.fill") }.help(uiText("结束播放"))
                Spacer()
                Button(action: restore) { Image(systemName: "pip.exit") }.help(uiText("返回播放器 ⌃⌘P"))
            }
            Spacer()
            HStack(spacing: 24) {
                let skip = PlaybackTimeFormatter.configuredSkipSeconds
                Button { controller.seekBy(delta: -skip) } label: { Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: false)) }
                Button { controller.togglePlayPause() } label: {
                    Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                }
                Button { controller.seekBy(delta: skip) } label: { Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: true)) }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.black.opacity(0.55), in: Capsule())

            if controller.duration > 0 {
                GeometryReader { geo in
                    let frac = min(max(controller.currentTime / controller.duration, 0), 1)
                    Capsule().fill(.white.opacity(0.25))
                        .overlay(alignment: .leading) {
                            Capsule().fill(.white).frame(width: geo.size.width * frac)
                        }
                }
                .frame(height: 3)
                .padding(.top, 4)
            }
        }
        .padding(12).font(.system(size: 17, weight: .semibold))
        .buttonStyle(.plain).foregroundStyle(.white).shadow(radius: 3)
        .background(LinearGradient(colors: [.black.opacity(0.55), .clear, .clear],
                                   startPoint: .top, endPoint: .bottom))
        .opacity(hovering || !controller.state.isPlaying ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// Move the existing layer tree, including MPV's Metal drawable, without reloading the item.
@MainActor
private final class FloatingVideo: NSObject, ObservableObject, NSWindowDelegate {
    weak var home: NSView?
    weak var surface: NSView?
    private weak var sizing: PlaybackWindowSizing?
    @Published private(set) var panel: NSPanel?
    private var previousFrame: NSRect?
    private var minimized = false
    private var savedAspect: NSSize?
    private var closePlayback: (() -> Void)?

    func show(_ controller: PlayerSessionController, size: CGSize, sizing: PlaybackWindowSizing,
              close: @escaping () -> Void) {
        guard panel == nil, let surface, let host = home?.window, let screen = host.screen else { return }
        let ratio = size.width > 0 && size.height > 0 ? size.width / size.height : 16.0 / 9
        let area = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let width = min(previousFrame?.width ?? 384, area.width, area.height * ratio)
        let height = width / ratio
        var frame = NSRect(x: area.maxX - width, y: area.minY, width: width, height: height)
        if let previousFrame {
            frame.origin = previousFrame.origin
            frame = PlaybackWindowSizing.restoredFrame(frame, from: nil, to: area)
        }
        let panel = VideoPanel(contentRect: frame, styleMask: [.borderless, .resizable],
                               backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = uiText("画中画")
        panel.backgroundColor = .black
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .floating
        panel.aspectRatio = frame.size
        panel.minSize = NSSize(width: min(width, max(200, 110 * ratio)),
                               height: min(height, max(110, 200 / ratio)))
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        panel.contentView = container
        let controls = PanelOverlay(rootView: MiniControls(controller: controller,
            restore: { [weak self] in self?.end() }, close: { [weak self] in self?.finish() }))
        controls.sizingOptions = []
        controls.frame = container.bounds
        controls.autoresizingMask = [.width, .height]
        surface.removeFromSuperview()
        surface.frame = container.bounds
        container.addSubview(surface)
        container.addSubview(controls)
        self.panel = panel
        self.sizing = sizing
        closePlayback = close
        savedAspect = host.aspectRatio
        sizing.setFloating(true)
        NotificationCenter.default.addObserver(self, selector: #selector(restoredFromDock),
            name: NSWindow.didDeminiaturizeNotification, object: host)
        if sizing.libraryOverlay == nil && !host.styleMask.contains(.fullScreen) {
            minimized = !host.isMiniaturized
            if minimized { host.miniaturize(nil) }
        }
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func restoredFromDock() {
        minimized = false
        end()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        finish()
        return false
    }

    private func finish() {
        let close = closePlayback
        end(returnToPlayer: false)
        close?()
    }

    func end(returnToPlayer: Bool = true) {
        guard let panel else { return }
        NotificationCenter.default.removeObserver(self)
        previousFrame = panel.frame
        self.panel = nil
        panel.delegate = nil
        closePlayback = nil
        if let home, let surface {
            surface.removeFromSuperview()
            surface.frame = home.bounds
            home.addSubview(surface)
        }
        panel.close()
        if returnToPlayer {
            sizing?.setFloating(false)
            if let host = home?.window {
                host.applyPlaybackAspect(savedAspect)
                if minimized { host.deminiaturize(nil) }
                host.makeKeyAndOrderFront(nil)
            }
            onReturnToPlayer?()
        } else {
            sizing?.clearFloatingWithoutRestoringOverlay()
        }
        minimized = false
    }
    var onReturnToPlayer: (() -> Void)?
}

private struct MovableVideo: NSViewRepresentable {
    let controller: PlayerSessionController
    let floating: FloatingVideo

    func makeNSView(context: Context) -> NSView {
        let home = NSView()
        let surface = NSHostingView(rootView: VideoPlayerSurfaceView(controller: controller))
        surface.sizingOptions = []
        surface.autoresizingMask = [.width, .height]
        home.addSubview(surface)
        floating.home = home
        floating.surface = surface
        return home
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private extension NSWindow {
    // AppKit can trap when resizing a window after setting aspectRatio to 0:0.
    // Switching to unit increments clears a ratio constraint without dividing by zero.
    func applyPlaybackAspect(_ size: NSSize?) {
        if let size, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 {
            if aspectRatio != size { aspectRatio = size }
        } else if aspectRatio.width > 0 || aspectRatio.height > 0 {
            resizeIncrements = NSSize(width: 1, height: 1)
        }
    }
}

@MainActor
final class PlaybackWindowSizing: NSObject, ObservableObject {
    weak var libraryOverlay: NSView?
    private var floating = false
    private var savedLevel: NSWindow.Level?
    private var pinned = false
    private var activePlayerToken: UInt64 = 0

    func claimPlayerOwnership() -> UInt64 {
        activePlayerToken &+= 1
        return activePlayerToken
    }

    func isCurrentPlayerOwner(_ token: UInt64) -> Bool {
        token != 0 && token == activePlayerToken
    }

    func setFloating(_ active: Bool) {
        floating = active
        libraryOverlay?.isHidden = active
        if active {
            window?.alphaValue = 1.0
            restoreChrome()
        } else if libraryOverlay != nil, let window, original != nil {
            begin(in: window)
        }
        applyLevel()
    }

    /// 结束 macOS 画中画并直接退出播放（如关闭小窗 / ⌘W / 老板键）时调用：
    /// 绝不把即将销毁的 `libraryOverlay` 重新显示或重新隐藏主窗口工具栏，避免闪烁与状态污染。
    func clearFloatingWithoutRestoringOverlay() {
        floating = false
        applyLevel()
    }

    func pin(_ enabled: Bool) {
        pinned = enabled
        applyLevel()
    }

    private func applyLevel() {
        guard let window else { return }
        if pinned && !floating && !transitioning && !window.styleMask.contains(.fullScreen) {
            if savedLevel == nil { savedLevel = window.level }
            window.level = .floating
        } else if let savedLevel {
            window.level = savedLevel
            self.savedLevel = nil
        }
    }

    private weak var window: NSWindow?
    @Published private(set) var hostAttachedToken: UInt64 = 0
    private var original: (frame: NSRect, fullScreen: Bool, display: NSNumber?, bounds: NSRect?)?
    private var chrome: (
        title: NSWindow.TitleVisibility,
        transparent: Bool,
        separator: NSTitlebarSeparatorStyle,
        toolbarVisible: Bool,
        didToggleToolbarVisibility: Bool,
        ratio: NSSize,
        movable: Bool,
        hadFullSizeContentView: Bool,
        alpha: CGFloat
    )?
    private var preBorderlessState: (title: NSWindow.TitleVisibility, transparent: Bool, hadFullSizeContentView: Bool)?
    private var hiddenTitlebarViews: [(view: NSView, wasHidden: Bool, originalAlpha: CGFloat)] = []
    private var toolbarChromeHidden = false
    private var chromeTransitionToken: UInt64 = 0
    private var transitioning = false
    private var isClosingPlayback = false
    var host: NSWindow? { window }
    var canResize: Bool { !transitioning && !floating && window?.styleMask.contains(.fullScreen) == false }

    func setTrafficLightsVisible(_ visible: Bool) {
        guard let window, !floating, !isClosingPlayback, !window.styleMask.contains(.fullScreen) else { return }
        let alpha: CGFloat = visible ? 1.0 : 0.0
        for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.animator().alphaValue = alpha
        }
    }

    func restoreTrafficLightsImmediately() {
        guard let window else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.animator().alphaValue = 1.0
                window.standardWindowButton(kind)?.alphaValue = 1.0
            }
        }
    }

    func markClosingPlayback() {
        isClosingPlayback = true
        restoreTrafficLightsImmediately()
    }

    func resize(video: CGSize, scale: CGFloat?) {
        guard canResize, let window, let screen = window.screen, video.width > 0, video.height > 0 else { return }
        let area = screen.visibleFrame
        let limit = min(area.width / video.width, area.height / video.height)
        let minimum = max(window.minSize.width / video.width, window.minSize.height / video.height)
        let factor = min(limit, max(minimum, scale.map { $0 / screen.backingScaleFactor } ?? limit))
        let size = NSSize(width: (video.width * factor).rounded(), height: (video.height * factor).rounded())
        var frame = NSRect(origin: .zero, size: size)
        frame.origin.x = min(max(area.minX, window.frame.midX - size.width / 2), area.maxX - size.width)
        frame.origin.y = min(max(area.minY, window.frame.midY - size.height / 2), area.maxY - size.height)
        window.setFrame(frame, display: true)
    }

    func setBorderlessMode(_ enabled: Bool) {
        guard let window else { return }
        if enabled {
            if preBorderlessState == nil {
                preBorderlessState = (
                    window.titleVisibility,
                    window.titlebarAppearsTransparent,
                    window.styleMask.contains(.fullSizeContentView)
                )
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
        } else if let saved = preBorderlessState {
            window.titleVisibility = saved.title
            window.titlebarAppearsTransparent = saved.transparent
            if window.styleMask.contains(.fullSizeContentView) != saved.hadFullSizeContentView {
                if saved.hadFullSizeContentView {
                    window.styleMask.insert(.fullSizeContentView)
                } else {
                    window.styleMask.remove(.fullSizeContentView)
                }
            }
            preBorderlessState = nil
        }
    }

    /// 定位标题栏中除红黄绿交通灯之外的工具栏与装饰子视图；保持 `window.toolbar?.isVisible == true` 不变，
    /// 使窗口 `safeAreaInsets.top` 与内层 `NavigationSplitView` 在播放前后完全零位移。
    private func titlebarChromeViewsExcludingTrafficLights(in host: NSWindow) -> [NSView] {
        guard let closeBtn = host.standardWindowButton(.closeButton),
              let titlebarView = closeBtn.superview else {
            return []
        }
        var trafficLights = Set<ObjectIdentifier>([ObjectIdentifier(closeBtn)])
        if let minBtn = host.standardWindowButton(.miniaturizeButton) {
            trafficLights.insert(ObjectIdentifier(minBtn))
        }
        if let zoomBtn = host.standardWindowButton(.zoomButton) {
            trafficLights.insert(ObjectIdentifier(zoomBtn))
        }
        var views = titlebarView.subviews.filter { !trafficLights.contains(ObjectIdentifier($0)) }
        if let container = titlebarView.superview, container !== host.contentView?.superview {
            views.append(contentsOf: container.subviews.filter { $0 !== titlebarView })
        }
        return views
    }

    @discardableResult
    private func hideTitlebarChromeViews(in host: NSWindow, animated: Bool) -> Bool {
        let targets = titlebarChromeViewsExcludingTrafficLights(in: host)
        guard !targets.isEmpty else { return false }
        toolbarChromeHidden = true
        chromeTransitionToken &+= 1
        let token = chromeTransitionToken
        var trackedIDs = Set(hiddenTitlebarViews.map { ObjectIdentifier($0.view) })
        for v in targets where !trackedIDs.contains(ObjectIdentifier(v)) {
            hiddenTitlebarViews.append((view: v, wasHidden: v.isHidden, originalAlpha: v.alphaValue))
            trackedIDs.insert(ObjectIdentifier(v))
        }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for entry in hiddenTitlebarViews {
                    entry.view.animator().alphaValue = 0
                }
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.chromeTransitionToken == token, self.toolbarChromeHidden else { return }
                    for entry in self.hiddenTitlebarViews {
                        entry.view.alphaValue = 0
                        entry.view.isHidden = true
                    }
                }
            }
        } else {
            for entry in hiddenTitlebarViews {
                entry.view.alphaValue = 0
                entry.view.isHidden = true
            }
        }
        return true
    }

    private func reenforceHiddenTitlebarChromeIfNeeded() {
        guard toolbarChromeHidden, let window else { return }
        _ = hideTitlebarChromeViews(in: window, animated: false)
    }

    private func restoreHiddenTitlebarChromeViews(animated: Bool) {
        toolbarChromeHidden = false
        chromeTransitionToken &+= 1
        let saved = hiddenTitlebarViews
        hiddenTitlebarViews = []
        guard !saved.isEmpty else { return }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            for entry in saved {
                let wasCurrentlyHidden = entry.view.isHidden
                entry.view.isHidden = entry.wasHidden
                if wasCurrentlyHidden && !entry.wasHidden {
                    entry.view.alphaValue = 0
                }
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for entry in saved where !entry.wasHidden {
                    entry.view.animator().alphaValue = entry.originalAlpha
                }
            }
        } else {
            for entry in saved {
                entry.view.isHidden = entry.wasHidden
                entry.view.alphaValue = entry.originalAlpha
            }
        }
    }

    var willToggleFullScreenOnRestore: Bool {
        guard let window, let original else { return false }
        return window.styleMask.contains(.fullScreen) != original.fullScreen
    }

    func restoreChrome(animated: Bool = false) {
        // 即使独立窗口未调用 begin(in:)（chrome == nil），也必须无条件立即恢复交通灯、边框与不透明度。
        restoreTrafficLightsImmediately()
        setBorderlessMode(false)
        restoreHiddenTitlebarChromeViews(animated: animated)
        if let window {
            window.alphaValue = chrome?.alpha ?? 1.0
        }
        guard let window, let chrome else { return }
        window.applyPlaybackAspect(chrome.ratio)
        window.titleVisibility = chrome.title
        window.titlebarAppearsTransparent = chrome.transparent
        window.titlebarSeparatorStyle = chrome.separator
        if chrome.didToggleToolbarVisibility {
            window.toolbar?.isVisible = chrome.toolbarVisible
        }
        window.isMovableByWindowBackground = chrome.movable
        if window.styleMask.contains(.fullSizeContentView) != chrome.hadFullSizeContentView {
            if chrome.hadFullSizeContentView {
                window.styleMask.insert(.fullSizeContentView)
            } else {
                window.styleMask.remove(.fullSizeContentView)
            }
        }
        self.chrome = nil
    }

    private var restoring = false

    func attach(_ host: NSWindow) {
        guard window !== host else { return }
        if window != nil { reset() }
        window = host
        applyLevel()
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(startTransition), name: name, object: host)
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(endTransition), name: name, object: host)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidResize), name: NSWindow.didResizeNotification, object: host)
        hostAttachedToken &+= 1
    }

    func begin(in host: NSWindow) {
        attach(host)
        restoring = false
        isClosingPlayback = false
        if original == nil {
            original = (host.frame, host.styleMask.contains(.fullScreen),
                        host.screen.map(displayID), host.screen?.visibleFrame)
        }
        if chrome == nil {
            let hidInPlace = hideTitlebarChromeViews(in: host, animated: true)
            let prevToolbarVisible = host.toolbar?.isVisible ?? false
            chrome = (
                title: host.titleVisibility,
                transparent: host.titlebarAppearsTransparent,
                separator: host.titlebarSeparatorStyle,
                toolbarVisible: prevToolbarVisible,
                didToggleToolbarVisibility: !hidInPlace,
                ratio: host.aspectRatio,
                movable: host.isMovableByWindowBackground,
                hadFullSizeContentView: host.styleMask.contains(.fullSizeContentView),
                alpha: host.alphaValue
            )
            host.titleVisibility = .hidden
            host.titlebarAppearsTransparent = true
            host.titlebarSeparatorStyle = .none
            if !hidInPlace {
                host.toolbar?.isVisible = false
            }
            host.isMovableByWindowBackground = true
        }
    }

    private func displayID(_ screen: NSScreen) -> NSNumber {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber ?? -1
    }

    func reset() {
        pin(false)
        floating = false
        isClosingPlayback = false
        libraryOverlay = nil
        restoreChrome()
        NotificationCenter.default.removeObserver(self)
        window = nil
        original = nil
        transitioning = false
        restoring = false
    }

    @objc private func windowDidResize() {
        reenforceHiddenTitlebarChromeIfNeeded()
    }

    @objc private func startTransition() { transitioning = true; applyLevel() }
    @objc private func endTransition() {
        transitioning = false
        applyLevel()
        if restoring {
            restore()
            restoreTrafficLightsImmediately()
        } else {
            reenforceHiddenTitlebarChromeIfNeeded()
            if window?.styleMask.contains(.fullScreen) == false {
                restoreTrafficLightsImmediately()
            }
        }
    }

    func toggleFullScreen() {
        guard !transitioning else { return }
        window?.toggleFullScreen(nil)
    }

    func restore() {
        guard let window, let original else { return }
        restoreChrome()
        restoring = true
        guard !transitioning else { return }
        if window.styleMask.contains(.fullScreen) != original.fullScreen {
            toggleFullScreen()
            return
        }
        restoring = false
        self.original = nil
        guard !original.fullScreen else { return }
        let screen = NSScreen.screens.first { displayID($0) == original.display } ?? window.screen ?? NSScreen.main
        guard let screen else { return }
        let frame = Self.restoredFrame(original.frame, from: original.bounds, to: screen.visibleFrame)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    static func restoredFrame(_ initial: NSRect, from previous: NSRect?, to bounds: NSRect) -> NSRect {
        var frame = initial
        if let previous {
            frame.origin.x += bounds.minX - previous.minX
            frame.origin.y += bounds.maxY - previous.maxY
        }
        frame.size.width = min(frame.width, bounds.width)
        frame.size.height = min(frame.height, bounds.height)
        frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
        frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
        return frame
    }
}

/// Observe the host window without changing the library's title or window controls.
private struct PlaybackWindowObserver: NSViewRepresentable {
    let sizing: PlaybackWindowSizing
    var onFullScreenChange: (Bool) -> Void

    final class Coordinator: NSObject {
        var onFullScreenChange: (Bool) -> Void
        private weak var observedWindow: NSWindow?

        init(onFullScreenChange: @escaping (Bool) -> Void) {
            self.onFullScreenChange = onFullScreenChange
        }

        func attach(to window: NSWindow) {
            guard observedWindow !== window else { return }
            detach()
            observedWindow = window
            if window.styleMask.contains(.fullScreen) {
                DispatchQueue.main.async { [weak self] in self?.onFullScreenChange(true) }
            }
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(handleWillEnterFullScreen), name: NSWindow.willEnterFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(handleDidEnterFullScreen), name: NSWindow.didEnterFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWillExitFullScreen), name: NSWindow.willExitFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(handleDidExitFullScreen), name: NSWindow.didExitFullScreenNotification, object: window)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observedWindow = nil
        }

        @objc private func handleWillEnterFullScreen() {
            onFullScreenChange(true)
        }

        @objc private func handleDidEnterFullScreen() {
            onFullScreenChange(true)
        }

        @objc private func handleWillExitFullScreen() {
            onFullScreenChange(false)
        }

        @objc private func handleDidExitFullScreen() {
            onFullScreenChange(false)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onFullScreenChange: onFullScreenChange)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                configure(window: window, coordinator: context.coordinator)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onFullScreenChange = onFullScreenChange
        if let window = nsView.window {
            configure(window: window, coordinator: context.coordinator)
        }
    }

    private func configure(window: NSWindow, coordinator: Coordinator) {
        sizing.attach(window)
        coordinator.attach(to: window)
    }
}
#endif

public struct PlayerWindowView: View {
    #if os(macOS)
    @Environment(\.playbackActions) private var actions
    @StateObject private var floating = FloatingVideo()
    @AppStorage("macPlaybackPin") private var pinMode = PinMode.off
    @State private var aspectLocked = false
    @State private var videoSize: CGSize = .zero
    @State private var settingsVisible = false
    @State private var episodesVisible = false
    @State private var signalVisible = false
    @State private var chapterTimes: [Double] = []
    @State private var subtitleID: Int?
    @State private var pointerAtTop = false
    @State private var eventMonitor: Any?
    @State private var macOwnershipToken: UInt64 = 0
    @EnvironmentObject private var playbackSize: PlaybackWindowSizing
    #else
    @Environment(\.playerQueue) private var playerQueue
    @Environment(\.isPlayerMinimizedToPiP) private var isPlayerMinimizedToPiP
    #endif
    @StateObject private var controller: PlayerSessionController
    @StateObject private var hudVisibility = HUDVisibilityController(autoHideDelay: 2.5)
    @State private var currentTitle: String = ""
    @State private var isFullScreen: Bool = false
    @State private var activeItemId: String?
    @State private var activeMediaURL: URL?
    @State private var activePlaybackSessionId: String?
    @State private var activeSourceKey: String?
    @State private var activeRelativePath: String?
    @State private var errorMessage: String?
    @State private var showOnlineSubtitleSheet: Bool = false
    @State private var showSubtitleBrowserSheet: Bool = false
    @State private var showCaptureAndExportSheet: Bool = false
    @State private var showSceneBrowserSheet: Bool = false
    @State private var showCastSheet: Bool = false
    @State private var statusOSDPrefs: StatusOSDOverlayPreferences = .load()
    @State private var desktopWindowPrefs: DesktopWindowPreferences = .load()
    #if os(macOS)
    @State private var lastVRDragTranslation: CGSize = .zero
    @State private var lastVRApplyUptime: TimeInterval = 0
    @State private var topBarHoverHint: String?
    #endif
    @State private var upNextRemaining: Int?
    @State private var upNextTask: Task<Void, Never>?
    @State private var upNextDismissed: Bool = false
    @AppStorage("Orbiray.playback.autoPlayNext") private var autoPlayNextEnabled = true
    @State private var pendingSavedPreference: PlaybackTrackPreference?
    @State private var appliedRatePref: Bool = false
    @State private var appliedDelayPref: Bool = false
    @State private var appliedAudioPref: Bool = false
    @State private var appliedSubtitlePref: Bool = false
    @State private var appliedSubtitleGuardBeforeTracks: Bool = false
    @State private var isRestoringPreferences: Bool = false
    @State private var isViewActive: Bool = true
    @State private var playbackMediaToken = UUID()
    @State private var activeHeartbeatToken: UUID?
    @State private var reportedPlaybackStartForToken: UUID?
    @State private var reportedPlaybackStopForToken: UUID?
    @State private var lastObservedMediaTime: Double = 0
    @State private var osdMessage: String?
    @State private var osdTask: Task<Void, Never>?
    @State private var showStatsHUD: Bool = false
    @State private var liveSignal = PlaybackSignal()
    @State private var singleClickTask: Task<Void, Never>?
    @State private var dismissedIntroSegmentID: String?
    @State private var lastNowPlayingTime: Double = -10
    @State private var nowPlayingBridge = IOSNowPlayingBridge()
    @State private var cachedArtworkData: Data?
    @State private var isMusicMode: Bool = false
    @State private var userMusicModePreference: Bool? = nil
    @ObservedObject private var pluginManager = OrbirayPluginManager.shared
    @ObservedObject private var bookmarkStore = PlaybackBookmarkStore.shared
    @AppStorage(MacScrollAction.horizontalKey) private var macHorizontalScrollRaw = MacScrollAction.seek.rawValue
    @AppStorage(MacScrollAction.verticalKey) private var macVerticalScrollRaw = MacScrollAction.volume.rawValue
    @AppStorage("Orbiray.mac.autoResizeWindow") private var autoResizeWindowToVideo = false
    private let initialMusicMode: Bool
    private let onMusicModeChanged: ((Bool) -> Void)?

    private var currentBookmarkKey: String {
        activeItemId ?? activeMediaURL?.absoluteString ?? launchRequest?.url.absoluteString ?? ""
    }

    private static let audioOnlyExtensions: Set<String> = ["mp3", "flac", "aac", "m4a", "wav", "opus", "ogg", "aiff", "alac"]


    private let launchRequest: PlaybackLaunchRequest?
    private let preferNativeDolbyMode: Bool
    private let onPlaybackStarted: ((String, Double, Double, String?, String?) -> Void)?
    private let onSaveProgress: ((String, Double, Double, Int?, Int?, String?, String?, Bool, Bool) -> Void)?
    private let onSavePreference: ((String, PlaybackTrackPreference) -> Void)?
    private let resolveHeaders: ((String) -> [String: String]?)?
    private let resolveExternalSubtitles: ((String) async -> [SubtitleChoice])?
    private let resolveCachedOnlineSubtitles: ((String) -> [SubtitleChoice])?
    private let onReleaseSession: ((String) async -> Void)?
    private let onSearchOnlineSubtitles: ((String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport)?
    private let onDownloadOnlineSubtitle: ((OnlineSubtitleResult, String) async throws -> URL)?
    private let onDismiss: (() -> Void)?

    public init(
        launchRequest: PlaybackLaunchRequest? = nil,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        initialMusicMode: Bool = false,
        onMusicModeChanged: ((Bool) -> Void)? = nil,
        onPlaybackStarted: ((String, Double, Double, String?, String?) -> Void)? = nil,
        onSaveProgress: ((String, Double, Double, Int?, Int?, String?, String?, Bool, Bool) -> Void)? = nil,
        onSavePreference: ((String, PlaybackTrackPreference) -> Void)? = nil,
        resolveHeaders: ((String) -> [String: String]?)? = nil,
        resolveExternalSubtitles: ((String) async -> [SubtitleChoice])? = nil,
        resolveCachedOnlineSubtitles: ((String) -> [SubtitleChoice])? = nil,
        onReleaseSession: ((String) async -> Void)? = nil,
        onSearchOnlineSubtitles: ((String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport)? = nil,
        onDownloadOnlineSubtitle: ((OnlineSubtitleResult, String) async throws -> URL)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.launchRequest = launchRequest
        self.initialMusicMode = initialMusicMode
        self.onMusicModeChanged = onMusicModeChanged
        let resolved = controller ?? PlayerSessionController()
        resolved.structuredErrorClassifier = { [weak resolved] in
            guard let url = resolved?.currentMediaURL,
                  let issue = StreamIssues.shared.issue(for: url) else { return nil }
            switch issue {
            case .authentication:
                return .authenticationDenied
            default:
                return nil
            }
        }
        self._controller = StateObject(wrappedValue: resolved)
        self.preferNativeDolbyMode = preferNativeDolbyMode
        self.onPlaybackStarted = onPlaybackStarted
        self.onSaveProgress = onSaveProgress
        self.onSavePreference = onSavePreference
        self.resolveHeaders = resolveHeaders
        self.resolveExternalSubtitles = resolveExternalSubtitles
        self.resolveCachedOnlineSubtitles = resolveCachedOnlineSubtitles
        self.onReleaseSession = onReleaseSession
        self.onSearchOnlineSubtitles = onSearchOnlineSubtitles
        self.onDownloadOnlineSubtitle = onDownloadOnlineSubtitle
        self.onDismiss = onDismiss
    }

    public init(
        initialURL: URL?,
        startPosition: Double = 0,
        controller: PlayerSessionController? = nil,
        preferNativeDolbyMode: Bool = false,
        onPlaybackStarted: ((String, Double, Double, String?, String?) -> Void)? = nil,
        onSaveProgress: ((String, Double, Double, Int?, Int?, String?, String?, Bool, Bool) -> Void)? = nil,
        onSavePreference: ((String, PlaybackTrackPreference) -> Void)? = nil,
        resolveHeaders: ((String) -> [String: String]?)? = nil,
        resolveExternalSubtitles: ((String) async -> [SubtitleChoice])? = nil,
        onReleaseSession: ((String) async -> Void)? = nil,
        onSearchOnlineSubtitles: ((String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport)? = nil,
        onDownloadOnlineSubtitle: ((OnlineSubtitleResult, String) async throws -> URL)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            launchRequest: initialURL.map { PlaybackLaunchRequest(url: $0, startPosition: startPosition) },
            controller: controller,
            preferNativeDolbyMode: preferNativeDolbyMode,
            onPlaybackStarted: onPlaybackStarted,
            onSaveProgress: onSaveProgress,
            onSavePreference: onSavePreference,
            resolveHeaders: resolveHeaders,
            resolveExternalSubtitles: resolveExternalSubtitles,
            onReleaseSession: onReleaseSession,
            onSearchOnlineSubtitles: onSearchOnlineSubtitles,
            onDownloadOnlineSubtitle: onDownloadOnlineSubtitle,
            onDismiss: onDismiss
        )
    }

    private var hasPreviousEpisode: Bool {
        #if os(macOS)
        return actions?.hasPrevious == true
        #else
        return playerQueue.selected > 0 && playerQueue.labels.indices.contains(playerQueue.selected - 1)
        #endif
    }

    private var hasNextEpisode: Bool {
        #if os(macOS)
        return actions?.hasNext == true
        #else
        return playerQueue.labels.indices.contains(playerQueue.selected + 1)
        #endif
    }

    private var nextEpisodeDisplayTitle: String? {
        #if os(macOS)
        return actions?.nextTitle
        #else
        let next = playerQueue.selected + 1
        guard playerQueue.labels.indices.contains(next) else { return nil }
        return playerQueue.labels[next]
        #endif
    }

    private func triggerPreviousEpisode() {
        cancelUpNext()
        #if os(macOS)
        actions?.move(-1)
        #else
        let prev = playerQueue.selected - 1
        if playerQueue.labels.indices.contains(prev) {
            playerQueue.select(prev)
        }
        #endif
    }

    private func triggerNextEpisode() {
        cancelUpNext()
        #if os(macOS)
        actions?.move(1)
        #else
        let next = playerQueue.selected + 1
        if playerQueue.labels.indices.contains(next) {
            playerQueue.select(next)
        }
        #endif
    }

    private var canAutoPlayNextEpisode: Bool {
        guard autoPlayNextEnabled,
              controller.loopMode == .none,
              controller.abLoopA == nil || controller.abLoopB == nil else {
            return false
        }
        #if os(macOS)
        return actions?.autoPlayNext == true && hasNextEpisode
        #else
        return playerQueue.autoPlayNext && hasNextEpisode
        #endif
    }

    private func showOSD(_ message: String) {
        osdMessage = message
        osdTask?.cancel()
        osdTask = Task {
            try? await Task.sleep(for: .milliseconds(1400))
            if !Task.isCancelled {
                osdMessage = nil
            }
        }
    }

    private func startUpNextCountdownIfAvailable(allowWhilePlaying: Bool = false) {
        guard !upNextDismissed, canAutoPlayNextEpisode, upNextTask == nil else { return }
        let countdownToken = playbackMediaToken
        upNextRemaining = 8
        upNextTask = Task { @MainActor in
            for remaining in stride(from: 8, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                upNextRemaining = remaining
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled,
                  isViewActive,
                  playbackMediaToken == countdownToken,
                  canAutoPlayNextEpisode,
                  (controller.state == .ended || (allowWhilePlaying && controller.state.isPlaying)) else {
                upNextRemaining = nil
                upNextTask = nil
                return
            }
            upNextRemaining = nil
            upNextTask = nil
            triggerNextEpisode()
        }
    }

    private func cancelUpNext(dismissForCurrent: Bool = false) {
        upNextTask?.cancel()
        upNextTask = nil
        upNextRemaining = nil
        if dismissForCurrent {
            upNextDismissed = true
        }
    }

    private func applyPendingPreferencesIfReady() {
        guard let pref = pendingSavedPreference else { return }
        isRestoringPreferences = true
        defer { isRestoringPreferences = false }
        if !appliedRatePref {
            var rateOnly = PlaybackTrackPreference(
                playbackRate: pref.playbackRate,
                updated: pref.updated
            )
            rateOnly.subtitleDisabled = false
            controller.applySavedPreference(rateOnly)
            appliedRatePref = true
        }
        if !appliedDelayPref, controller.supportsDelayAdjustment {
            var delayOnly = PlaybackTrackPreference(
                subtitleDelay: pref.subtitleDelay,
                audioDelay: pref.audioDelay,
                updated: pref.updated
            )
            delayOnly.subtitleDisabled = false
            controller.applySavedPreference(delayOnly)
            appliedDelayPref = true
        }
        if !appliedAudioPref, !controller.audioTracks.isEmpty {
            let audioOnly = PlaybackTrackPreference(
                audioTrackId: pref.audioTrackId,
                audioLanguage: pref.audioLanguage,
                audioTitle: pref.audioTitle,
                subtitleDisabled: false,
                updated: pref.updated
            )
            controller.applySavedPreference(audioOnly)
            appliedAudioPref = true
        }
        // 显式关闭或指定字幕偏好在无内嵌轨时就必须立刻生效以阻止 offerSubtitles 自动抢占，待内嵌轨就绪后再完成轨道选中/关闭。
        if !appliedSubtitleGuardBeforeTracks, (pref.subtitleDisabled || pref.hasSubtitlePreference) {
            let subOnly = PlaybackTrackPreference(
                subtitleDisabled: pref.subtitleDisabled,
                subtitleTrackId: pref.subtitleTrackId,
                subtitleLanguage: pref.subtitleLanguage,
                subtitleTitle: pref.subtitleTitle,
                updated: pref.updated
            )
            controller.applySavedPreference(subOnly)
            appliedSubtitleGuardBeforeTracks = true
            if !controller.subtitleTracks.isEmpty {
                appliedSubtitlePref = true
            }
        } else if !appliedSubtitlePref, !controller.subtitleTracks.isEmpty {
            let subOnly = PlaybackTrackPreference(
                subtitleDisabled: pref.subtitleDisabled,
                subtitleTrackId: pref.subtitleTrackId,
                subtitleLanguage: pref.subtitleLanguage,
                subtitleTitle: pref.subtitleTitle,
                updated: pref.updated
            )
            controller.applySavedPreference(subOnly)
            appliedSubtitlePref = true
        }
    }

    private func refreshNowPlayingInfo() {
        lastNowPlayingTime = controller.currentTime
        nowPlayingBridge.updateNowPlaying(
            title: currentTitle,
            subtitle: nil,
            duration: controller.duration,
            elapsed: controller.currentTime,
            rate: controller.playbackRate,
            isPlaying: controller.state.isPlaying,
            artworkData: cachedArtworkData,
            hasPrevious: hasPreviousEpisode,
            hasNext: hasNextEpisode
        )
    }

    private var playerWithOverlays: some View {
        playerInteractiveStage
            .overlay(alignment: .top) { osdOverlayView }
            .overlay(alignment: .topTrailing) {
                PersistentStatusOSDView(controller: controller, prefs: statusOSDPrefs)
                    .padding(.top, statusOSDTopOffset)
                    .padding(.trailing, 18)
            }
            .overlay(alignment: .topLeading) { statsHUDOverlayView }
            .overlay(alignment: .bottomTrailing) { skipIntroOverlayView }
            .overlay(alignment: .bottom) { subtitleErrorOverlayView }
            .overlay(alignment: .bottomTrailing) { upNextOverlayView }
    }

    private var playerWithSheets: some View {
        playerWithOverlays
            .sheet(isPresented: $showOnlineSubtitleSheet) { onlineSubtitleSheetContent }
            .sheet(isPresented: $showSubtitleBrowserSheet) {
                SubtitleBrowserSheet(controller: controller, onClose: { showSubtitleBrowserSheet = false })
            }
            .sheet(isPresented: $showCaptureAndExportSheet) {
                CaptureAndExportSheet(controller: controller, mediaTitle: currentTitle, onClose: { showCaptureAndExportSheet = false })
            }
            .sheet(isPresented: $showSceneBrowserSheet) {
                SceneBrowserSheet(controller: controller, onClose: { showSceneBrowserSheet = false })
            }
            #if !os(tvOS)
            .sheet(isPresented: $showCastSheet) {
                CastAndAirPlaySheet(controller: controller, title: currentTitle, onClose: { showCastSheet = false })
            }
            #endif
    }

    private var playerWithPlaybackObservers: some View {
        playerWithSheets
            .onChange(of: controller.loopMode) { _, mode in
                if mode != .none { cancelUpNext() }
            }
            .onChange(of: controller.abLoopB) { _, b in
                if b != nil { cancelUpNext() }
            }
            .onChange(of: controller.audioTracks) { _, _ in applyPendingPreferencesIfReady() }
            .onChange(of: controller.subtitleTracks) { _, _ in applyPendingPreferencesIfReady() }
            .onChange(of: controller.playbackRate) { _, _ in refreshNowPlayingInfo() }
            .onChange(of: controller.activeBackendType) { _, _ in
                applyPendingPreferencesIfReady()
                #if os(macOS)
                Task { await loadVideoInfo() }
                #endif
            }
            .onChange(of: controller.currentTime) { _, newTime in handleTimeChanged(newTime) }
            .onChange(of: controller.state) { _, newState in handleStateChanged(newState) }
            .onChange(of: controller.duration) { _, _ in refreshNowPlayingInfo() }
            .onChange(of: isMusicMode, initial: true) { _, active in
                onMusicModeChanged?(active)
            }
    }

    public var body: some View {
        playerWithPlaybackObservers
            #if !os(macOS)
            .onChange(of: isPlayerMinimizedToPiP) { _, minimized in
                if minimized {
                    showOnlineSubtitleSheet = false
                    showSubtitleBrowserSheet = false
                    showCaptureAndExportSheet = false
                    showSceneBrowserSheet = false
                    showCastSheet = false
                }
            }
            #endif
            #if os(iOS)
            .statusBarHidden(!isPlayerMinimizedToPiP)
            .persistentSystemOverlays(isPlayerMinimizedToPiP ? .automatic : .hidden)
            #endif
            .task(id: launchRequest?.id) {
                if let launchRequest {
                    await loadRequest(launchRequest)
                }
            }
            .task(id: activeHeartbeatToken) {
                await runProgressHeartbeat(token: activeHeartbeatToken)
            }
            .onDisappear { handleDisappear() }
    }

    private func triggerScreenshot(includeSubtitles: Bool? = nil) {
        Task { @MainActor in
            do {
                let res = try await controller.captureScreenshot(includeSubtitles: includeSubtitles)
                let badge = res.shortQualityBadge.map { "（\($0)）" } ?? ""
                let badgeEN = res.shortQualityBadge.map { " (\($0))" } ?? ""
                if res.copiedToClipboard {
                    showOSD(uiText("已无损截图\(badge)并复制到剪贴板", "Screenshot\(badgeEN) saved & copied"))
                } else {
                    showOSD(uiText("已截图\(badge)：\(res.fileURL.lastPathComponent)", "Saved\(badgeEN): \(res.fileURL.lastPathComponent)"))
                }
            } catch {
                showOSD(uiText("截图失败：\(error.localizedDescription)", "Screenshot failed: \(error.localizedDescription)"))
            }
        }
    }

    private func triggerAddBookmark() {
        let key = currentBookmarkKey
        guard !key.isEmpty else { return }
        let bm = bookmarkStore.add(mediaKey: key, timestamp: controller.currentTime)
        showOSD(uiText("已添加书签 \(PlaybackTimeFormatter.format(bm.timestamp))", "Bookmarked \(PlaybackTimeFormatter.format(bm.timestamp))"))
    }

    private func triggerSharePlay() {
        #if canImport(GroupActivities)
        let title = currentTitle
        let itemID = activeItemId
        let deepLink: String? = itemID.map {
            let encoded = $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0
            return "orbiray://title/\(encoded)"
        }
        Task { @MainActor in
            let msg = await OrbiraySharePlayManager.shared.startWatchTogether(
                title: title,
                itemID: itemID,
                deepLinkURL: deepLink
            )
            showOSD(msg)
        }
        #else
        showOSD(uiText("当前平台不支持 SharePlay", "SharePlay is not available on this platform"))
        #endif
    }

    @ViewBuilder
    private var playerBaseStage: some View {
        ZStack {
            #if os(macOS)
            MovableVideo(controller: controller, floating: floating)
                .overlay {
                    MacGestureCaptureView(
                        isEnabled: !isMusicMode && !macPopoverOrErrorActive && floating.panel == nil,
                        horizontalAction: MacScrollAction(rawValue: macHorizontalScrollRaw) ?? .seek,
                        verticalAction: MacScrollAction(rawValue: macVerticalScrollRaw) ?? .volume,
                        onSeekDelta: { delta in
                            controller.seekBy(delta: delta, exact: false)
                            showOSD(PlaybackTimeFormatter.formatDelta(delta))
                            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                        },
                        onVolumeDelta: { delta in
                            if controller.isMuted && delta < 0 {
                                showOSD(uiText("已静音", "Muted"))
                                return
                            }
                            let next = min(1, max(0, controller.volume + delta))
                            controller.setVolume(next)
                            showOSD("\(uiText("音量", "Volume")) \(Int((next * 100).rounded()))%")
                            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                        },
                        onZoomDelta: { delta in
                            guard controller.supportsMPVTuning else { return }
                            let z = controller.adjustVideoZoom(by: delta)
                            showOSD("\(uiText("缩放", "Zoom")) \(Int((pow(2.0, z) * 100).rounded()))%")
                        }
                    )
                    .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .contextMenu { macOSPlayerContextMenu }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            guard controller.tuning.projectionMode.isVRInteractive, !isMusicMode, !macPopoverOrErrorActive else { return }
                            let dx = value.translation.width - lastVRDragTranslation.width
                            let dy = value.translation.height - lastVRDragTranslation.height
                            let now = ProcessInfo.processInfo.systemUptime
                            if now - lastVRApplyUptime >= 0.05 || abs(dx) >= 12 || abs(dy) >= 12 {
                                lastVRDragTranslation = value.translation
                                lastVRApplyUptime = now
                                controller.adjustVRViewport(
                                    deltaYaw: -Double(dx) * 0.22,
                                    deltaPitch: Double(dy) * 0.18
                                )
                            }
                        }
                        .onEnded { _ in
                            lastVRDragTranslation = .zero
                        }
                )
                .onTapGesture(count: 2) {
                    singleClickTask?.cancel()
                    singleClickTask = nil
                    guard !macPopoverOrErrorActive, !isMusicMode else { return }
                    executeMouseClickAction(DesktopWindowPreferences.load().doubleClickAction, isDouble: true)
                }
                .onTapGesture(count: 1) {
                    singleClickTask?.cancel()
                    let delayMs = Int((min(0.32, max(0.22, NSEvent.doubleClickInterval * 0.65)) * 1000).rounded())
                    singleClickTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(delayMs))
                        guard !Task.isCancelled else { return }
                        if settingsVisible { settingsVisible = false; return }
                        if episodesVisible { episodesVisible = false; return }
                        if signalVisible { signalVisible = false; return }
                        executeMouseClickAction(DesktopWindowPreferences.load().singleClickAction, isDouble: false)
                    }
                }
            #else
            VideoPlayerSurfaceView(controller: controller).ignoresSafeArea()
            #endif

            if isMusicMode {
                Color.black.opacity(0.92).ignoresSafeArea()
                MusicModeView(
                    controller: controller,
                    title: currentTitle,
                    artworkData: cachedArtworkData,
                    onPrevious: hasPreviousEpisode ? { triggerPreviousEpisode() } : nil,
                    onNext: hasNextEpisode ? { triggerNextEpisode() } : nil,
                    onExitMusicMode: {
                        isMusicMode = false
                        userMusicModePreference = false
                    },
                    onClose: {
                        #if os(macOS)
                        dismissPlayback()
                        #else
                        onDismiss?()
                        #endif
                    }
                )
                .padding()
                .transition(.opacity)
            }

            if (controller.state == .loading || controller.state == .buffering), errorMessage == nil {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(controller.state == .loading ? uiText("正在加载…", "Loading…") : uiText("正在缓冲…", "Buffering…"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .colorScheme(.dark)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            #if os(macOS)
            PlaybackWindowObserver(
                sizing: playbackSize,
                onFullScreenChange: { enteringFullScreen in
                    isFullScreen = enteringFullScreen
                    hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: enteringFullScreen)
                }
            )
            .frame(width: 0, height: 0)

            if !isMusicMode {
            MacHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                isFullScreen: isFullScreen,
                mediaKey: currentBookmarkKey,
                settingsVisible: $settingsVisible,
                episodesVisible: $episodesVisible,
                onPictureInPicture: togglePictureInPicture,
                onToggleFullScreen: {
                    playbackSize.toggleFullScreen()
                },
                onLoadExternalSubtitle: {
                    openExternalSubtitlePanel()
                },
                onSearchOnlineSubtitle: onSearchOnlineSubtitles != nil ? {
                    settingsVisible = false
                    episodesVisible = false
                    showOnlineSubtitleSheet = true
                } : nil,
                onScreenshot: {
                    triggerScreenshot()
                },
                onToggleABLoop: {
                    showOSD(controller.cycleABLoop())
                },
                onAddBookmark: {
                    triggerAddBookmark()
                },
                onToggleMusicMode: {
                    isMusicMode.toggle()
                    userMusicModePreference = isMusicMode
                    showOSD(isMusicMode ? uiText("已进入音乐模式", "Music Mode") : uiText("已返回视频模式", "Video Mode"))
                },
                onOpenEditablePlaylist: actions?.openPlaylist,
                onOpenSubtitleBrowser: {
                    settingsVisible = false
                    showSubtitleBrowserSheet = true
                },
                onOpenCaptureTools: {
                    settingsVisible = false
                    showCaptureAndExportSheet = true
                },
                onOpenSceneBrowser: {
                    settingsVisible = false
                    showSceneBrowserSheet = true
                },
                onOpenCast: {
                    settingsVisible = false
                    episodesVisible = false
                    showCastSheet = true
                },
                onSharePlay: {
                    triggerSharePlay()
                }
            )
            }
            #elseif os(iOS)
            if !isMusicMode {
            IOSHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                mediaKey: currentBookmarkKey,
                onDismiss: onDismiss,
                onSearchOnlineSubtitle: onSearchOnlineSubtitles != nil ? {
                    showOnlineSubtitleSheet = true
                } : nil,
                onScreenshot: {
                    triggerScreenshot()
                },
                onToggleMusicMode: {
                    isMusicMode.toggle()
                    userMusicModePreference = isMusicMode
                },
                onOpenSubtitleBrowser: {
                    showSubtitleBrowserSheet = true
                },
                onOpenCaptureTools: {
                    showCaptureAndExportSheet = true
                },
                onOpenSceneBrowser: {
                    showSceneBrowserSheet = true
                },
                onOpenCast: {
                    showCastSheet = true
                },
                onSharePlay: {
                    triggerSharePlay()
                }
            )
            }
            #elseif os(tvOS)
            if !isMusicMode {
            let activeIntro: MediaSegment? = {
                guard upNextRemaining == nil,
                      errorMessage == nil,
                      let seg = controller.activeSegment(),
                      seg.kind == .intro,
                      dismissedIntroSegmentID != seg.id else { return nil }
                return seg
            }()
            TVHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                onDismiss: onDismiss,
                onSearchOnlineSubtitle: onSearchOnlineSubtitles != nil ? {
                    showOnlineSubtitleSheet = true
                } : nil,
                onOpenSubtitleBrowser: {
                    showSubtitleBrowserSheet = true
                },
                isUpNextVisible: upNextRemaining != nil,
                skipIntroSegment: activeIntro,
                onSkipIntro: activeIntro.map { seg in
                    {
                        dismissedIntroSegmentID = seg.id
                        controller.seek(to: seg.endTime, exact: true)
                        showOSD(uiText("已跳过片头", "Skipped Intro"))
                    }
                },
                onDismissSkipIntro: activeIntro.map { seg in
                    {
                        dismissedIntroSegmentID = seg.id
                    }
                },
                onSharePlay: {
                    triggerSharePlay()
                }
            )
            }
            #endif

            if let errorMessage {
                #if os(macOS)
                if let actions {
                    Color.black.opacity(0.8)
                    PlaybackFailure(message: errorMessage, standalone: actions.standalone,
                        retry: actions.retry, close: dismissPlayback)
                }
                #else
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.yellow)
                    Text(errorMessage)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding()
                #endif
            }
        }
        .background(Color.black)
    }

    #if os(macOS)
    @ViewBuilder
    private var macOSTopBarOverlay: some View {
        if !isMusicMode, floating.panel == nil, (hudVisibility.isVisible || pointerAtTop || signalVisible), onDismiss != nil, errorMessage == nil {
            VStack(alignment: .trailing, spacing: 6) {
                HStack {
                    if actions?.standalone != true {
                        Button(action: dismissPlayback) {
                            Label(uiText("返回媒体库"), systemImage: "chevron.left")
                        }
                    }
                    Spacer()
                    Button { signalVisible.toggle() } label: { Image(systemName: "info.circle") }
                        .onHover { hovering in
                            let hint = uiText("播放信号、解码与画质调校", "Playback Signal, Decoding & Video")
                            if hovering { topBarHoverHint = hint }
                            else if topBarHoverHint == hint { topBarHoverHint = nil }
                        }
                        .popover(isPresented: $signalVisible) {
                            SignalPanel(controller: controller, mediaDirectoryURL: currentMediaDirectoryURL)
                        }
                    Menu {
                        Picker(uiText("窗口置顶"), selection: $pinMode) {
                            ForEach(PinMode.allCases, id: \.self) { mode in Text(uiText(mode.rawValue)).tag(mode) }
                        }.pickerStyle(.inline)
                    } label: {
                        Image(systemName: pinMode == .off ? "pin" : "pin.fill")
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .onHover { hovering in
                        let hint = uiText("窗口置顶 · ") + uiText(pinMode.rawValue)
                        if hovering { topBarHoverHint = hint }
                        else if topBarHoverHint?.hasPrefix(uiText("窗口置顶")) == true { topBarHoverHint = nil }
                    }
                    Menu {
                        Toggle(uiText("锁定视频比例"), isOn: $aspectLocked)
                        Divider()
                        Button(uiText("适应屏幕")) { playbackSize.resize(video: videoSize, scale: nil) }
                        ForEach([0.5, 1.0, 2.0], id: \.self) { scale in
                            Button(scale == 1 ? uiText("原始尺寸") : scale == 2 ? uiText("两倍尺寸") : uiText("半尺寸")) {
                                playbackSize.resize(video: videoSize, scale: scale)
                            }
                        }
                    } label: {
                        Label(uiText("窗口大小"), systemImage: "aspectratio")
                    }
                    .fixedSize()
                    .disabled(isFullScreen || videoSize == .zero)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.black.opacity(0.45), in: Capsule())
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.7))
                .colorScheme(.dark)

                if let hint = topBarHoverHint, !signalVisible {
                    Text(hint)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.68), in: Capsule())
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                        .shadow(color: .black.opacity(0.32), radius: 8, y: 3)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.14), value: topBarHoverHint)
            .padding(.horizontal, 16).padding(.top, isFullScreen ? 20 : 42)
            .transition(.opacity)
        }
    }

    private var macPopoverOrErrorActive: Bool {
        signalVisible || settingsVisible || episodesVisible || errorMessage != nil
    }

    private func syncMacChromeVisibility() {
        let shouldShow = isMusicMode || hudVisibility.isVisible || pointerAtTop || macPopoverOrErrorActive
        playbackSize.setTrafficLightsVisible(shouldShow)
        if shouldShow || !controller.state.isPlaying {
            NSCursor.setHiddenUntilMouseMoves(false)
        } else if playbackSize.host?.isKeyWindow == true {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    private var playerInteractiveStage: some View {
        playerBaseStage
            .overlay {
                if actions?.standalone == true && floating.panel != nil {
                    ZStack {
                        Color.black
                        Button(uiText("返回播放器"), systemImage: "pip.exit") { floating.end() }
                    }
                }
            }
            .overlay(alignment: .topLeading) { macOSTopBarOverlay }
            .onChange(of: signalVisible) { _, visible in
                hudVisibility.setInteractionLocked(visible, reason: "signalPanel")
                syncMacChromeVisibility()
                if !visible {
                    hudVisibility.scheduleAutoHide(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                }
            }
            .onChange(of: settingsVisible) { _, _ in syncMacChromeVisibility() }
            .onChange(of: episodesVisible) { _, _ in syncMacChromeVisibility() }
            .onChange(of: errorMessage) { _, msg in
                if msg != nil {
                    playbackSize.restoreTrafficLightsImmediately()
                    NSCursor.setHiddenUntilMouseMoves(false)
                }
            }
            .onChange(of: hudVisibility.isVisible) { _, _ in syncMacChromeVisibility() }
            .onChange(of: pointerAtTop) { _, _ in syncMacChromeVisibility() }
            .onChange(of: isMusicMode) { _, active in
                if active {
                    settingsVisible = false
                    episodesVisible = false
                }
                syncMacChromeVisibility()
            }
            .onReceive(NotificationCenter.default.publisher(for: .videoStarted)) { event in
                if let other = event.object as? PlayerSessionController, other !== controller, controller.state.isPlaying {
                    controller.pause()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .bossKeyTriggered)) { _ in
                let wasEmbeddedPiP = (floating.panel != nil && playbackSize.libraryOverlay != nil)
                controller.pause()
                controller.setMuted(true)
                floating.end(returnToPlayer: false)
                NSCursor.setHiddenUntilMouseMoves(false)
                if wasEmbeddedPiP {
                    dismissPlayback()
                }
            }
            .onChange(of: controller.tuning.projectionMode) { _, mode in
                playbackSize.host?.isMovableByWindowBackground = !mode.isVRInteractive
            }
            .onChange(of: playbackSize.hostAttachedToken) { _, _ in
                floating.onReturnToPlayer = { [weak playbackSize] in
                    applyDesktopWindowPreferences()
                    if let host = playbackSize?.host, playbackSize?.libraryOverlay == nil {
                        playbackSize?.setBorderlessMode(DesktopWindowPreferences.load().borderlessMode)
                        host.alphaValue = DesktopWindowPreferences.load().windowOpacity
                    }
                }
                applyDesktopWindowPreferences()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if let win = note.object as? NSWindow, win === playbackSize.host || win === floating.panel {
                    nowPlayingBridge.activateIfAttached()
                    pluginManager.activate(controller: controller)
                    syncMacChromeVisibility()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                if let win = note.object as? NSWindow, win === playbackSize.host {
                    NSCursor.setHiddenUntilMouseMoves(false)
                    playbackSize.setTrafficLightsVisible(true)
                }
            }
            .onChange(of: pinMode, initial: true) { _, newPin in
                updatePin()
                syncPinModeToDesktopPreferences(newPin)
            }
            .onChange(of: controller.state.isPlaying) { _, playing in
                updatePin()
                syncMacChromeVisibility()
                if playing {
                    nowPlayingBridge.activateIfAttached()
                    NotificationCenter.default.post(name: .videoStarted, object: controller)
                }
            }
            .onChange(of: aspectLocked) { _, locked in
                playbackSize.host?.applyPlaybackAspect(locked ? videoSize : nil)
                if locked, let host = playbackSize.host, let screen = host.screen {
                    playbackSize.resize(video: videoSize, scale: host.frame.width * screen.backingScaleFactor / videoSize.width)
                }
            }
            .onAppear {
                macOwnershipToken = playbackSize.claimPlayerOwnership()
                applyDesktopWindowPreferences()
                installMacEventMonitor()
            }
            .onDisappear { removeMacEventMonitor() }
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                case .ended:
                    pointerAtTop = false
                    hudVisibility.hideAfterMouseExit()
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                handleMacDrop(urls)
            }
    }

    private func installMacEventMonitor() {
        guard eventMonitor == nil else { return }
        playbackSize.host?.applyPlaybackAspect(nil)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown, .otherMouseUp]) { event in
            guard let window = event.window else { return event }
            if floating.panel != nil && window === playbackSize.host {
                if event.type == .keyDown {
                    if event.keyCode == 35,
                       event.modifierFlags.intersection([.command, .control, .shift, .option]) == [.command, .control] {
                        floating.end()
                        return nil
                    }
                    if KeyBindingStore.shared.match(chord: KeyChord.from(event: event))?.action == .bossKey {
                        triggerBossKey()
                        return nil
                    }
                }
                return event
            }
            let isChildPopover = (window.parent === playbackSize.host) && (settingsVisible || signalVisible || episodesVisible)
            guard window === playbackSize.host || window === floating.panel || isChildPopover,
                  window.isKeyWindow, window.attachedSheet == nil else { return event }
            if event.type == .otherMouseUp && event.buttonNumber == 2 && window === playbackSize.host {
                guard !macPopoverOrErrorActive, !isMusicMode else { return event }
                executeMouseClickAction(DesktopWindowPreferences.load().middleClickAction, isDouble: false)
                return nil
            }
            if event.type == .keyDown {
                guard !(window.firstResponder is NSTextView) else { return event }
                if isChildPopover && (window.firstResponder is NSControl) && event.keyCode != 53 {
                    return event
                }
                return handleKey(event) ? nil : event
            }
            if window === playbackSize.host {
                let top = event.locationInWindow.y > window.frame.height - 90
                if top != pointerAtTop { pointerAtTop = top }
            }
            return event
        }
    }

    private func removeMacEventMonitor() {
        hudVisibility.setInteractionLocked(false, reason: "signalPanel")
        hudVisibility.setInteractionLocked(false, reason: "macHUD")
        floating.end(returnToPlayer: false)
        if playbackSize.isCurrentPlayerOwner(macOwnershipToken) {
            NSCursor.setHiddenUntilMouseMoves(false)
            playbackSize.restoreTrafficLightsImmediately()
            playbackSize.host?.alphaValue = 1.0
            playbackSize.pin(false)
        }
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }

    private func handleMacDrop(_ urls: [URL]) -> Bool {
        guard let url = urls.first, url.isFileURL else { return false }
        if ["ass", "ssa", "srt", "vtt", "sub", "sup", "idx", "smi", "sami"].contains(url.pathExtension.lowercased()) {
            guard controller.currentMediaURL != nil else { return false }
            controller.loadExternalSubtitle(url: url)
        } else {
            controller.pause()
            actions?.open(url)
        }
        return true
    }
    #else
    private var playerInteractiveStage: some View {
        playerBaseStage
    }
    #endif

    @ViewBuilder
    private var osdOverlayView: some View {
        if let osdMessage {
            Text(osdMessage)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.7))
                .colorScheme(.dark)
                .padding(.top, 56)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var statsHUDOverlayView: some View {
        if showStatsHUD && errorMessage == nil {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(liveSignal.engine)  ·  \(liveSignal.decoding)")
                    .font(.caption.bold())
                if !liveSignal.resolution.isEmpty || !liveSignal.videoCodec.isEmpty {
                    Text([liveSignal.resolution, liveSignal.videoCodec, liveSignal.fps].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                Text("\(uiText("色彩", "Color")): \(liveSignal.source)")
                Text("\(uiText("音频", "Audio")): \(liveSignal.audio)")
                if let cache = liveSignal.cacheSeconds {
                    Text(String(format: "%@: %.1fs  ·  %@: %d", uiText("缓冲", "Buffer"), cache, uiText("丢帧", "Drops"), liveSignal.droppedFrames))
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.92))
            .padding(12)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 0.7))
            .padding(.leading, 18)
            .padding(.top, 88)
            .allowsHitTesting(false)
            .task(id: showStatsHUD) {
                while showStatsHUD && !Task.isCancelled {
                    liveSignal = await PlaybackSignal.read(controller)
                    try? await Task.sleep(for: .milliseconds(800))
                }
            }
        }
    }

    @ViewBuilder
    private var skipIntroOverlayView: some View {
        #if !os(tvOS)
        if !hudVisibility.isLocked,
           upNextRemaining == nil,
           let seg = controller.activeSegment(),
           seg.kind == .intro,
           dismissedIntroSegmentID != seg.id,
           errorMessage == nil {
            let bottomPad: CGFloat = hudVisibility.isVisible ? 120 : 40
            Button {
                dismissedIntroSegmentID = seg.id
                controller.seek(to: seg.endTime, exact: true)
                showOSD(uiText("已跳过片头", "Skipped Intro"))
            } label: {
                Label(uiText("跳过片头", "Skip Intro"), systemImage: "forward.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .colorScheme(.dark)
            .padding(.trailing, 24)
            .padding(.bottom, bottomPad)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
        #endif
    }

    @ViewBuilder
    private var subtitleErrorOverlayView: some View {
        if let message = controller.subtitleError {
            Text(message).font(.callout).foregroundStyle(.white)
                .padding(10).background(.black.opacity(0.8), in: Capsule()).padding(.bottom, 128)
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { controller.dismissSubtitleError() }
                }
        }
    }

    @ViewBuilder
    private var upNextOverlayView: some View {
        if !hudVisibility.isLocked, let remaining = upNextRemaining, let nextTitle = nextEpisodeDisplayTitle {
            #if os(tvOS)
            let bottomPad: CGFloat = 52
            #else
            let bottomPad: CGFloat = 118
            #endif
            UpNextOverlay(
                nextTitle: nextTitle,
                secondsRemaining: remaining,
                onPlayNow: { triggerNextEpisode() },
                onCancel: { cancelUpNext(dismissForCurrent: true) }
            )
            #if os(tvOS)
            .onPlayPauseCommand { controller.togglePlayPause() }
            #endif
            .padding(.trailing, 24)
            .padding(.bottom, bottomPad)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var onlineSubtitleSheetContent: some View {
        let sourceName = launchRequest?.title ?? currentTitle
        let parsedQuery = TMDBMetadataCacheService.extractSearchQuery(from: sourceName)
        let parsedSE = VideoFilenameMetadataParser.extractSeasonEpisode(from: sourceName)
        OnlineSubtitleSearchSheet(
            initialQuery: parsedQuery.title,
            season: parsedSE?.season,
            episode: parsedSE?.episode,
            onSearch: { query, s, e, langs in
                await onSearchOnlineSubtitles?(query, s, e, langs) ?? OnlineSubtitleSearchReport(results: [], message: uiText("在线字幕服务不可用"))
            },
            onDownloadAndLoad: { item in
                guard let downloader = onDownloadOnlineSubtitle else {
                    return uiText("在线字幕下载不可用")
                }
                let capturedToken = playbackMediaToken
                let capturedURL = controller.currentMediaURL
                do {
                    let key = activeItemId ?? launchRequest?.url.absoluteString ?? sourceName
                    let localURL = try await downloader(item, key)
                    // 切片或退出后晚到的字幕绝对不能错挂到新片或已停止的播放器上。
                    guard !Task.isCancelled,
                          isViewActive,
                          playbackMediaToken == capturedToken,
                          controller.currentMediaURL == capturedURL,
                          controller.state != .idle else {
                        return nil
                    }
                    controller.loadExternalSubtitle(url: localURL)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            onClose: { showOnlineSubtitleSheet = false }
        )
    }

    private func handleTimeChanged(_ newTime: Double) {
        let inOutro = controller.activeSegment(at: newTime)?.kind == .outro
        let nearEnd = controller.duration > 15 && newTime >= controller.duration - 15
        if upNextRemaining != nil {
            let steppedBackward = newTime + 0.5 < lastObservedMediaTime
            if steppedBackward {
                // 回拖取消倒计时并抑制片尾内立即重弹，拖离片尾后再复位
                cancelUpNext(dismissForCurrent: inOutro || nearEnd)
            } else if !inOutro && !nearEnd && controller.state != .ended {
                cancelUpNext()
            }
        } else {
            if upNextDismissed && !inOutro && (controller.duration <= 0 || newTime < controller.duration - 25) {
                upNextDismissed = false
            }
            if controller.state.isPlaying && canAutoPlayNextEpisode && !upNextDismissed {
                if inOutro {
                    startUpNextCountdownIfAvailable(allowWhilePlaying: true)
                } else if controller.duration > 180 && (controller.duration - newTime) <= 12 && (controller.duration - newTime) > 1 {
                    startUpNextCountdownIfAvailable(allowWhilePlaying: true)
                }
            }
        }
        lastObservedMediaTime = newTime
        if abs(newTime - lastNowPlayingTime) >= 2.0 {
            refreshNowPlayingInfo()
        }
    }

    private func handleStateChanged(_ newState: PlayerState) {
        guard isViewActive else { return }
        if newState == .playing {
            errorMessage = nil
            if reportedPlaybackStartForToken != playbackMediaToken,
               let itemId = activeItemId,
               activeMediaURL == nil || controller.currentMediaURL == activeMediaURL {
                reportedPlaybackStartForToken = playbackMediaToken
                onPlaybackStarted?(itemId, controller.currentTime, controller.duration, activeSourceKey, activeRelativePath)
            }
            #if canImport(GroupActivities)
            OrbiraySharePlayManager.shared.broadcastStateIfNeeded(
                isPlaying: true,
                position: controller.currentTime,
                rate: controller.playbackRate
            )
            #endif
        } else if newState == .buffering || newState == .loading {
            cancelUpNext()
        } else if newState == .paused {
            cancelUpNext()
            persistCurrentProgressIfNeeded(isPaused: true, isStopped: false)
            #if canImport(GroupActivities)
            OrbiraySharePlayManager.shared.broadcastStateIfNeeded(
                isPlaying: false,
                position: controller.currentTime,
                rate: controller.playbackRate
            )
            #endif
        } else if newState == .ended {
            // 单集循环、A-B 循环或单句复读处于生效状态时，AVPlayer 到达 EOF 会立即重播，绝不可上报停止或触发播完关窗/退出/熄屏。
            let willAutoRepeatCurrent = controller.loopMode == .single
                || (controller.abLoopA != nil && controller.abLoopB != nil)
                || controller.sentenceRepeatCue != nil
            if willAutoRepeatCurrent {
                refreshNowPlayingInfo()
                return
            }
            persistCurrentProgressIfNeeded(isPaused: true, isStopped: true)
            if controller.loopMode == .playlist || controller.loopMode == .shuffle {
                #if os(macOS)
                if actions?.advanceForLoopMode?(controller.loopMode) == true {
                    refreshNowPlayingInfo()
                    return
                }
                #else
                if playerQueue.labels.count > 1 {
                    let nextIdx: Int?
                    if controller.loopMode == .shuffle {
                        nextIdx = playerQueue.labels.indices.filter { $0 != playerQueue.selected }.randomElement()
                    } else {
                        nextIdx = (playerQueue.selected + 1) % playerQueue.labels.count
                    }
                    if let nextIdx {
                        playerQueue.select(nextIdx)
                        refreshNowPlayingInfo()
                        return
                    }
                }
                #endif
            }
            startUpNextCountdownIfAvailable()
            if upNextRemaining == nil {
                performPostPlaybackActionIfConfigured()
            }
        } else if case .failed(let message) = newState {
            cancelUpNext()
            #if os(macOS)
            floating.end()
            #endif
            let issue = StreamIssues.shared.issue(for: controller.currentMediaURL) ?? PlaybackIssue.classify(message)
            errorMessage = issue?.text(english: AppLanguage.english) ?? message
        }
        refreshNowPlayingInfo()
    }

    private func handleDisappear() {
        isViewActive = false
        singleClickTask?.cancel()
        osdTask?.cancel()
        activeHeartbeatToken = nil
        showOnlineSubtitleSheet = false
        showCastSheet = false
        cancelUpNext()
        #if canImport(GroupActivities)
        OrbiraySharePlayManager.shared.detach(controller: controller)
        #endif
        #if os(iOS)
        ExternalDisplayCoordinator.shared.detach(controller: controller)
        #endif
        pluginManager.detach(controller: controller)
        nowPlayingBridge.detach()
        controller.onPreferenceChanged = nil
        controller.pause()
        persistCurrentProgressIfNeeded(isPaused: true, isStopped: true)
        playbackMediaToken = UUID()
        activeItemId = nil
        activeMediaURL = nil
        activeSourceKey = nil
        activeRelativePath = nil
        controller.stop()
        if let sessionId = activePlaybackSessionId {
            activePlaybackSessionId = nil
            let release = onReleaseSession
            Task {
                await release?(sessionId)
            }
        }
    }

    #if os(macOS)
    private func updatePin() {
        playbackSize.pin(pinMode == .always || (pinMode == .playing && controller.state.isPlaying))
    }

    private func togglePictureInPicture() {
        NSCursor.setHiddenUntilMouseMoves(false)
        if floating.panel != nil { floating.end() }
        else {
            settingsVisible = false
            episodesVisible = false
            floating.show(controller, size: videoSize, sizing: playbackSize, close: dismissPlayback)
        }
    }

    private func dismissPlayback() {
        NSCursor.setHiddenUntilMouseMoves(false)
        playbackSize.markClosingPlayback()
        controller.pause()
        onDismiss?()
    }

    @MainActor private func loadVideoInfo() async {
        for _ in 0..<60 {
            guard !Task.isCancelled else { return }
            let size = controller.activeBackendType == .mpv
                ? controller.mpvBackend.driver.queryPresentationSize()
                : controller.avBackend.avPlayer.currentItem?.presentationSize
            if let size, size.width > 0, size.height > 0 {
                videoSize = size
                if autoResizeWindowToVideo && !isFullScreen && !isMusicMode && floating.panel == nil && actions?.standalone == true {
                    playbackSize.resize(video: size, scale: 1.0)
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard !Task.isCancelled else { return }
        if controller.activeBackendType == .mpv,
           let driver = controller.mpvBackend.driver as? DynamicLibMPVDriver,
           let count = driver.queryStringProperty("chapters").flatMap(Int.init) {
            chapterTimes = (0..<max(0, min(count, 10000))).compactMap {
                driver.queryStringProperty("chapter-list/\($0)/time").flatMap(Double.init)
            }
        } else if let asset = controller.avBackend.avPlayer.currentItem?.asset,
                  let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages) {
            chapterTimes = groups.map { $0.timeRange.start.seconds }.filter(\.isFinite)
        }
    }

    @ViewBuilder
    private var macOSPlayerContextMenu: some View {
        Button(controller.state.isPlaying ? uiText("暂停", "Pause") : uiText("播放", "Play")) {
            controller.togglePlayPause()
        }
        Divider()
        Menu(uiText("截屏与采集导出", "Screenshot & Export")) {
            Button(uiText("无损截屏（含字幕）", "Lossless Screenshot (with Subtitles)")) { triggerScreenshot(includeSubtitles: true) }
            Button(uiText("无损截屏（纯画面）", "Lossless Screenshot (Video Only)")) { triggerScreenshot(includeSubtitles: false) }
            Divider()
            Button(controller.isContinuousScreenshotActive
                   ? uiText("停止连续截屏（已拍 \(controller.continuousScreenshotCount) 张）", "Stop Continuous Capture")
                   : uiText("开始连续定时截屏 (每 2s)", "Start Continuous Capture (2s)")) {
                if controller.isContinuousScreenshotActive {
                    controller.stopContinuousScreenshot()
                    showOSD(uiText("已停止连拍（共 \(controller.continuousScreenshotCount) 张）", "Burst stopped"))
                } else {
                    controller.startContinuousScreenshot(intervalSeconds: 2.0)
                    showOSD(uiText("已开始连续无损截屏", "Continuous capture started"))
                }
            }
            Button(uiText("故事板拼图 / 裁剪 MP4 / 音频 / GIF…", "Storyboard / Trim / Audio / GIF…")) {
                showCaptureAndExportSheet = true
            }
            Button(uiText("全片场景缩略图浏览…", "Scene Browser…")) {
                showSceneBrowserSheet = true
            }
        }
        Menu(uiText("字幕工具", "Subtitle Tools")) {
            Button(uiText("字幕浏览器 / 双语翻译 / 语音转字幕…", "Subtitle Browser / Translate / Speech…")) {
                showSubtitleBrowserSheet = true
            }
            Button(uiText("上一句字幕", "Previous Subtitle Line")) { _ = controller.seekSubtitle(delta: -1) }
            Button(uiText("下一句字幕", "Next Subtitle Line")) { _ = controller.seekSubtitle(delta: 1) }
            Button(controller.sentenceRepeatCue != nil ? uiText("停止单句复读", "Stop Sentence Repeat") : uiText("单句字幕复读", "Repeat Current Sentence")) {
                if let cue = controller.toggleSentenceRepeat() {
                    showOSD(uiText("单句复读：\(cue.text.prefix(24))", "Looping line"))
                } else {
                    showOSD(uiText("已关闭单句复读", "Line repeat off"))
                }
            }
        }
        Button(controller.abLoopA == nil
               ? uiText("A-B 循环：设起点 A", "A-B Loop: Set Point A")
               : (controller.abLoopB == nil ? uiText("A-B 循环：设终点 B", "A-B Loop: Set Point B") : uiText("清除 A-B 循环", "Clear A-B Loop"))) {
            showOSD(controller.cycleABLoop())
        }
        Menu(uiText("循环模式", "Loop Mode")) {
            ForEach(PlaybackLoopMode.allCases) { mode in
                Button {
                    controller.setLoopMode(mode)
                    showOSD(mode.displayName)
                } label: {
                    if controller.loopMode == mode { Label(mode.displayName, systemImage: "checkmark") }
                    else { Text(mode.displayName) }
                }
            }
        }
        Divider()
        Menu(uiText("播放倍速", "Speed")) {
            ForEach(PlaybackTimeFormatter.standardRates, id: \.self) { rate in
                Button {
                    controller.setRate(rate)
                    showOSD("\(uiText("倍速", "Speed")) \(PlaybackTimeFormatter.formatRate(rate))")
                } label: {
                    let label = PlaybackTimeFormatter.formatRate(rate)
                    if abs(controller.playbackRate - rate) < 0.01 { Label(label, systemImage: "checkmark") }
                    else { Text(label) }
                }
            }
        }
        Menu(uiText("音轨", "Audio Tracks")) {
            ForEach(controller.audioTracks) { track in
                Button {
                    controller.selectAudioTrack(id: track.id)
                } label: {
                    let label = MediaTrackFormatter.displayTitle(for: track)
                    if track.isSelected { Label(label, systemImage: "checkmark") }
                    else { Text(label) }
                }
            }
        }
        Menu(uiText("字幕", "Subtitles")) {
            Button {
                controller.selectSubtitleTrack(id: -1)
            } label: {
                if controller.subtitleTracks.allSatisfy({ !$0.isSelected }) { Label(uiText("关闭字幕", "Off"), systemImage: "checkmark") }
                else { Text(uiText("关闭字幕", "Off")) }
            }
            ForEach(controller.subtitleTracks) { track in
                Button {
                    controller.selectSubtitleTrack(id: track.id)
                } label: {
                    let label = MediaTrackFormatter.displayTitle(for: track)
                    if track.isSelected { Label(label, systemImage: "checkmark") }
                    else { Text(label) }
                }
            }
            Divider()
            Button(uiText("加载外挂字幕…", "Load External Subtitle…")) { openExternalSubtitlePanel() }
            if onSearchOnlineSubtitles != nil {
                Button(uiText("在线搜索字幕…", "Search Online Subtitles…")) { showOnlineSubtitleSheet = true }
            }
        }
        Menu(uiText("画面与几何", "Video & Geometry")) {
            ForEach(VideoAspectMode.allCases) { mode in
                Button {
                    controller.setVideoAspectMode(mode)
                    showOSD(mode.displayName)
                } label: {
                    if controller.videoAspectMode == mode { Label(mode.displayName, systemImage: "checkmark") }
                    else { Text(mode.displayName) }
                }
            }
            if controller.supportsMPVTuning {
                Divider()
                Button(uiText("顺时针旋转 90°", "Rotate 90° CW")) {
                    let deg = controller.rotateVideoClockwise()
                    showOSD(uiText("旋转 \(deg)°", "Rotated \(deg)°"))
                }
                Button(uiText("水平镜像翻转", "Flip Horizontally")) { _ = controller.toggleFlipHorizontal() }
                Button(uiText("垂直镜像翻转", "Flip Vertically")) { _ = controller.toggleFlipVertical() }
                Button(uiText("重置画面几何", "Reset Geometry")) { controller.resetVideoGeometry() }
            }
        }
        Menu(uiText("时间书签", "Bookmarks")) {
            Button(uiText("添加当前时刻书签 (⌘B)", "Add Bookmark Now (⌘B)")) { triggerAddBookmark() }
            let items = currentBookmarkKey.isEmpty ? [] : bookmarkStore.bookmarks(for: currentBookmarkKey)
            if !items.isEmpty {
                Divider()
                ForEach(items) { bm in
                    Button("\(PlaybackTimeFormatter.format(bm.timestamp)) · \(bm.label)") {
                        controller.seek(to: bm.timestamp, exact: true)
                    }
                }
            }
        }
        Divider()
        Button(isMusicMode ? uiText("退出音乐模式", "Exit Music Mode") : uiText("音乐迷你模式", "Music Mode")) {
            isMusicMode.toggle()
            userMusicModePreference = isMusicMode
        }
        if let openPl = actions?.openPlaylist {
            Button(uiText("播放列表", "Playlist"), action: openPl)
        }
        Button(uiText("画中画", "Picture in Picture")) { togglePictureInPicture() }
        Menu(uiText("窗口与效率控制", "Window & Controls")) {
            Menu(uiText("窗口置顶", "Float on Top")) {
                ForEach(PinMode.allCases, id: \.self) { mode in
                    Button {
                        pinMode = mode
                    } label: {
                        if pinMode == mode { Label(uiText(mode.rawValue), systemImage: "checkmark") }
                        else { Text(uiText(mode.rawValue)) }
                    }
                }
            }
            Menu(uiText("窗口不透明度", "Window Opacity")) {
                ForEach([1.0, 0.85, 0.7, 0.5, 0.35], id: \.self) { alpha in
                    Button("\(Int((alpha * 100).rounded()))%") {
                        desktopWindowPrefs.windowOpacity = alpha
                        desktopWindowPrefs.save()
                        playbackSize.host?.alphaValue = alpha
                    }
                }
            }
            Button(desktopWindowPrefs.borderlessMode ? uiText("恢复窗口边框", "Restore Window Chrome") : uiText("无边框精简窗口", "Borderless Window")) {
                desktopWindowPrefs.borderlessMode.toggle()
                desktopWindowPrefs.save()
                applyDesktopWindowPreferences()
            }
            Button(statusOSDPrefs.enabled ? uiText("关闭常驻状态 OSD", "Hide Persistent Status OSD") : uiText("开启常驻状态 OSD（时钟/电量）", "Show Persistent Status OSD")) {
                statusOSDPrefs.enabled.toggle()
                statusOSDPrefs.save()
            }
            Divider()
            Button(uiText("老板键（立即静音并隐藏）", "Boss Key (Mute & Hide)")) {
                triggerBossKey()
            }
        }
        Button(showStatsHUD ? uiText("隐藏播放统计", "Hide Stats") : uiText("显示播放统计", "Show Stats")) {
            showStatsHUD.toggle()
        }
        if !pluginManager.menuActions.isEmpty {
            Divider()
            Menu(uiText("插件", "Plugins")) {
                ForEach(pluginManager.menuActions) { act in
                    Button("\(act.pluginName): \(act.title)") {
                        pluginManager.invokeMenuAction(id: act.id)
                    }
                }
            }
        }
    }

    private func executeBoundAction(_ entry: KeyBindingEntry, isRepeat: Bool) -> Bool {
        let seekPrefs = SeekStepPreferences.load()
        switch entry.action {
        case .playPause:
            if !isRepeat {
                controller.togglePlayPause()
                showOSD(controller.state.isPlaying ? uiText("播放", "Play") : uiText("暂停", "Pause"))
            }
        case .seekBackward:
            let step = seekPrefs.shortSeconds
            controller.seekBy(delta: -step, exact: !seekPrefs.preferKeyframeSeek)
            showOSD(PlaybackTimeFormatter.formatDelta(-step))
        case .seekForward:
            let step = seekPrefs.shortSeconds
            controller.seekBy(delta: step, exact: !seekPrefs.preferKeyframeSeek)
            showOSD(PlaybackTimeFormatter.formatDelta(step))
        case .seekBackwardLarge:
            let step = seekPrefs.longSeconds
            controller.seekBy(delta: -step, exact: !seekPrefs.preferKeyframeSeek)
            showOSD(PlaybackTimeFormatter.formatDelta(-step))
        case .seekForwardLarge:
            let step = seekPrefs.longSeconds
            controller.seekBy(delta: step, exact: !seekPrefs.preferKeyframeSeek)
            showOSD(PlaybackTimeFormatter.formatDelta(step))
        case .seekBackwardExtra:
            let step = seekPrefs.extraLongSeconds
            controller.seekBy(delta: -step, exact: !seekPrefs.preferKeyframeSeek)
            showOSD(PlaybackTimeFormatter.formatDelta(-step))
        case .seekForwardExtra:
            let step = seekPrefs.extraLongSeconds
            controller.seekBy(delta: step, exact: !seekPrefs.preferKeyframeSeek)
            showOSD(PlaybackTimeFormatter.formatDelta(step))
        case .previousItem:
            if !isRepeat { actions?.move(-1) }
        case .nextItem:
            if !isRepeat { actions?.move(1) }
        case .previousChapter:
            if let c = controller.previousChapter() {
                showOSD(c.title)
            } else if let t = chapterTimes.last(where: { $0 < controller.currentTime - 3.0 }) {
                controller.seek(to: t, exact: true)
            }
        case .nextChapter:
            if let c = controller.nextChapter() {
                showOSD(c.title)
            } else if let t = chapterTimes.first(where: { $0 > controller.currentTime + 0.5 }) {
                controller.seek(to: t, exact: true)
            }
        case .volumeUp:
            let nextVol = min(1, max(0, controller.volume + 0.05))
            controller.setVolume(nextVol)
            showOSD("\(uiText("音量", "Volume")) \(Int((nextVol * 100).rounded()))%")
        case .volumeDown:
            if controller.isMuted {
                showOSD(uiText("已静音", "Muted"))
            } else {
                let nextVol = min(1, max(0, controller.volume - 0.05))
                controller.setVolume(nextVol)
                showOSD("\(uiText("音量", "Volume")) \(Int((nextVol * 100).rounded()))%")
            }
        case .toggleMute:
            controller.toggleMute()
            showOSD(controller.isMuted ? uiText("已静音", "Muted") : "\(uiText("音量", "Volume")) \(Int((controller.volume * 100).rounded()))%")
        case .toggleFullscreen:
            guard !isRepeat else { return true }
            floating.end()
            playbackSize.toggleFullScreen()
        case .togglePiP:
            if !isRepeat { togglePictureInPicture() }
        case .speedUp:
            let step = max(0.05, seekPrefs.speedStep)
            let nextRate = min(8.0, max(0.25, ((controller.playbackRate + step) * 20).rounded() / 20))
            controller.setRate(nextRate)
            showOSD("\(uiText("倍速", "Speed")) \(PlaybackTimeFormatter.formatRate(nextRate))")
        case .speedDown:
            let step = max(0.05, seekPrefs.speedStep)
            let nextRate = min(8.0, max(0.25, ((controller.playbackRate - step) * 20).rounded() / 20))
            controller.setRate(nextRate)
            showOSD("\(uiText("倍速", "Speed")) \(PlaybackTimeFormatter.formatRate(nextRate))")
        case .speedReset:
            controller.setRate(1)
            showOSD("\(uiText("倍速", "Speed")) 1x")
        case .cycleAudio:
            let tracks = controller.audioTracks
            guard !tracks.isEmpty else { return true }
            let next = ((tracks.firstIndex(where: \.isSelected) ?? -1) + 1) % tracks.count
            controller.selectAudioTrack(id: tracks[next].id)
            showOSD("\(uiText("音轨", "Audio")): \(MediaTrackFormatter.displayTitle(for: tracks[next]))")
        case .cycleSubtitle:
            let tracks = controller.subtitleTracks
            guard !tracks.isEmpty else { return true }
            if let currentIdx = tracks.firstIndex(where: \.isSelected) {
                if currentIdx + 1 < tracks.count {
                    controller.selectSubtitleTrack(id: tracks[currentIdx + 1].id)
                    showOSD("\(uiText("字幕", "Subtitles")): \(MediaTrackFormatter.displayTitle(for: tracks[currentIdx + 1]))")
                } else {
                    controller.selectSubtitleTrack(id: -1)
                    showOSD("\(uiText("字幕", "Subtitles")): \(uiText("关闭", "Off"))")
                }
            } else {
                controller.selectSubtitleTrack(id: tracks[0].id)
                showOSD("\(uiText("字幕", "Subtitles")): \(MediaTrackFormatter.displayTitle(for: tracks[0]))")
            }
        case .toggleSubtitle:
            if let current = controller.subtitleTracks.first(where: \.isSelected) {
                subtitleID = current.id
                controller.selectSubtitleTrack(id: -1)
                showOSD("\(uiText("字幕", "Subtitles")): \(uiText("关闭", "Off"))")
            } else {
                let candidateID = subtitleID.flatMap { id in
                    controller.subtitleTracks.contains(where: { $0.id == id }) ? id : nil
                } ?? controller.subtitleTracks.first?.id
                if let id = candidateID {
                    controller.selectSubtitleTrack(id: id)
                    if let t = controller.subtitleTracks.first(where: { $0.id == id }) {
                        showOSD("\(uiText("字幕", "Subtitles")): \(MediaTrackFormatter.displayTitle(for: t))")
                    }
                }
            }
        case .cycleAspect:
            controller.cycleVideoAspectMode()
            showOSD("\(uiText("画面比例", "Aspect")): \(controller.videoAspectMode.displayName)")
        case .toggleStats:
            if !isRepeat { showStatsHUD.toggle() }
        case .subDelayMinus:
            if controller.supportsDelayAdjustment {
                controller.setSubtitleDelay(controller.subtitleDelay - 0.1)
                showOSD(String(format: "%@ %+.1fs", uiText("字幕延迟", "Sub Delay"), controller.subtitleDelay))
            }
        case .subDelayPlus:
            if controller.supportsDelayAdjustment {
                controller.setSubtitleDelay(controller.subtitleDelay + 0.1)
                showOSD(String(format: "%@ %+.1fs", uiText("字幕延迟", "Sub Delay"), controller.subtitleDelay))
            }
        case .frameBack:
            controller.frameBackStep()
        case .frameStep:
            controller.frameStep()
        case .screenshot:
            if !isRepeat { triggerScreenshot(includeSubtitles: true) }
        case .screenshotVideoOnly:
            if !isRepeat { triggerScreenshot(includeSubtitles: false) }
        case .cycleABLoop:
            if !isRepeat { showOSD(controller.cycleABLoop()) }
        case .cycleLoopMode:
            if !isRepeat { showOSD(controller.cycleLoopMode().displayName) }
        case .rotateCW:
            if !isRepeat, controller.supportsMPVTuning {
                let deg = controller.rotateVideoClockwise()
                showOSD(uiText("旋转 \(deg)°", "Rotated \(deg)°"))
            }
        case .toggleMusicMode:
            if !isRepeat {
                isMusicMode.toggle()
                userMusicModePreference = isMusicMode
                showOSD(isMusicMode ? uiText("已进入音乐模式", "Music Mode") : uiText("已返回视频模式", "Video Mode"))
            }
        case .addBookmark:
            if !isRepeat { triggerAddBookmark() }
        case .openSettings:
            guard !isMusicMode else { return true }
            floating.end()
            settingsVisible.toggle()
        case .openPlaylist:
            if !isRepeat { actions?.openPlaylist?() }
        case .previousSubtitleCue:
            if controller.seekSubtitle(delta: -1) {
                showOSD(uiText("上一句字幕", "Previous Subtitle"))
            }
        case .nextSubtitleCue:
            if controller.seekSubtitle(delta: 1) {
                showOSD(uiText("下一句字幕", "Next Subtitle"))
            }
        case .toggleSentenceRepeat:
            if !isRepeat {
                if let cue = controller.toggleSentenceRepeat() {
                    showOSD(uiText("单句复读：\(cue.text.prefix(20))", "Repeat: \(cue.text.prefix(20))"))
                } else {
                    showOSD(uiText("已关闭单句复读", "Sentence Repeat Off"))
                }
            }
        case .toggleSubtitleBrowser:
            if !isRepeat { showSubtitleBrowserSheet.toggle() }
        case .toggleContinuousScreenshot:
            if !isRepeat {
                if controller.isContinuousScreenshotActive {
                    controller.stopContinuousScreenshot()
                    showOSD(uiText("已停止连拍", "Burst Capture Off"))
                } else {
                    controller.startContinuousScreenshot(intervalSeconds: 2.0)
                    showOSD(uiText("已开启连续无损截屏", "Burst Capture On"))
                }
            }
        case .generateStoryboard:
            if !isRepeat { showCaptureAndExportSheet = true }
        case .cycleAlwaysOnTop:
            if !isRepeat {
                let all = PinMode.allCases
                let nextIdx = ((all.firstIndex(of: pinMode) ?? 0) + 1) % all.count
                pinMode = all[nextIdx]
                showOSD(uiText("窗口置顶：\(pinMode.rawValue)", "On Top: \(pinMode.rawValue)"))
            }
        case .bossKey:
            if !isRepeat { triggerBossKey() }
        case .toggleMotionInterpolation:
            if !isRepeat, controller.supportsMPVTuning {
                let nextVal = !controller.tuning.motionInterpolation
                _ = controller.setMotionInterpolation(nextVal)
                showOSD(nextVal ? uiText("帧率平滑补帧：开启", "Motion Interpolation: On") : uiText("帧率平滑补帧：关闭", "Motion Interpolation: Off"))
            }
        case .customMPVCommand:
            if !isRepeat, let raw = entry.customCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let parts = raw.split(separator: " ").map(String.init)
                if controller.executeMPVCommand(parts) {
                    showOSD(raw)
                }
            }
        }
        hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
        return true
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 {
            guard !event.isARepeat else { return true }
            if floating.panel != nil { floating.end() }
            else if upNextRemaining != nil { cancelUpNext(dismissForCurrent: true) }
            else if showStatsHUD { showStatsHUD = false }
            else if signalVisible { signalVisible = false }
            else if episodesVisible { episodesVisible = false }
            else if settingsVisible { settingsVisible = false }
            else if isMusicMode {
                isMusicMode = false
                userMusicModePreference = false
            }
            else if isFullScreen { playbackSize.toggleFullScreen() }
            else { dismissPlayback() }
            return true
        }
        guard errorMessage == nil else { return false }
        let skip = PlaybackTimeFormatter.configuredSkipSeconds
        // Allow live Space / Left / Right preview even while settings popover is open (e.g. verifying subtitle delay).
        if settingsVisible || signalVisible || episodesVisible {
            if mods.isEmpty {
                switch event.keyCode {
                case 49:
                    if !event.isARepeat { controller.togglePlayPause() }
                    return true
                case 123:
                    controller.seekBy(delta: -skip)
                    return true
                case 124:
                    controller.seekBy(delta: skip)
                    return true
                default:
                    return false
                }
            }
            return false
        }
        if mods == .command && event.keyCode == 13 && floating.panel != nil {
            floating.end(returnToPlayer: false)
            dismissPlayback()
            return true
        }
        // 优先通过自定义快捷键表（支持 Orbiray / IINA / mpv / VLC 预设与用户编辑）分发
        let chord = KeyChord.from(event: event)
        if let matched = KeyBindingStore.shared.match(chord: chord) {
            return executeBoundAction(matched, isRepeat: event.isARepeat)
        }
        // 0-9 百分比跳转保留全局快捷支持
        if mods.isEmpty {
            let digitMap: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]
            if let digit = digitMap[event.keyCode], controller.duration > 0 {
                let target = controller.duration * Double(digit) / 10.0
                controller.seek(to: target, exact: false)
                showOSD("\(digit * 10)% · \(PlaybackTimeFormatter.format(target))")
                hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                return true
            }
        }
        return false
    }
    #endif

    @MainActor
    private func loadRequest(_ request: PlaybackLaunchRequest) async {
        // 切换剧集/影片前先为上一部发送一次停止上报，并立即清空旧身份与 15 秒计时器，避免异步回调串写到下一条。
        if activeItemId != nil {
            persistCurrentProgressIfNeeded(isPaused: true, isStopped: true)
        }
        activeHeartbeatToken = nil
        activeItemId = nil
        activeMediaURL = nil
        activeSourceKey = nil
        activeRelativePath = nil
        controller.onPreferenceChanged = nil
        let loadToken = UUID()
        playbackMediaToken = loadToken
        reportedPlaybackStartForToken = nil
        reportedPlaybackStopForToken = nil
        lastObservedMediaTime = 0

        if let previousSession = activePlaybackSessionId, previousSession != request.playbackSessionId {
            activePlaybackSessionId = nil
            await onReleaseSession?(previousSession)
        }
        guard !Task.isCancelled, playbackMediaToken == loadToken else { return }

        isViewActive = true
        showOnlineSubtitleSheet = false
        cancelUpNext()
        upNextDismissed = false
        errorMessage = nil
        currentTitle = Self.formattedWindowTitle(for: request)
        statusOSDPrefs = .load()
        desktopWindowPrefs = .load()
        controller.currentIntroOutroScopeCandidates = [
            currentTitle,
            request.title,
            request.relativePath ?? ""
        ].filter { !$0.isEmpty }
        activePlaybackSessionId = request.playbackSessionId
        pendingSavedPreference = request.savedPreference
        appliedRatePref = false
        appliedDelayPref = false
        appliedAudioPref = false
        appliedSubtitlePref = false
        appliedSubtitleGuardBeforeTracks = false
        dismissedIntroSegmentID = nil
        #if os(macOS)
        subtitleID = nil
        #endif
        cachedArtworkData = nil
        if let artworkURL = request.artworkURL, artworkURL.isFileURL {
            Task { @MainActor in
                let data = await Task.detached(priority: .utility) {
                    try? Data(contentsOf: artworkURL)
                }.value
                guard playbackMediaToken == loadToken, isViewActive else { return }
                cachedArtworkData = data
                refreshNowPlayingInfo()
            }
        }
        nowPlayingBridge.attach(
            controller: controller,
            onPrevious: { triggerPreviousEpisode() },
            onNext: { triggerNextEpisode() }
        )
        pluginManager.attach(controller: controller) { msg in
            showOSD(msg)
        }
        #if canImport(GroupActivities)
        OrbiraySharePlayManager.shared.attach(controller: controller)
        #endif
        #if os(iOS)
        if ExternalDisplayCoordinator.shared.isEnabled {
            ExternalDisplayCoordinator.shared.attach(controller: controller)
        } else {
            ExternalDisplayCoordinator.shared.detach(controller: controller)
        }
        #endif
        let resolvedExt = (request.hintsExtension?.isEmpty == false ? request.hintsExtension! : request.url.pathExtension).lowercased()
        let isAudioOnlyTrack = Self.audioOnlyExtensions.contains(resolvedExt)
        if isAudioOnlyTrack {
            isMusicMode = true
        } else if let userPref = userMusicModePreference {
            isMusicMode = userPref
        } else {
            isMusicMode = initialMusicMode
        }
        // 仅记录不依赖一次性会话鉴权头的本地文件与直连公开网络流，避免点击最近打开报 401/403。
        if request.sourceKey == nil && (request.url.isFileURL || request.playbackSessionId == nil) {
            PlaybackHistoryStore.shared.record(
                url: request.url,
                title: currentTitle,
                position: request.startPosition,
                duration: 0
            )
        }
        do {
            let headers = request.playbackSessionId.flatMap { resolveHeaders?($0) }
            let hints: MediaRoutingHints
            if let ext = request.hintsExtension, !ext.isEmpty {
                hints = MediaRoutingHints(
                    containerExtension: ext.lowercased(),
                    deviceSupportsNativeDolbyVision: preferNativeDolbyMode,
                    preferNativeDolbyMode: preferNativeDolbyMode
                )
            } else {
                hints = MediaRoutingHints.inferred(from: request.url, preferNativeDolbyMode: preferNativeDolbyMode)
            }
            try Task.checkCancellation()
            try await controller.load(
                url: request.url,
                startPosition: request.startPosition,
                headers: headers,
                hints: hints,
                autoPlay: true
            )
            let loadedURL = controller.currentMediaURL
            guard !Task.isCancelled,
                  isViewActive,
                  playbackMediaToken == loadToken,
                  loadedURL == request.url || ArchiveMediaExtractor.isSupportedArchive(request.url) else { return }
            configureRemoteThumbnailProviderIfAvailable(for: request.url, headers: headers ?? [:])
            activeItemId = request.itemId
            activeMediaURL = loadedURL ?? request.url
            activeSourceKey = request.sourceKey
            activeRelativePath = request.relativePath
            activeHeartbeatToken = loadToken
            lastObservedMediaTime = controller.currentTime
            controller.onPreferenceChanged = { pref in
                guard !isRestoringPreferences,
                      playbackMediaToken == loadToken,
                      activeItemId == request.itemId,
                      isCurrentPlaybackMatching(request),
                      let id = request.itemId else { return }
                onSavePreference?(id, pref)
            }
            applyPendingPreferencesIfReady()
            if controller.state == .playing,
               reportedPlaybackStartForToken != loadToken,
               let itemId = activeItemId {
                reportedPlaybackStartForToken = loadToken
                onPlaybackStarted?(itemId, controller.currentTime, controller.duration, activeSourceKey, activeRelativePath)
            }
            refreshNowPlayingInfo()
            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            var choices: [SubtitleChoice]
            if let sessionId = request.playbackSessionId {
                choices = await resolveExternalSubtitles?(sessionId) ?? []
            } else {
                choices = await VideoFilenameMetadataParser.localSubtitles(for: request.url).map(SubtitleChoice.init(url:))
            }
            let cacheKey = request.itemId ?? request.url.absoluteString
            if let cachedOnline = resolveCachedOnlineSubtitles?(cacheKey), !cachedOnline.isEmpty {
                let existingNames = Set(choices.map { $0.name.lowercased() })
                for item in cachedOnline where !existingNames.contains(item.name.lowercased()) {
                    choices.append(item)
                }
            }
            guard !Task.isCancelled,
                  isViewActive,
                  playbackMediaToken == loadToken,
                  isCurrentPlaybackMatching(request) else { return }
            controller.offerSubtitles(choices)
            #if os(macOS)
            await loadVideoInfo()
            #endif
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, playbackMediaToken == loadToken else { return }
            let issue = StreamIssues.shared.issue(for: request.url) ?? PlaybackIssue.classify(error)
            errorMessage = issue?.text(english: AppLanguage.english) ?? error.localizedDescription
        }
    }

    @MainActor
    private func runProgressHeartbeat(token: UUID?) async {
        guard let capturedToken = token,
              let capturedItemId = activeItemId,
              let capturedURL = activeMediaURL else { return }
        let capturedSourceKey = activeSourceKey
        let capturedRelativePath = activeRelativePath
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: 15_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  isViewActive,
                  playbackMediaToken == capturedToken,
                  activeHeartbeatToken == capturedToken,
                  activeItemId == capturedItemId,
                  activeSourceKey == capturedSourceKey,
                  activeRelativePath == capturedRelativePath,
                  activeMediaURL == capturedURL,
                  controller.currentMediaURL == capturedURL else {
                return
            }
            if controller.state.isPlaying {
                persistCurrentProgressIfNeeded(isPaused: false)
                refreshNowPlayingInfo()
            }
        }
    }

    private func isCurrentPlaybackMatching(_ request: PlaybackLaunchRequest) -> Bool {
        if controller.currentMediaURL == request.url {
            return true
        }
        if ArchiveMediaExtractor.isSupportedArchive(request.url),
           let activeMediaURL,
           controller.currentMediaURL == activeMediaURL {
            return true
        }
        return false
    }

    @MainActor
    private func persistCurrentProgressIfNeeded(isPaused: Bool = true, isStopped: Bool = false) {
        if let req = launchRequest,
           req.sourceKey == nil,
           (req.url.isFileURL || req.playbackSessionId == nil),
           isCurrentPlaybackMatching(req),
           controller.duration.isFinite, controller.duration > 0 {
            PlaybackHistoryStore.shared.record(
                url: req.url,
                title: currentTitle,
                position: controller.currentTime,
                duration: controller.duration
            )
        }
        let didReportStart = (reportedPlaybackStartForToken == playbackMediaToken)
        let hasValidDuration = controller.duration.isFinite && controller.duration > 0
        guard let itemId = activeItemId,
              activeMediaURL == nil || controller.currentMediaURL == activeMediaURL,
              (hasValidDuration || (isStopped && didReportStart)) else { return }
        if isStopped {
            guard reportedPlaybackStopForToken != playbackMediaToken else { return }
            reportedPlaybackStopForToken = playbackMediaToken
        }
        let selectedAudio = controller.audioTracks.first(where: { $0.isSelected })?.id
        let selectedSub: Int?
        if let activeSub = controller.subtitleTracks.first(where: { $0.isSelected }) {
            selectedSub = activeSub.id
        } else if controller.didExplicitlyDisableSubtitle {
            selectedSub = -1
        } else {
            selectedSub = nil
        }
        onSaveProgress?(itemId, controller.currentTime, hasValidDuration ? controller.duration : 0, selectedAudio, selectedSub, activeSourceKey, activeRelativePath, isPaused, isStopped)
        if hasValidDuration {
            onSavePreference?(itemId, controller.currentTrackPreference())
        }
    }

    private static func formattedWindowTitle(for request: PlaybackLaunchRequest) -> String {
        let baseTitle = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (request.hintsExtension?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0.lowercased() }
            ?? {
                let pathExt = request.url.pathExtension.lowercased()
                return pathExt.isEmpty ? nil : pathExt
            }()
        if let ext, !baseTitle.lowercased().hasSuffix(".\(ext)") {
            return "\(baseTitle).\(ext)"
        }
        return baseTitle
    }

    private var currentMediaDirectoryURL: URL? {
        guard let url = launchRequest?.url, url.isFileURL else { return nil }
        let dir = url.deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    #if os(macOS)
    @MainActor
    private func openExternalSubtitlePanel() {
        let panel = NSOpenPanel()
        panel.title = uiText("选择外挂字幕文件")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let dir = currentMediaDirectoryURL {
            panel.directoryURL = dir
        }
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "ass"),
            UTType(filenameExtension: "ssa"),
            UTType(filenameExtension: "vtt"),
            UTType(filenameExtension: "sub"),
            UTType(filenameExtension: "idx"),
            UTType(filenameExtension: "smi"),
            UTType(filenameExtension: "sami"),
            UTType(filenameExtension: "sup")
        ].compactMap { $0 }
        if panel.runModal() == .OK, let subURL = panel.url {
            controller.loadExternalSubtitle(url: subURL)
        }
    }
    #endif

    // MARK: - PotPlayer 对标辅助逻辑（远程缩略图、窗口效率控制、老板键与播完动作）

    private var statusOSDTopOffset: CGFloat {
        #if os(macOS)
        let topBarShown = hudVisibility.isVisible || pointerAtTop || macPopoverOrErrorActive
        return topBarShown ? (isFullScreen ? 66 : 82) : 16
        #elseif os(iOS)
        return hudVisibility.isVisible ? 74 : 16
        #else
        return 16
        #endif
    }

    private func configureRemoteThumbnailProviderIfAvailable(for url: URL, headers: [String: String]) {
        guard !url.isFileURL, let scheme = url.scheme, let host = url.host else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []
        let headerKeysLower = Set(headers.keys.map { $0.lowercased() })
        let pathComponents = url.pathComponents

        func prefixPath(before index: Int) -> String {
            let prefixSegments = pathComponents[..<index].filter { $0 != "/" }
            return prefixSegments.isEmpty ? "" : ("/" + prefixSegments.joined(separator: "/"))
        }

        // 1. Jellyfin / Emby: [proxyPrefix]/Videos/{itemId}/(stream|master.m3u8|original) + 鉴权信号（避免误匹配普通 WebDAV /Videos/ 目录）
        let hasEmbyAuth = headerKeysLower.contains("x-emby-token")
            || headerKeysLower.contains("x-mediabrowser-token")
            || headerKeysLower.contains("x-emby-authorization")
            || queryItems.contains(where: { $0.name.caseInsensitiveCompare("api_key") == .orderedSame })
        if hasEmbyAuth,
           let videosIdx = pathComponents.firstIndex(where: { $0.caseInsensitiveCompare("Videos") == .orderedSame }),
           videosIdx + 2 < pathComponents.count {
            let itemID = pathComponents[videosIdx + 1]
            let tail = pathComponents[videosIdx + 2].lowercased()
            let isStreamEndpoint = tail.hasPrefix("stream") || tail == "master.m3u8" || tail.hasPrefix("original")
            if !itemID.isEmpty && isStreamEndpoint {
                var baseComps = URLComponents()
                baseComps.scheme = scheme
                baseComps.host = host
                baseComps.port = url.port
                baseComps.path = prefixPath(before: videosIdx)
                if let baseURL = baseComps.url {
                    let provider = TrickplaySpriteThumbnailProvider(
                        spec: .init(baseURL: baseURL, itemID: itemID, headers: headers)
                    )
                    let gen = controller.thumbnailGenerator
                    Task { await gen.setRemoteProvider(provider) }
                    return
                }
            }
        }

        // 2. Plex: [proxyPrefix]/library/parts/{partId}/... + X-Plex-Token
        let plexTokenQuery = queryItems.first(where: { $0.name.caseInsensitiveCompare("X-Plex-Token") == .orderedSame })
        let hasPlexAuth = plexTokenQuery != nil || headerKeysLower.contains("x-plex-token")
        if hasPlexAuth,
           let partsIdx = pathComponents.firstIndex(where: { $0.caseInsensitiveCompare("parts") == .orderedSame }),
           partsIdx >= 1,
           pathComponents[partsIdx - 1].caseInsensitiveCompare("library") == .orderedSame,
           partsIdx + 1 < pathComponents.count {
            let partID = pathComponents[partsIdx + 1]
            if !partID.isEmpty {
                var bifComps = URLComponents()
                bifComps.scheme = scheme
                bifComps.host = host
                bifComps.port = url.port
                let proxyPrefix = prefixPath(before: partsIdx - 1)
                bifComps.path = "\(proxyPrefix)/library/parts/\(partID)/indexes/sd"
                if let plexTokenQuery {
                    bifComps.queryItems = [plexTokenQuery]
                }
                if let bifURL = bifComps.url {
                    let provider = RemoteBIFThumbnailProvider(bifURL: bifURL, headers: headers)
                    let gen = controller.thumbnailGenerator
                    Task { await gen.setRemoteProvider(provider) }
                }
            }
        }
    }

    private func performPostPlaybackActionIfConfigured() {
        let action = DesktopWindowPreferences.load().postPlaybackAction
        switch action {
        case .none, .pauseAtEnd:
            break
        case .closeWindow:
            #if os(macOS)
            dismissPlayback()
            #else
            onDismiss?()
            #endif
        case .quitApp:
            #if os(macOS)
            // 留出短暂异步宽限窗口，确保本地进度落盘与 Emby/Jellyfin/Plex stop 同步发包完成再退出应用。
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                NSApp.terminate(nil)
            }
            #else
            onDismiss?()
            #endif
        case .sleepDisplay:
            #if os(macOS)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            proc.arguments = ["displaysleepnow"]
            try? proc.run()
            #endif
        }
    }

    #if os(macOS)
    private func syncPinModeToDesktopPreferences(_ mode: PinMode) {
        let mapped: AlwaysOnTopMode = switch mode {
        case .off: .off
        case .always: .always
        case .playing: .whilePlaying
        }
        var prefs = DesktopWindowPreferences.load()
        if prefs.alwaysOnTop != mapped {
            prefs.alwaysOnTop = mapped
            prefs.save()
            desktopWindowPrefs = prefs
        }
    }

    private func applyDesktopWindowPreferences() {
        let prefs = DesktopWindowPreferences.load()
        desktopWindowPrefs = prefs
        let mappedPin: PinMode = switch prefs.alwaysOnTop {
        case .off: .off
        case .always: .always
        case .whilePlaying: .playing
        }
        if pinMode != mappedPin {
            pinMode = mappedPin
        }
        if let host = playbackSize.host {
            host.alphaValue = prefs.windowOpacity
            playbackSize.setBorderlessMode(prefs.borderlessMode)
            host.isMovableByWindowBackground = !controller.tuning.projectionMode.isVRInteractive
        }
        updatePin()
    }

    private func executeMouseClickAction(_ action: MacMouseClickAction, isDouble: Bool) {
        switch action {
        case .none:
            break
        case .togglePlayPause:
            controller.togglePlayPause()
            hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
        case .toggleFullscreen:
            if floating.panel != nil { floating.end() }
            else { playbackSize.toggleFullScreen() }
        case .toggleMute:
            controller.toggleMute()
            showOSD(controller.isMuted ? uiText("已静音", "Muted") : "\(uiText("音量", "Volume")) \(Int((controller.volume * 100).rounded()))%")
        case .screenshot:
            triggerScreenshot()
        case .toggleAlwaysOnTop:
            let all = PinMode.allCases
            let nextIdx = ((all.firstIndex(of: pinMode) ?? 0) + 1) % all.count
            pinMode = all[nextIdx]
            showOSD(uiText("窗口置顶：\(pinMode.rawValue)", "On Top: \(pinMode.rawValue)"))
        }
        _ = isDouble
    }

    private func triggerBossKey() {
        let wasEmbeddedPiP = (floating.panel != nil && playbackSize.libraryOverlay != nil)
        // 广播通知使所有独立播放窗口同步暂停、静音并关闭画中画。
        NotificationCenter.default.post(name: .bossKeyTriggered, object: nil)
        controller.pause()
        controller.setMuted(true)
        floating.end(returnToPlayer: false)
        NSCursor.setHiddenUntilMouseMoves(false)
        if wasEmbeddedPiP {
            dismissPlayback()
        }
        if let host = playbackSize.host, host.styleMask.contains(.fullScreen) {
            host.toggleFullScreen(nil)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                NSApp.hide(nil)
            }
        } else {
            NSApp.hide(nil)
        }
    }
    #endif
}

#if os(iOS)
/// iOS 播放方向锁定管理器：配合 `UIApplicationDelegate.application(_:supportedInterfaceOrientationsFor:)`
/// 在 iPhone 播放期间强制锁定横屏（防止暂停切换其他 App 后被系统切回竖屏且无法恢复），
/// 并保留 iPad 及折叠屏内屏展开态（短边 ≥ 560pt）的自由方向适配。
@MainActor
final class IOSOrientationLockManager: NSObject {
    static let shared = IOSOrientationLockManager()

    private var lockCount = 0
    private var previousOrientationMask: UIInterfaceOrientationMask = .portrait
    private weak var lockedScene: UIWindowScene?
    private var pipRestoreObserverInstalled = false

    private override init() {
        super.init()
        installPiPRestoreObserverIfNeeded()
    }

    private func installPiPRestoreObserverIfNeeded() {
        guard !pipRestoreObserverInstalled else { return }
        pipRestoreObserverInstalled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePiPRestore(_:)),
            name: .orbirayPiPRestoreUserInterface,
            object: nil
        )
    }
    private var observersInstalled = false
    private var pendingPortraitRestoreOnForeground = false
    private var retryTask: Task<Void, Never>?

    var isLandscapeLocked: Bool { lockCount > 0 }

    private func isRegularPhone(for window: UIWindow?) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let bounds = window?.bounds.size
            ?? window?.windowScene?.coordinateSpace.bounds.size
            ?? lockedScene?.windows.first(where: \.isKeyWindow)?.bounds.size
            ?? lockedScene?.coordinateSpace.bounds.size
            ?? UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.coordinateSpace.bounds.size }
                .first
        guard let bounds else { return true }
        // 常规 iPhone（含 Pro Max）短边 < 560pt；折叠屏内屏展开态（短边 >= 560pt）与 iPad 保持自由旋转。
        return min(bounds.width, bounds.height) < 560
    }

    func supportedInterfaceOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if !isRegularPhone(for: window) {
            // 折叠屏内屏展开态（短边 >= 560pt）与 iPad 始终保持自由旋转。
            return .all
        }
        if isLandscapeLocked {
            return .landscape
        }
        // 小窗播放与非全屏 App 页面在常规 iPhone 上严格保持竖屏，杜绝进入小窗后仍卡在横屏。
        return .portrait
    }

    func shouldLockLandscape(in scene: UIWindowScene) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let bounds = scene.windows.first(where: \.isKeyWindow)?.bounds.size ?? scene.coordinateSpace.bounds.size
        // 仅折叠屏内屏展开态（短边 >= 560pt）不强行锁横屏；iPhone Pro Max 横屏短边 <= 440pt 仍应锁定横屏。
        return min(bounds.width, bounds.height) < 560
    }

    func acquireLandscapeLock(for scene: UIWindowScene, controller: UIViewController?) -> Bool {
        guard shouldLockLandscape(in: scene) else { return false }
        pendingPortraitRestoreOnForeground = false
        if lockCount == 0 {
            // iPhone 退出全屏播放或缩进小窗返回详情/主屏幕时统一恢复竖屏，避免连续切小窗把横屏记录为“原方向”导致卡死横屏。
            previousOrientationMask = .portrait
            installForegroundObservers()
        }
        lockCount += 1
        lockedScene = scene
        enforceLandscape(in: scene, controller: controller, scheduleRetry: true)
        return true
    }

    func reenforceIfLocked(in scene: UIWindowScene? = nil, controller: UIViewController? = nil) {
        let targetScene = scene ?? lockedScene ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let targetScene else { return }

        if isLandscapeLocked {
            lockedScene = targetScene
            enforceLandscape(in: targetScene, controller: controller, scheduleRetry: true)
        } else if pendingPortraitRestoreOnForeground {
            pendingPortraitRestoreOnForeground = false
            removeForegroundObservers()
            restorePortrait(in: targetScene, controller: controller)
        }
    }

    func releaseLandscapeLock(controller: UIViewController?) {
        guard lockCount > 0 else { return }
        lockCount -= 1
        guard lockCount == 0 else { return }
        retryTask?.cancel()
        retryTask = nil
        let scene = lockedScene ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let restoreMask = previousOrientationMask
        previousOrientationMask = .portrait

        let isInForeground = scene?.activationState == .foregroundActive
            && UIApplication.shared.applicationState == .active
        if !isInForeground && restoreMask == .portrait {
            // 在后台（如小窗切到其他应用时收起/关闭）释放横屏锁时，iOS 会忽略后台几何请求；
            // 保留前后台监听，待用户切回 App 首帧立即强制还原竖屏，彻底杜绝主屏幕卡死横屏。
            pendingPortraitRestoreOnForeground = true
            lockedScene = scene
            installForegroundObservers()
            notifyOrientationUpdate(in: scene, controller: controller)
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            return
        }

        pendingPortraitRestoreOnForeground = false
        removeForegroundObservers()
        lockedScene = nil
        notifyOrientationUpdate(in: scene, controller: controller)
        if restoreMask == .portrait, let scene {
            restorePortrait(in: scene, controller: controller)
        } else {
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: restoreMask)) { _ in }
        }
    }

    private func restorePortrait(in scene: UIWindowScene, controller: UIViewController?) {
        notifyOrientationUpdate(in: scene, controller: controller)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self, weak scene, weak controller] in
            for delayMs in [120, 320] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, !self.isLandscapeLocked, let scene else { return }
                if scene.interfaceOrientation.isLandscape {
                    self.notifyOrientationUpdate(in: scene, controller: controller)
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                } else {
                    return
                }
            }
        }
    }

    private func enforceLandscape(in scene: UIWindowScene, controller: UIViewController?, scheduleRetry: Bool) {
        notifyOrientationUpdate(in: scene, controller: controller)
        if !scene.interfaceOrientation.isLandscape {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
        }
        guard scheduleRetry else { return }
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self, weak scene, weak controller] in
            // iOS 从多任务切换器恢复前景的首帧可能合并/忽略几何请求，短延迟后再补校验一次确保必回横屏。
            for delayMs in [120, 360] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, self.isLandscapeLocked, let scene else { return }
                if !scene.interfaceOrientation.isLandscape {
                    self.notifyOrientationUpdate(in: scene, controller: controller)
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
                } else {
                    return
                }
            }
        }
    }

    private func notifyOrientationUpdate(in scene: UIWindowScene?, controller: UIViewController?) {
        controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
        if let windows = scene?.windows {
            for win in windows {
                var vc = win.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }
        }
    }

    private func installForegroundObservers() {
        installPiPRestoreObserverIfNeeded()
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleSceneResume(_:)), name: UIScene.willEnterForegroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSceneResume(_:)), name: UIScene.didActivateNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSceneResume(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    private func removeForegroundObservers() {
        guard observersInstalled else { return }
        observersInstalled = false
        let nc = NotificationCenter.default
        nc.removeObserver(self, name: UIScene.willEnterForegroundNotification, object: nil)
        nc.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
        nc.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func handleSceneResume(_ notification: Notification) {
        let noteScene = notification.object as? UIWindowScene
        reenforceIfLocked(in: noteScene)
    }

    @objc private func handlePiPRestore(_ notification: Notification) {
        // 即将从小窗恢复全屏播放：立即取消任何挂起的竖屏回滚任务，避免与即将恢复的横屏锁互相打架。
        pendingPortraitRestoreOnForeground = false
        retryTask?.cancel()
        retryTask = nil
        if isLandscapeLocked {
            reenforceIfLocked(in: nil)
        }
    }
}

final class OrbirayIOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        #if os(iOS) && canImport(BackgroundTasks)
        OrbirayBackgroundRefreshManager.shared.registerIfNeeded()
        #endif
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        IOSOrientationLockManager.shared.supportedInterfaceOrientations(for: window)
    }
}

struct PlaybackOrientation: UIViewControllerRepresentable {
    final class Anchor: UIViewController {
        private nonisolated(unsafe) var holdsLock = false
        private var lastEvaluatedSceneBounds: CGSize = .zero

        override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
            if let scene = view.window?.windowScene,
               !IOSOrientationLockManager.shared.shouldLockLandscape(in: scene) {
                return .all
            }
            return holdsLock ? .landscape : super.supportedInterfaceOrientations
        }

        private func reevaluateOrientationLock(force: Bool = false) {
            guard let scene = view.window?.windowScene else { return }
            let sceneBounds = scene.coordinateSpace.bounds.size
            let shouldLock = IOSOrientationLockManager.shared.shouldLockLandscape(in: scene)
            if !force && sceneBounds == lastEvaluatedSceneBounds && shouldLock == holdsLock {
                return
            }
            lastEvaluatedSceneBounds = sceneBounds
            if shouldLock {
                if !holdsLock {
                    holdsLock = IOSOrientationLockManager.shared.acquireLandscapeLock(for: scene, controller: self)
                } else {
                    IOSOrientationLockManager.shared.reenforceIfLocked(in: scene, controller: self)
                }
            } else if holdsLock {
                // 折叠屏在全屏播放中由外屏展开到内屏：立即释放横屏锁恢复自由方向。
                releaseLockIfHeld()
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            reevaluateOrientationLock(force: true)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            reevaluateOrientationLock(force: false)
        }

        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                self?.reevaluateOrientationLock(force: true)
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if isBeingDismissed || parent?.isBeingDismissed == true || view.window == nil {
                releaseLockIfHeld()
            }
        }

        func releaseLockIfHeld() {
            guard holdsLock else { return }
            holdsLock = false
            IOSOrientationLockManager.shared.releaseLandscapeLock(controller: self)
        }

        deinit {
            if holdsLock {
                Task { @MainActor in
                    IOSOrientationLockManager.shared.releaseLandscapeLock(controller: nil)
                }
            }
        }
    }

    func makeUIViewController(context: Context) -> Anchor { Anchor() }
    func updateUIViewController(_ view: Anchor, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: Anchor, coordinator: ()) {
        uiViewController.releaseLockIfHeld()
    }
}
#endif
