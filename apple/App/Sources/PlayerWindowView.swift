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
    let driver: DynamicLibMPVDriver
    let tracks: [MediaTrack]
    let section: Int
    @State private var settings = PlaybackTuning()
    @State private var rejected = false
    @State private var match = false
    @State private var status = ""

    private func value<T>(_ key: WritableKeyPath<PlaybackTuning, T>) -> Binding<T> {
        Binding(get: { settings[keyPath: key] }, set: { newValue in
            var next = driver.tuning
            next[keyPath: key] = newValue
            rejected = !driver.apply(next)
            settings = driver.tuning
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if section == 1 {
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
                LabeledContent(uiText("锐化")) {
                    Slider(value: value(\.sharpen), in: 0...1, step: 0.1)
                    Text(settings.sharpen, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
                Toggle(uiText("时域降噪"), isOn: value(\.denoise))
                if settings.denoise {
                    Text(uiText("高分辨率片源开启降噪可能丢帧。")).font(.caption).foregroundStyle(.secondary)
                }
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
            } else if section == 2 {
                Toggle(uiText("动态音量标准化"), isOn: value(\.normalize))
                Toggle(uiText("动态范围压缩"), isOn: value(\.compression))
                Divider()
                Text(uiText("均衡器")).font(.headline)
                band(uiText("低频 120 Hz"), \.bass)
                band(uiText("中频 1 kHz"), \.mid)
                band(uiText("高频 8 kHz"), \.treble)
                Text(uiText("音效仅用于 PCM，启用音效前请关闭直通。"))
                    .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker(uiText("第二字幕 · 顶部"), selection: value(\.secondary)) {
                    Text(uiText("关闭")).tag(-1)
                    ForEach(tracks.filter { !$0.isSelected }) { track in
                        Text("\(track.id) · \(track.title)").tag(track.id)
                    }
                }
                Text(uiText("主字幕从播放栏选择，第二字幕使用另一条现有轨道。"))
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                Stepper(uiText("字号比例  \(settings.subtitleSize)%", "Size  \(settings.subtitleSize)%"), value: value(\.subtitleSize), in: 50...200, step: 10)
                Stepper(uiText("描边  \(settings.border)", "Outline  \(settings.border)"), value: value(\.border), in: 0...8)
                Picker(uiText("文字颜色"), selection: value(\.subtitleColor)) {
                    Text(uiText("白色")).tag("#FFFFFF")
                    Text(uiText("暖黄")).tag("#FFE08A")
                    Text(uiText("浅蓝")).tag("#A4E8FF")
                }
                Toggle(uiText("覆盖 ASS 原始样式"), isOn: value(\.overrideASS))
                Text(uiText("位图字幕保留原始字形与颜色。")).font(.caption).foregroundStyle(.secondary)
            }
            if rejected { Text(uiText("当前内核未接受该设置")).foregroundStyle(.orange) }
            Divider()
            Button(uiText("恢复全部画面、音效与字幕默认值")) {
                rejected = !driver.apply(PlaybackTuning())
                settings = driver.tuning
                match = false
            }
        }
        .onAppear {
            settings = driver.tuning
            match = driver.matchingRefresh
            status = driver.refreshStatus
        }
        .onChange(of: tracks) { _, _ in settings = driver.tuning }
        .onChange(of: driver.tuning) { _, new in settings = new }
    }

    private func band(_ name: String, _ key: WritableKeyPath<PlaybackTuning, Int>) -> some View {
        Stepper("\(name)   \(settings[keyPath: key]) dB", value: value(key), in: -12...12)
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
            ["srt","ass","ssa","vtt","idx","sub","smi","sami"]
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls.filter { url in
            url.pathExtension.lowercased() != "sub" || !panel.urls.contains(url.deletingPathExtension().appendingPathExtension("idx"))
        }
        let added = urls.filter { controller.mpvBackend.appendExternalTrack($0, audio: audio) }.count
        importMessage = uiText("已载入 ") + String(added) + " / " + String(urls.count) + uiText(" 条轨道")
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
                    PlaybackControlsPanel(driver: driver, tracks: controller.subtitleTracks, section: section)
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
                Button { controller.seekBy(delta: -15) } label: { Image(systemName: "gobackward.15") }
                Button { controller.togglePlayPause() } label: {
                    Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                }
                Button { controller.seekBy(delta: 15) } label: { Image(systemName: "goforward.15") }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.black.opacity(0.55), in: Capsule())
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
        sizing?.setFloating(false)
        if returnToPlayer, let host = home?.window {
            host.applyPlaybackAspect(savedAspect)
            if minimized { host.deminiaturize(nil) }
            host.makeKeyAndOrderFront(nil)
        }
        minimized = false
    }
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

    func setFloating(_ active: Bool) {
        floating = active
        libraryOverlay?.isHidden = active
        if active { restoreChrome() }
        else if libraryOverlay != nil, let window, original != nil { begin(in: window) }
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
    private var original: (frame: NSRect, fullScreen: Bool, display: NSNumber?, bounds: NSRect?)?
    private var chrome: (title: NSWindow.TitleVisibility, transparent: Bool, toolbar: Bool, ratio: NSSize)?
    private var transitioning = false
    var host: NSWindow? { window }
    var canResize: Bool { !transitioning && window?.styleMask.contains(.fullScreen) == false }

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

    func restoreChrome() {
        guard let window, let chrome else { return }
        window.applyPlaybackAspect(chrome.ratio)
        window.titleVisibility = chrome.title
        window.titlebarAppearsTransparent = chrome.transparent
        window.toolbar?.isVisible = chrome.toolbar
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
    }

    func begin(in host: NSWindow) {
        attach(host)
        restoring = false
        if original == nil {
            original = (host.frame, host.styleMask.contains(.fullScreen),
                        host.screen.map(displayID), host.screen?.visibleFrame)
        }
        if chrome == nil {
            chrome = (host.titleVisibility, host.titlebarAppearsTransparent, host.toolbar?.isVisible ?? false, host.aspectRatio)
            host.titleVisibility = .hidden
            host.titlebarAppearsTransparent = true
            host.toolbar?.isVisible = false
        }

    }

    private func displayID(_ screen: NSScreen) -> NSNumber {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber ?? -1
    }

    func reset() {
        pin(false)
        floating = false
        libraryOverlay = nil
        restoreChrome()
        NotificationCenter.default.removeObserver(self)
        window = nil
        original = nil
        transitioning = false
        restoring = false
    }

    @objc private func startTransition() { transitioning = true; applyLevel() }
    @objc private func endTransition() {
        transitioning = false
        applyLevel()
        if restoring { restore() }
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
    @State private var signalVisible = false
    @State private var chapterTimes: [Double] = []
    @State private var subtitleID: Int?
    @State private var pointerAtTop = false
    @State private var eventMonitor: Any?
    @EnvironmentObject private var playbackSize: PlaybackWindowSizing
    #else
    @Environment(\.playerQueue) private var playerQueue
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
    @State private var upNextRemaining: Int?
    @State private var upNextTask: Task<Void, Never>?
    @State private var upNextDismissed: Bool = false
    @State private var pendingSavedPreference: PlaybackTrackPreference?
    @State private var appliedRateAndDelayPref: Bool = false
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
    @State private var lastNowPlayingTime: Double = -10
    @State private var nowPlayingBridge = IOSNowPlayingBridge()
    @State private var cachedArtworkData: Data?


    private let launchRequest: PlaybackLaunchRequest?
    private let preferNativeDolbyMode: Bool
    private let onPlaybackStarted: ((String, Double, Double, String?, String?) -> Void)?
    private let onSaveProgress: ((String, Double, Double, Int?, Int?, String?, String?, Bool, Bool) -> Void)?
    private let onSavePreference: ((String, PlaybackTrackPreference) -> Void)?
    private let resolveHeaders: ((String) -> [String: String]?)?
    private let resolveExternalSubtitles: ((String) async -> [SubtitleChoice])?
    private let onReleaseSession: ((String) async -> Void)?
    private let onSearchOnlineSubtitles: ((String, Int?, Int?, [String]) async -> OnlineSubtitleSearchReport)?
    private let onDownloadOnlineSubtitle: ((OnlineSubtitleResult, String) async throws -> URL)?
    private let onDismiss: (() -> Void)?

    public init(
        launchRequest: PlaybackLaunchRequest? = nil,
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
        self.launchRequest = launchRequest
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
        #if os(macOS)
        return actions?.autoPlayNext == true && hasNextEpisode
        #else
        return playerQueue.autoPlayNext && hasNextEpisode
        #endif
    }

    private func startUpNextCountdownIfAvailable() {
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
                  controller.state == .ended else {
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
        if !appliedRateAndDelayPref {
            var rateDelayOnly = PlaybackTrackPreference(
                playbackRate: pref.playbackRate,
                subtitleDelay: pref.subtitleDelay,
                audioDelay: pref.audioDelay,
                updated: pref.updated
            )
            rateDelayOnly.subtitleDisabled = false
            controller.applySavedPreference(rateDelayOnly)
            appliedRateAndDelayPref = true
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

    public var body: some View {
        ZStack {
            #if os(macOS)
            MovableVideo(controller: controller, floating: floating)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if floating.panel != nil { floating.end() }
                    else { playbackSize.toggleFullScreen() }
                }
            #else
            VideoPlayerSurfaceView(controller: controller).ignoresSafeArea()
            #endif

            #if os(macOS)
            PlaybackWindowObserver(
                sizing: playbackSize,
                onFullScreenChange: { enteringFullScreen in
                    isFullScreen = enteringFullScreen
                    hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: enteringFullScreen)
                }
            )
            .frame(width: 0, height: 0)

            MacHUD(
                controller: controller,
                visibility: hudVisibility,
                isFullScreen: isFullScreen,
                settingsVisible: $settingsVisible,
                onPictureInPicture: togglePictureInPicture,
                onToggleFullScreen: {
                    playbackSize.toggleFullScreen()
                },
                onLoadExternalSubtitle: {
                    openExternalSubtitlePanel()
                },
                onSearchOnlineSubtitle: onSearchOnlineSubtitles != nil ? {
                    settingsVisible = false
                    showOnlineSubtitleSheet = true
                } : nil
            )
            #elseif os(iOS)
            IOSHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                onDismiss: onDismiss,
                onSearchOnlineSubtitle: onSearchOnlineSubtitles != nil ? {
                    showOnlineSubtitleSheet = true
                } : nil
            )
            #elseif os(tvOS)
            TVHUD(
                controller: controller,
                visibility: hudVisibility,
                title: currentTitle,
                onDismiss: onDismiss,
                onSearchOnlineSubtitle: onSearchOnlineSubtitles != nil ? {
                    showOnlineSubtitleSheet = true
                } : nil,
                isUpNextVisible: upNextRemaining != nil
            )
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
        #if os(macOS)
        .overlay {
            if actions?.standalone == true && floating.panel != nil {
                ZStack {
                    Color.black
                    Button(uiText("返回播放器"), systemImage: "pip.exit") { floating.end() }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if floating.panel == nil, (hudVisibility.isVisible || pointerAtTop || signalVisible), onDismiss != nil, errorMessage == nil {
                HStack {
                    if actions?.standalone != true {
                        Button(action: dismissPlayback) {
                            Label(uiText("返回媒体库"), systemImage: "chevron.left")
                        }
                    }
                    Spacer()
                    Button { signalVisible.toggle() } label: { Image(systemName: "info.circle") }
                        .help(uiText("播放信号与解码"))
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
                    .menuStyle(.borderlessButton).fixedSize().help(uiText("窗口置顶 · ") + uiText(pinMode.rawValue))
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
                .buttonStyle(.bordered)
                .colorScheme(.dark)
                .padding(.horizontal, 16).padding(.top, 40)
                .transition(.opacity)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .videoStarted)) { event in
            if let other = event.object as? PlayerSessionController, other !== controller, controller.state.isPlaying {
                controller.pause()
            }
        }
        .onChange(of: pinMode, initial: true) { _, _ in updatePin() }
        .onChange(of: controller.state.isPlaying) { _, playing in
            updatePin()
            if playing { NotificationCenter.default.post(name: .videoStarted, object: controller) }
        }
        .onChange(of: aspectLocked) { _, locked in
            playbackSize.host?.applyPlaybackAspect(locked ? videoSize : nil)
            if locked, let host = playbackSize.host, let screen = host.screen {
                playbackSize.resize(video: videoSize, scale: host.frame.width * screen.backingScaleFactor / videoSize.width)
            }
        }
        .onAppear {
            guard eventMonitor == nil else { return }
            playbackSize.host?.applyPlaybackAspect(nil)
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown]) { event in
                guard let window = event.window else { return event }
                if floating.panel != nil && window === playbackSize.host {
                    if event.type == .keyDown, event.keyCode == 35,
                       event.modifierFlags.intersection([.command, .control, .shift, .option]) == [.command, .control] {
                        floating.end()
                        return nil
                    }
                    return event
                }
                guard window === playbackSize.host || window === floating.panel,
                      window.isKeyWindow, window.attachedSheet == nil else { return event }
                if event.type == .keyDown {
                    guard !(window.firstResponder is NSTextView) else { return event }
                    return handleKey(event) ? nil : event
                }
                let top = event.locationInWindow.y > window.frame.height - 90
                if top != pointerAtTop { pointerAtTop = top }
                return event
            }
        }
        .onDisappear {
            floating.end(returnToPlayer: false)
            playbackSize.pin(false)
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
        }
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
        #endif
        .overlay(alignment: .bottom) {
            if let message = controller.subtitleError {
                Text(message).font(.callout).foregroundStyle(.white)
                    .padding(10).background(.black.opacity(0.8), in: Capsule()).padding(.bottom, 128)
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(5))
                        if !Task.isCancelled { controller.dismissSubtitleError() }
                    }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let remaining = upNextRemaining, let nextTitle = nextEpisodeDisplayTitle {
                UpNextOverlay(
                    nextTitle: nextTitle,
                    secondsRemaining: remaining,
                    onPlayNow: { triggerNextEpisode() },
                    onCancel: { cancelUpNext(dismissForCurrent: true) }
                )
                .padding(.trailing, 24)
                .padding(.bottom, 110)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showOnlineSubtitleSheet) {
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
        .onChange(of: controller.audioTracks) { _, _ in
            applyPendingPreferencesIfReady()
        }
        .onChange(of: controller.subtitleTracks) { _, _ in
            applyPendingPreferencesIfReady()
        }
        .onChange(of: controller.playbackRate) { _, _ in
            refreshNowPlayingInfo()
        }
        .onChange(of: controller.currentTime) { _, newTime in
            // 倒计时期间一旦回退进度或跳回重看，立即取消自动连播。
            if upNextRemaining != nil {
                let rewoundAwayFromEnd = controller.duration > 2.0 && newTime < controller.duration - 2.0
                let steppedBackward = newTime + 0.5 < lastObservedMediaTime
                if rewoundAwayFromEnd || steppedBackward {
                    cancelUpNext()
                }
            }
            lastObservedMediaTime = newTime
            // 拖动进度或跳集后立即刷新锁屏 NowPlaying 进度，不等定时轮询。
            if abs(newTime - lastNowPlayingTime) >= 2.0 {
                refreshNowPlayingInfo()
            }
        }
        .onChange(of: controller.state) { _, newState in
            if newState == .playing {
                errorMessage = nil
                cancelUpNext()
                if reportedPlaybackStartForToken != playbackMediaToken,
                   let itemId = activeItemId,
                   activeMediaURL == nil || controller.currentMediaURL == activeMediaURL {
                    reportedPlaybackStartForToken = playbackMediaToken
                    onPlaybackStarted?(itemId, controller.currentTime, controller.duration, activeSourceKey, activeRelativePath)
                }
            } else if newState == .buffering || newState == .loading {
                cancelUpNext()
            } else if newState == .paused {
                persistCurrentProgressIfNeeded(isPaused: true, isStopped: false)
            } else if newState == .ended {
                persistCurrentProgressIfNeeded(isPaused: true, isStopped: true)
                startUpNextCountdownIfAvailable()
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
        .onChange(of: controller.duration) { _, _ in
            refreshNowPlayingInfo()
        }
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #endif
        .task(id: launchRequest?.id) {
            if let launchRequest {
                await loadRequest(launchRequest)
            }
        }
        .task(id: activeHeartbeatToken) {
            await runProgressHeartbeat(token: activeHeartbeatToken)
        }
        .onDisappear {
            isViewActive = false
            activeHeartbeatToken = nil
            showOnlineSubtitleSheet = false
            cancelUpNext()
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
    }

    #if os(macOS)
    private func updatePin() {
        playbackSize.pin(pinMode == .always || (pinMode == .playing && controller.state.isPlaying))
    }

    private func togglePictureInPicture() {
        if floating.panel != nil { floating.end() }
        else {
            settingsVisible = false
            floating.show(controller, size: videoSize, sizing: playbackSize, close: dismissPlayback)
        }
    }

    private func dismissPlayback() {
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

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 {
            guard !event.isARepeat else { return true }
            if floating.panel != nil { floating.end() }
            else if upNextRemaining != nil { cancelUpNext(dismissForCurrent: true) }
            else if signalVisible { signalVisible = false }
            else if settingsVisible { settingsVisible = false }
            else if isFullScreen { playbackSize.toggleFullScreen() }
            else { dismissPlayback() }
            return true
        }
        guard errorMessage == nil, !settingsVisible, !signalVisible else { return false }
        let direction = event.keyCode == 123 ? -1 : 1
        switch (mods, event.keyCode) {
        case ([], 49): if !event.isARepeat { controller.togglePlayPause() }
        case ([], 123), ([], 124): controller.seekBy(delta: Double(direction * 15))
        case (.shift, 123), (.shift, 124): if !event.isARepeat { actions?.move(direction) }
        case (.command, 123), (.command, 124):
            let time = controller.currentTime
            let target = direction > 0 ? chapterTimes.first { $0 > time + 0.2 } : chapterTimes.last { $0 < time - 0.2 }
            if let target { controller.seek(to: target, exact: true) }
        case ([], 126), ([], 125):
            controller.setVolume(min(1, max(0, controller.volume + (event.keyCode == 126 ? 0.05 : -0.05))))
        case ([.shift, .command], 125): controller.toggleMute()
        case (.command, 13) where floating.panel != nil:
            floating.end(returnToPlayer: false)
            dismissPlayback()
        case ([.control, .command], 35): if !event.isARepeat { togglePictureInPicture() }
        case ([.control, .command], 3):
            floating.end()
            playbackSize.toggleFullScreen()
        case (.command, 1): floating.end(); settingsVisible = true
        case (.shift, 30), (.shift, 33):
            controller.setRate(min(4, max(0.25, controller.playbackRate + (event.keyCode == 30 ? 0.25 : -0.25))))
        case ([.shift, .command], 33): controller.setRate(1)
        case ([.control, .command], 0), ([.control, .command], 1):
            let audio = event.keyCode == 0
            let tracks = audio ? controller.audioTracks : controller.subtitleTracks
            guard !tracks.isEmpty else { return true }
            let next = ((tracks.firstIndex(where: \.isSelected) ?? -1) + 1) % tracks.count
            if audio { controller.selectAudioTrack(id: tracks[next].id) }
            else { controller.selectSubtitleTrack(id: tracks[next].id) }
        case ([.control, .command], 5):
            if let current = controller.subtitleTracks.first(where: \.isSelected) {
                subtitleID = current.id
                controller.selectSubtitleTrack(id: -1)
            } else if let id = subtitleID ?? controller.subtitleTracks.first?.id {
                controller.selectSubtitleTrack(id: id)
            }
        default: return false
        }
        hudVisibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
        return true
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
        activePlaybackSessionId = request.playbackSessionId
        pendingSavedPreference = request.savedPreference
        appliedRateAndDelayPref = false
        appliedAudioPref = false
        appliedSubtitlePref = false
        appliedSubtitleGuardBeforeTracks = false
        cachedArtworkData = request.artworkURL.flatMap { try? Data(contentsOf: $0) }
        nowPlayingBridge.attach(
            controller: controller,
            onPrevious: hasPreviousEpisode ? { triggerPreviousEpisode() } : nil,
            onNext: hasNextEpisode ? { triggerNextEpisode() } : nil
        )
        do {
            let headers = request.playbackSessionId.flatMap { resolveHeaders?($0) }
            let hints: MediaRoutingHints
            if let ext = request.hintsExtension, !ext.isEmpty {
                hints = MediaRoutingHints(
                    containerExtension: ext.lowercased(),
                    deviceSupportsNativeDolbyVision: preferNativeDolbyMode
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
            guard !Task.isCancelled,
                  isViewActive,
                  playbackMediaToken == loadToken,
                  controller.currentMediaURL == request.url else { return }
            activeItemId = request.itemId
            activeMediaURL = request.url
            activeSourceKey = request.sourceKey
            activeRelativePath = request.relativePath
            activeHeartbeatToken = loadToken
            lastObservedMediaTime = controller.currentTime
            controller.onPreferenceChanged = { pref in
                guard !isRestoringPreferences,
                      playbackMediaToken == loadToken,
                      activeItemId == request.itemId,
                      controller.currentMediaURL == request.url,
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
            let choices: [SubtitleChoice]
            if let sessionId = request.playbackSessionId {
                choices = await resolveExternalSubtitles?(sessionId) ?? []
            } else {
                choices = await VideoFilenameMetadataParser.localSubtitles(for: request.url).map(SubtitleChoice.init(url:))
            }
            guard !Task.isCancelled,
                  isViewActive,
                  playbackMediaToken == loadToken,
                  controller.currentMediaURL == request.url else { return }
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

    @MainActor
    private func persistCurrentProgressIfNeeded(isPaused: Bool = true, isStopped: Bool = false) {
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
}

#if os(iOS)
struct PlaybackOrientation: UIViewControllerRepresentable {
    final class Anchor: UIViewController {
        weak var playbackScene: UIWindowScene?
        var previous: UIInterfaceOrientationMask = .portrait
        var didForceLandscape = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard UIDevice.current.userInterfaceIdiom == .phone,
                  let scene = view.window?.windowScene, playbackScene == nil else { return }
            let bounds = view.window?.bounds.size ?? scene.coordinateSpace.bounds.size
            // 折叠屏内屏展开态（短边 >= 560pt 或 Regular 尺寸类）天然接近平板宽屏，不强行旋转扭转方向。
            let isExpandedFoldable = min(bounds.width, bounds.height) >= 560 || traitCollection.horizontalSizeClass == .regular
            guard !isExpandedFoldable else { return }
            playbackScene = scene
            if scene.interfaceOrientation.isLandscape { previous = .landscape }
            didForceLandscape = true
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if didForceLandscape {
                playbackScene?.requestGeometryUpdate(.iOS(interfaceOrientations: previous))
            }
            didForceLandscape = false
            playbackScene = nil
        }
    }

    func makeUIViewController(context: Context) -> Anchor { Anchor() }
    func updateUIViewController(_ view: Anchor, context: Context) {}
}
#endif
