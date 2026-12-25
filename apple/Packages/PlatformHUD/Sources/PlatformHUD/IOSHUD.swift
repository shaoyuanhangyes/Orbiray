import CorePlayer
import SwiftUI

/// iOS / iPadOS 触摸手势状态与播控 HUD：
/// 支持左滑亮度、右滑音量、横向滑动 Seek 与长按 2x 倍速。
public struct IOSHUDGestureState: Equatable, Sendable {
    public var brightness: Double
    public var volume: Double
    public var isBoost2xActive: Bool
    public var seekPreviewSeconds: Double?

    public init(
        brightness: Double = 0.7,
        volume: Double = 0.7,
        isBoost2xActive: Bool = false,
        seekPreviewSeconds: Double? = nil
    ) {
        self.brightness = brightness
        self.volume = volume
        self.isBoost2xActive = isBoost2xActive
        self.seekPreviewSeconds = seekPreviewSeconds
    }

    public mutating func applyVerticalDrag(deltaY: Double, isLeftHalf: Bool) {
        let delta = -deltaY / 250.0
        if isLeftHalf {
            brightness = max(0.0, min(1.0, brightness + delta))
        } else {
            volume = max(0.0, min(1.0, volume + delta))
        }
    }

    public mutating func applyHorizontalSeek(deltaX: Double, baseTime: Double, duration: Double) {
        let offset = deltaX * 0.4
        let upper = max(duration, 0)
        seekPreviewSeconds = max(0, upper > 0 ? min(baseTime + offset, upper) : baseTime + offset)
    }
}

public struct PlayerQueue {
    public let title: String
    public let labels: [String]
    public let selected: Int
    public let autoPlayNext: Bool
    public let select: (Int) -> Void
    public init(title: String, labels: [String], selected: Int, autoPlayNext: Bool = false, select: @escaping (Int) -> Void) {
        self.title = title
        self.labels = labels
        self.selected = selected
        self.autoPlayNext = autoPlayNext
        self.select = select
    }
}
private struct QueueKey: EnvironmentKey {
    static let defaultValue = PlayerQueue(title: "", labels: [], selected: 0) { _ in }
}
public extension EnvironmentValues {
    var playerQueue: PlayerQueue {
        get { self[QueueKey.self] }
        set { self[QueueKey.self] = newValue }
    }
}

#if os(iOS)
import AVKit

public struct IOSHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var onDismiss: (() -> Void)?
    public var onSearchOnlineSubtitle: (() -> Void)?

    @Environment(\.playerQueue) private var queue
    @State private var panel: Panel?
    @State private var scrubbing: Double?
    @State private var filled = false
    @State private var pip: AVPictureInPictureController?
    @State private var pipDelegate: IOSPipDelegate?
    @State private var pipObservation: NSKeyValueObservation?
    @State private var pipActiveObservation: NSKeyValueObservation?
    @State private var pipPendingStart = false
    @State private var scrubThumbnail: CGImage?
    @State private var scrubThumbnailTask: Task<Void, Never>?
    @State private var notice: String?
    @State private var importing = false
    @State private var adjusting = false
    private enum Panel { case settings, episodes, rate, audio, subtitles, advanced }
    @State private var gestureState = IOSHUDGestureState()
    @State private var normalRateBeforeBoost: Float = 1.0
    @State private var dragStartTime: Double = 0

    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController,
        title: String = "",
        onDismiss: (() -> Void)? = nil,
        onSearchOnlineSubtitle: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.visibility = visibility
        self.title = title
        self.onDismiss = onDismiss
        self.onSearchOnlineSubtitle = onSearchOnlineSubtitle
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        visibility.toggle(isPlaying: controller.state.isPlaying)
                    }
                    #if !os(tvOS)
                    .gesture(
                        DragGesture(minimumDistance: 12)
                            .onChanged { value in
                                if abs(value.translation.width) > abs(value.translation.height) {
                                    if gestureState.seekPreviewSeconds == nil {
                                        dragStartTime = controller.currentTime
                                    }
                                    gestureState.applyHorizontalSeek(
                                        deltaX: value.translation.width,
                                        baseTime: dragStartTime,
                                        duration: controller.duration
                                    )
                                } else {
                                    let isLeft = value.startLocation.x < proxy.size.width / 2
                                    if !isLeft {
                                        let delta = Double(value.translation.height) / 250
                                        controller.setVolume(Float(max(0, min(1, gestureState.volume - delta))))
                                    } else if let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen {
                                        screen.brightness = max(0, min(1, gestureState.brightness - value.translation.height / 250))
                                    }
                                }
                            }
                            .onEnded { _ in
                                gestureState.volume = Double(controller.volume)
                                gestureState.brightness = Double(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.brightness ?? 0.7)
                                if let target = gestureState.seekPreviewSeconds {
                                    controller.seek(to: target, exact: true)
                                    gestureState.seekPreviewSeconds = nil
                                }
                            }
                    )
                    .onLongPressGesture(minimumDuration: 0.35, pressing: { pressing in
                        if pressing {
                            normalRateBeforeBoost = controller.playbackRate
                            gestureState.isBoost2xActive = true
                            // 临时 2x 长按快进不写入每片持久化倍速偏好，也不触发 iCloud 同步。
                            controller.setRate(2.0, persist: false)
                        } else if gestureState.isBoost2xActive {
                            gestureState.isBoost2xActive = false
                            controller.setRate(normalRateBeforeBoost, persist: false)
                        }
                    }, perform: {})
                    #endif

                if gestureState.isBoost2xActive {
                    Label(uiText("2.0x 倍速播放"), systemImage: "forward.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 24)
                }

                if let preview = gestureState.seekPreviewSeconds {
                    Text(PlaybackTimeFormatter.format(preview))
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                if visibility.isVisible || panel != nil || adjusting || scrubbing != nil {
                    controls(proxy.size)
                }
                if let panel {
                    Color.clear.contentShape(Rectangle()).onTapGesture { self.panel = nil }
                    popup(panel, size: proxy.size)
                }
                if let notice {
                    Text(notice).padding(12).glassCapsule()
                        .task(id: notice) {
                            try? await Task.sleep(for: .seconds(2))
                            if !Task.isCancelled { self.notice = nil }
                        }
                }
            }
            .foregroundStyle(.white)
            .tint(.white)
            .buttonStyle(.plain)
            .environment(\.colorScheme, .dark)
            .animation(.easeOut(duration: 0.16), value: visibility.isVisible)
            .animation(.easeOut(duration: 0.16), value: panel)
        }
        .ignoresSafeArea()
        .onAppear {
            gestureState.volume = Double(controller.volume)
            gestureState.brightness = Double(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.brightness ?? 0.7)
        }
        .onChange(of: controller.activeBackendType) { _, _ in
            pipPendingStart = false
            pipObservation?.invalidate()
            pipObservation = nil
            pipActiveObservation?.invalidate()
            pipActiveObservation = nil
            pip?.delegate = nil
            pip?.stopPictureInPicture()
            pip = nil
            pipDelegate = nil
            controller.isPictureInPictureActive = false
            filled = false
        }
        .onChange(of: controller.avBackend.displayLayer.map(ObjectIdentifier.init)) { _, _ in
            pipPendingStart = false
            pipObservation?.invalidate()
            pipObservation = nil
            pipActiveObservation?.invalidate()
            pipActiveObservation = nil
            pip?.delegate = nil
            pip?.stopPictureInPicture()
            pip = nil
            pipDelegate = nil
            controller.isPictureInPictureActive = false
        }
        .onDisappear {
            if gestureState.isBoost2xActive {
                gestureState.isBoost2xActive = false
                controller.setRate(normalRateBeforeBoost, persist: false)
            }
            pipPendingStart = false
            pipObservation?.invalidate()
            pipObservation = nil
            pipActiveObservation?.invalidate()
            pipActiveObservation = nil
            pip?.delegate = nil
            pip = nil
            pipDelegate = nil
            controller.isPictureInPictureActive = false
        }
        .onChange(of: panel) { _, value in
            visibility.isInteractionLocked = value != nil
            if value == nil { reveal() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                guard ["ass","ssa","srt","vtt","smi","sami","sub","sup"].contains(url.pathExtension.lowercased()) else {
                    notice = uiText("请选择字幕文件")
                    return
                }
                try controller.importSubtitle(url)
                panel = nil
            } catch { notice = uiText("无法读取所选字幕") }
        }
    }

    private func reveal() { visibility.reveal(isPlaying: controller.state.isPlaying) }

    private func icon(_ symbol: String, _ label: String, size: CGFloat = 19, action: @escaping () -> Void) -> some View {
        Button { reveal(); action() } label: {
            Image(systemName: symbol).font(.system(size: size, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(label)
    }

    private var currentWindowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets ?? .zero
    }

    private func controls(_ size: CGSize) -> some View {
        let safe = currentWindowSafeArea
        let isExpanded = min(size.width, size.height) >= 560
        let isLandscape = size.width > size.height
        let horizontalSafe = max(safe.left, safe.right)
        let margin: CGFloat = isExpanded
            ? max(horizontalSafe + 16, 28)
            : (isLandscape ? max(horizontalSafe + 12, max(44, size.width * 0.068)) : max(horizontalSafe + 12, 16))
        let topPad: CGFloat = isExpanded
            ? max(safe.top + 10, 18)
            : (isLandscape ? max(safe.top + 8, max(12, size.height * 0.055)) : max(safe.top + 8, 54))
        let bottomPad: CGFloat = isExpanded
            ? max(safe.bottom + 12, 22)
            : max(safe.bottom + 8, max(14, size.height * 0.065))
        let volumeWidth: CGFloat = isExpanded ? min(260, size.width * 0.34) : min(214, size.width * 0.44)
        let current = scrubbing ?? controller.currentTime
        let selected = queue.labels.indices.contains(queue.selected) ? queue.labels[queue.selected] : title
        return ZStack {
            LinearGradient(colors: [.black.opacity(0.34), .clear, .black.opacity(0.42)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    icon("xmark", uiText("关闭", "Close")) { onDismiss?() }.glassCapsule()
                    HStack(spacing: 0) {
                        icon(filled ? "rectangle.inset.filled" : "rectangle", uiText("画面填充")) {
                            filled.toggle()
                            controller.avBackend.displayLayer?.videoGravity = filled ? .resizeAspectFill : .resizeAspect
                            (controller.mpvBackend.driver as? DynamicLibMPVDriver)?.setFillScreen(filled)
                        }
                        icon("pip.enter", uiText("画中画")) {
                            guard controller.activeBackendType == .avPlayer,
                                  let layer = controller.avBackend.displayLayer, AVPictureInPictureController.isPictureInPictureSupported() else {
                                notice = uiText("当前播放内核不支持画中画")
                                return
                            }
                            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                            try? AVAudioSession.sharedInstance().setActive(true)
                            if pip == nil || pip?.playerLayer !== layer {
                                pipObservation?.invalidate()
                                pipObservation = nil
                                pipActiveObservation?.invalidate()
                                pipActiveObservation = nil
                                pipPendingStart = false
                                pip?.delegate = nil
                                pip?.stopPictureInPicture()
                                let created = AVPictureInPictureController(playerLayer: layer)
                                let delegate = IOSPipDelegate(controller: controller)
                                created?.delegate = delegate
                                pipDelegate = delegate
                                pip = created
                                pipActiveObservation = created?.observe(\.isPictureInPictureActive, options: [.initial, .new]) { ctrl, _ in
                                    DispatchQueue.main.async {
                                        controller.isPictureInPictureActive = ctrl.isPictureInPictureActive
                                    }
                                }
                            }
                            if pip?.isPictureInPictureActive == true {
                                pipPendingStart = false
                                pipObservation?.invalidate()
                                pipObservation = nil
                                pip?.stopPictureInPicture()
                            } else if pip?.isPictureInPicturePossible == true {
                                pipPendingStart = false
                                pipObservation?.invalidate()
                                pipObservation = nil
                                pip?.startPictureInPicture()
                            } else if let pipController = pip {
                                pipPendingStart = true
                                pipObservation?.invalidate()
                                pipObservation = pipController.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { ctrl, _ in
                                    DispatchQueue.main.async {
                                        guard pipPendingStart, pip === ctrl, ctrl.isPictureInPicturePossible else { return }
                                        pipPendingStart = false
                                        pipObservation?.invalidate()
                                        pipObservation = nil
                                        ctrl.startPictureInPicture()
                                    }
                                }
                            } else {
                                notice = uiText("画中画暂不可用")
                            }
                        }
                    }.glassCapsule()
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        Text("\(controller.isMuted ? 0 : Int((controller.volume * 100).rounded()))%")
                            .font(.system(size: 16).monospacedDigit()).fixedSize()
                        Slider(value: Binding(get: { controller.isMuted ? 0 : controller.volume }, set: {
                            controller.setMuted(false)
                            controller.setVolume($0)
                            gestureState.volume = Double($0)
                        }), in: 0...1, onEditingChanged: { adjusting = $0; reveal() })
                        .scaleEffect(y: 0.65)
                        .accessibilityLabel(uiText("音量"))
                        icon(controller.isMuted || controller.volume == 0 ? "speaker.slash.fill" : "speaker.wave.3.fill", uiText("静音"), size: 17) {
                            controller.setMuted(!controller.isMuted)
                        }
                    }.padding(.leading, 10).frame(width: volumeWidth).glassCapsule()
                }
                Spacer()
                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        if !queue.title.isEmpty && selected != queue.title && queue.labels.count > 1 {
                            Text(selected).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        }
                        let titles = (queue.title.isEmpty ? selected : queue.title).components(separatedBy: "\n")
                        Text(titles.first ?? selected)
                            .font(.system(size: 19, weight: .bold)).lineLimit(1).truncationMode(.middle)
                        if titles.count > 1 {
                            Text(titles[1]).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 0) {
                        icon("ellipsis", uiText("播放设置")) { panel = .settings }
                        AirRoute().frame(width: 44, height: 44)
                        icon("list.and.film", uiText("选集")) { panel = .episodes }
                    }.glassCapsule()
                }
                timeline(current)
                HStack {
                    Text(time(current))
                    Spacer()
                    Text("-" + time(max(0, controller.duration - current)))
                }.font(.system(size: 12).monospacedDigit()).foregroundStyle(.white.opacity(0.66))
            }
            .padding(.horizontal, margin)
            .padding(.top, topPad)
            .padding(.bottom, bottomPad)
            HStack(spacing: max(22, min(44, size.width * 0.044))) {
                icon("arrow.counterclockwise", uiText("后退10秒"), size: 25) { controller.seekBy(delta: -10, exact: true) }
                icon(controller.state.isPlaying ? "pause.fill" : "play.fill", controller.state.isPlaying ? uiText("暂停") : uiText("播放"), size: 33) {
                    controller.togglePlayPause()
                    reveal()
                }
                icon("arrow.clockwise", uiText("前进10秒"), size: 25) { controller.seekBy(delta: 10, exact: true) }
            }.shadow(radius: 3)
        }
    }

    private func time(_ seconds: Double) -> String {
        let value = PlaybackTimeFormatter.format(seconds)
        return value.count == 5 && value.first == "0" ? String(value.dropFirst()) : value
    }

    private func timeline(_ current: Double) -> some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = max(0, min(1, current / max(1, controller.duration)))
            Capsule().fill(.white.opacity(0.23))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: width * fraction)
                }
                .frame(height: scrubbing == nil ? 6 : 10)
                .frame(maxHeight: .infinity).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let target = max(0, min(1, value.location.x / width)) * controller.duration
                    scrubbing = target
                    if let url = controller.currentMediaURL {
                        scrubThumbnailTask?.cancel()
                        scrubThumbnailTask = Task {
                            let img = await controller.thumbnailGenerator.thumbnail(for: url, at: target)
                            guard !Task.isCancelled else { return }
                            scrubThumbnail = img
                        }
                    }
                }.onEnded { _ in
                    scrubThumbnailTask?.cancel()
                    scrubThumbnail = nil
                    if let scrubbing { controller.seek(to: scrubbing, exact: true) }
                    scrubbing = nil
                    reveal()
                })
                .overlay(alignment: .top) {
                    if let scrubbing {
                        ScrubThumbnailOverlay(image: scrubThumbnail, seconds: scrubbing)
                            .offset(y: -118)
                    }
                }
                .accessibilityRepresentation {
                    Slider(value: Binding(get: { fraction }, set: {
                        controller.seek(to: $0 * controller.duration, exact: true)
                    }), in: 0...1) { Text(uiText("播放进度")) }
                }
        }.frame(height: 35)
    }

    private func row(_ image: String, _ text: String, _ destination: Panel) -> some View {
        Button { panel = destination } label: {
            HStack(spacing: 13) {
                Image(systemName: image).foregroundStyle(.white.opacity(0.65)).frame(width: 22)
                Text(text).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.bold())
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
    }

    private func choice(_ text: String, selected: Bool, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            action()
            panel = nil
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.subheadline.bold()).frame(width: 16).opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 3) {
                    Text(text).lineLimit(2).truncationMode(.middle)
                    if let detail, !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
            }.multilineTextAlignment(.leading).frame(minHeight: detail == nil ? 44 : 62).contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func name(_ track: MediaTrack) -> String {
        if track.title.hasPrefix("外挂 · ") { return uiText("外挂 · ") + track.title.dropFirst(5) }
        let language = track.language.flatMap { Locale(identifier: "zh_CN").localizedString(forLanguageCode: $0) }
        let label = track.title.hasPrefix("Track ") ? (language ?? uiText("轨道 \(track.id)", "Track \(track.id)")) : track.title
        return [language == label ? nil : language, label, track.codec?.uppercased()].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func content(_ page: Panel) -> some View {
        switch page {
        case .settings:
            row("speedometer", uiText("播放速度"), .rate)
            row("music.note", controller.audioTracks.first(where: { $0.isSelected }).map(name) ?? uiText("音轨"), .audio)
            row("captions.bubble", controller.subtitleTracks.first(where: { $0.isSelected }).map(name) ?? uiText("无字幕"), .subtitles)
            row("gearshape.fill", uiText("高级选项"), .advanced)
        case .episodes:
            if queue.labels.isEmpty { choice(title, selected: true) {} }
            ForEach(queue.labels.indices, id: \.self) { i in
                choice(queue.labels[i], selected: i == queue.selected, detail: queue.title) { queue.select(i) }
                    .id(i)
            }
        case .audio:
            if controller.audioTracks.isEmpty { Text(uiText("暂无可用音轨")).foregroundStyle(.secondary) }
            ForEach(controller.audioTracks) { track in
                choice(name(track), selected: track.isSelected) { controller.selectAudioTrack(id: track.id) }
            }
        case .rate:
            ForEach(PlaybackTimeFormatter.standardRates, id: \.self) { rate in
                choice(PlaybackTimeFormatter.formatRate(rate), selected: abs(controller.playbackRate - rate) < 0.01) {
                    controller.setRate(rate)
                }
            }
        case .subtitles:
            choice(uiText("无"), selected: controller.subtitleTracks.allSatisfy { !$0.isSelected }) {
                controller.selectSubtitleTrack(id: -1)
            }
            ForEach(controller.subtitleTracks) { track in
                choice(name(track), selected: track.isSelected) { controller.selectSubtitleTrack(id: track.id) }
            }
            ForEach(controller.subtitleChoices) { item in
                if !controller.subtitleTracks.contains(where: { $0.title == "外挂 · " + item.name }) {
                    choice(item.name, selected: false) { controller.choose(item) }
                }
            }
            if let onSearchOnlineSubtitle {
                Button(uiText("在线搜索字幕…", "Search Online Subtitles…")) {
                    panel = nil
                    onSearchOnlineSubtitle()
                }
                .frame(minHeight: 44)
                .disabled(!controller.supportsExternalSubtitleImport)
            }
            Button(uiText("加载外挂字幕…")) { importing = true }
                .frame(minHeight: 44)
                .disabled(!controller.supportsExternalSubtitleImport)
        case .advanced:
            VStack(alignment: .leading, spacing: 10) {
                delay(uiText("字幕延迟"), controller.subtitleDelay, controller.setSubtitleDelay)
                delay(uiText("音频延迟"), controller.audioDelay, controller.setAudioDelay)
                Button(uiText("恢复同步")) { controller.setSubtitleDelay(0); controller.setAudioDelay(0) }.frame(minHeight: 44)
                if !controller.supportsDelayAdjustment {
                    Text(uiText("当前 AV 内核不支持延迟调整", "Delay unavailable on AVPlayer"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!controller.supportsDelayAdjustment)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(uiText("字幕字号", "Subtitle Size")).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach([85, 100, 125, 150], id: \.self) { size in
                        Button("\(size)%") { controller.applySubtitleStyle(size: size) }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(controller.subtitleScalePercent == size ? Color.accentColor : Color.secondary)
                    }
                }
                if !controller.supportsSubtitleStyling {
                    Text(uiText("当前 AV 内核不支持字幕样式调整", "Style unavailable on AVPlayer"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!controller.supportsSubtitleStyling)
        }
    }

    private func delay(_ label: String, _ seconds: Double, _ set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack {
                icon("minus", uiText("减少") + label) { set(seconds - 0.1) }
                Spacer()
                Text(String(format: "%+.1f s", seconds)).monospacedDigit()
                Spacer()
                icon("plus", uiText("增加") + label) { set(seconds + 0.1) }
            }
        }
    }

    private func popup(_ page: Panel, size: CGSize) -> some View {
        let safe = currentWindowSafeArea
        let isExpanded = min(size.width, size.height) >= 560
        let width = isExpanded ? min(320, max(260, size.width * 0.38)) : min(260, size.width * 0.72)
        let height: CGFloat
        switch page {
        case .settings: height = 218
        case .rate: height = 348
        case .advanced: height = 282
        case .episodes: height = max(94, CGFloat(queue.labels.count) * 63 + 28)
        case .audio: height = max(134, CGFloat(controller.audioTracks.count) * 54 + 74)
        case .subtitles:
            let extras = controller.subtitleChoices.filter { item in
                !controller.subtitleTracks.contains { $0.title == "外挂 · " + item.name }
            }
            height = CGFloat(controller.subtitleTracks.count + extras.count) * 54 + 168
        }
        let right: CGFloat = isExpanded
            ? max(safe.right + 20, 28)
            : (page == .episodes ? max(safe.right + 12, size.width * 0.09) : min(size.width * 0.183, size.width - width - 12))
        let bottom: CGFloat = isExpanded
            ? max(safe.bottom + 76, size.height * 0.14)
            : max(safe.bottom + 24, size.height * (page == .episodes ? 0.10 : page == .settings ? 0.19 : 0.215))
        let header = page == .audio ? uiText("音轨") : page == .rate ? uiText("播放速度") : page == .subtitles ? uiText("字幕") : uiText("高级选项")
        return VStack(spacing: 0) {
            if page != .settings && page != .episodes {
                Button { panel = .settings } label: {
                    HStack {
                        Image(systemName: "chevron.left")
                        Text(header)
                        Spacer()
                    }.frame(height: 46).contentShape(Rectangle())
                }
                Divider()
            }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) { content(page) }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear { if page == .episodes { scroll.scrollTo(queue.selected, anchor: .center) } }
            }
        }
        .font(.system(size: 17))
        .padding(.horizontal, 20).padding(.vertical, 14)
        .frame(width: width, height: min(max(120, size.height - bottom - max(10, safe.top + 8)), height))
        .glassPanel()
        .id(page)
        .padding(.trailing, right).padding(.bottom, bottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

private final class IOSPipDelegate: NSObject, AVPictureInPictureControllerDelegate {
    private weak var controller: PlayerSessionController?

    init(controller: PlayerSessionController) {
        self.controller = controller
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.controller?.isPictureInPictureActive = true
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            self?.controller?.isPictureInPictureActive = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            self?.controller?.isPictureInPictureActive = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor [weak self] in
            self?.controller?.isPictureInPictureActive = false
            completionHandler(true)
        }
    }
}

private struct AirRoute: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemOrange
        picker.prioritizesVideoDevices = true
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private extension View {
    @ViewBuilder func glassCapsule() -> some View {
        if #available(iOS 26, *) { glassEffect(.regular, in: Capsule()) }
        else { background(.thinMaterial, in: Capsule()).overlay(Capsule().stroke(.white.opacity(0.18))) }
    }
    @ViewBuilder func glassPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
        if #available(iOS 26, *) { glassEffect(.regular, in: shape) }
        else { background(.regularMaterial, in: shape).overlay(shape.stroke(.white.opacity(0.18))) }
    }
}
#endif
