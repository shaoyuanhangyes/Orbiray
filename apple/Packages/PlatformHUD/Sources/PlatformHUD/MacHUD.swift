import CorePlayer
import SwiftUI

/// macOS Infuse 风格极简播放 HUD：
/// - 顶部完全无文件名栏，保持纯画面（悬停仅显示系统窗口按钮）
/// - 底部居中悬浮毛玻璃播控条：
///   - 上排左：静音 + 音量滑块
///   - 上排中：快退 10s / 播放暂停 / 快进 10s
///   - 上排右：设置齿轮（倍速 / 音轨 / 字幕 / 延迟）+ 全屏切换
///   - 下排：已播时间 + 进度条 + 剩余时间（点击可切换总时长）
public struct MacHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var isFullScreen: Bool
    public var onToggleFullScreen: (() -> Void)?
    public var onLoadExternalSubtitle: (() -> Void)?

    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var showSettingsPopover = false
    @State private var showRemainingTime = true

    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController,
        title: String = "",
        isFullScreen: Bool = false,
        onToggleFullScreen: (() -> Void)? = nil,
        onLoadExternalSubtitle: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.visibility = visibility
        self.isFullScreen = isFullScreen
        self.onToggleFullScreen = onToggleFullScreen
        self.onLoadExternalSubtitle = onLoadExternalSubtitle
        _ = title
    }

    private var volumeIconName: String {
        if controller.isMuted || controller.volume <= 0.001 {
            return "speaker.slash.fill"
        } else if controller.volume < 0.34 {
            return "speaker.wave.1.fill"
        } else if controller.volume < 0.67 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }

    private var rightTimeText: String {
        let current = isScrubbing ? scrubPosition : controller.currentTime
        if showRemainingTime && controller.duration > 0 {
            let remaining = max(0, controller.duration - current)
            return "-\(PlaybackTimeFormatter.format(remaining))"
        }
        return PlaybackTimeFormatter.format(controller.duration)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Spacer()

            if visibility.isVisible {
                VStack(spacing: 10) {
                    // 上排：左（静音+音量）、中（快退10s/播放暂停/快进10s）、右（设置齿轮+全屏）
                    HStack(spacing: 14) {
                        HStack(spacing: 8) {
                            Button {
                                controller.toggleMute()
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: volumeIconName)
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)

                            #if !os(tvOS)
                            Slider(
                                value: Binding(
                                    get: { controller.isMuted ? 0 : Double(controller.volume) },
                                    set: { newVal in
                                        controller.setVolume(Float(newVal))
                                        visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                                    }
                                ),
                                in: 0...1
                            )
                            .controlSize(.mini)
                            .frame(width: 82)
                            #endif
                        }
                        .frame(minWidth: 118, alignment: .leading)

                        Spacer(minLength: 8)

                        HStack(spacing: 22) {
                            Button {
                                controller.seekBy(delta: -10, exact: false)
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: "gobackward.10")
                                    .font(.system(size: 18, weight: .medium))
                            }
                            .buttonStyle(.plain)

                            Button {
                                controller.togglePlayPause()
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 22, weight: .semibold))
                                    .contentTransition(.symbolEffect(.replace))
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)

                            Button {
                                controller.seekBy(delta: 10, exact: false)
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            } label: {
                                Image(systemName: "goforward.10")
                                    .font(.system(size: 18, weight: .medium))
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 16) {
                            Button {
                                showSettingsPopover.toggle()
                            } label: {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 15, weight: .medium))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            #if os(tvOS)
                            .sheet(isPresented: $showSettingsPopover) {
                                TrackAndDelayPanel(
                                    controller: controller,
                                    onLoadExternalSubtitle: onLoadExternalSubtitle
                                )
                                .padding()
                            }
                            #else
                            .popover(isPresented: $showSettingsPopover) {
                                TrackAndDelayPanel(
                                    controller: controller,
                                    onLoadExternalSubtitle: onLoadExternalSubtitle
                                )
                                .frame(width: 290)
                                .padding()
                            }
                            #endif

                            if let onToggleFullScreen {
                                Button(action: onToggleFullScreen) {
                                    Image(systemName: isFullScreen
                                        ? "arrow.down.right.and.arrow.up.left"
                                        : "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 14, weight: .medium))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(minWidth: 118, alignment: .trailing)
                    }
                    .foregroundStyle(.white.opacity(0.92))

                    // 下排：已播时间 + 进度条 + 剩余时间/总时长
                    HStack(spacing: 10) {
                        Text(PlaybackTimeFormatter.format(isScrubbing ? scrubPosition : controller.currentTime))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(minWidth: 50, alignment: .leading)

                        #if !os(tvOS)
                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubPosition : controller.currentTime },
                                set: { newVal in
                                    scrubPosition = newVal
                                    if !isScrubbing {
                                        controller.seek(to: newVal, exact: false)
                                    }
                                }
                            ),
                            in: 0...max(controller.duration, 1),
                            onEditingChanged: { editing in
                                isScrubbing = editing
                                visibility.isInteractionLocked = editing || showSettingsPopover
                                if !editing {
                                    controller.seek(to: scrubPosition, exact: true)
                                }
                                visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                            }
                        )
                        .controlSize(.small)
                        #endif

                        Button {
                            showRemainingTime.toggle()
                            visibility.reveal(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
                        } label: {
                            Text(rightTimeText)
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(minWidth: 54, alignment: .trailing)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(maxWidth: 580)
                .background(
                    ZStack {
                        Color.black.opacity(0.45)
                        RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.16), lineWidth: 0.7)
                )
                .shadow(color: .black.opacity(0.38), radius: 20, y: 10)
                .padding(.bottom, 22)
                .padding(.horizontal, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: showSettingsPopover) { _, presented in
            visibility.isInteractionLocked = presented || isScrubbing
            if !presented {
                visibility.scheduleAutoHide(isPlaying: controller.state.isPlaying, isFullScreen: isFullScreen)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: visibility.isVisible)
    }
}

public struct TrackAndDelayPanel: View {
    @ObservedObject public var controller: PlayerSessionController
    public var onLoadExternalSubtitle: (() -> Void)?

    public init(
        controller: PlayerSessionController,
        onLoadExternalSubtitle: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.onLoadExternalSubtitle = onLoadExternalSubtitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("播放倍速")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                ForEach(PlaybackTimeFormatter.standardRates, id: \.self) { rate in
                    let selected = abs(controller.playbackRate - rate) < 0.01
                    Button {
                        controller.setRate(rate)
                    } label: {
                        Text(PlaybackTimeFormatter.formatRate(rate))
                            .font(.caption.monospacedDigit().weight(selected ? .semibold : .regular))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Text("音轨")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if controller.audioTracks.isEmpty {
                Text("当前媒体未报告可选音轨")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(controller.audioTracks) { track in
                    Button {
                        controller.selectAudioTrack(id: track.id)
                    } label: {
                        HStack {
                            Text(track.title)
                            Spacer()
                            if track.isSelected {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            HStack {
                Text("字幕")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onLoadExternalSubtitle {
                    Button {
                        onLoadExternalSubtitle()
                    } label: {
                        Label("加载外挂字幕…", systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }

            Button {
                controller.selectSubtitleTrack(id: -1)
            } label: {
                HStack {
                    Text("关闭字幕")
                    Spacer()
                    if controller.subtitleTracks.allSatisfy({ !$0.isSelected }) {
                        Image(systemName: "checkmark")
                    }
                }
            }
            .buttonStyle(.plain)

            ForEach(controller.subtitleTracks) { track in
                Button {
                    controller.selectSubtitleTrack(id: track.id)
                } label: {
                    HStack {
                        Text(track.title)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .help(track.title)
                        Spacer()
                        if track.isSelected {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            Divider()

            HStack {
                Text("字幕延迟")
                    .font(.caption)
                Spacer()
                Button("-0.1s") { controller.setSubtitleDelay(controller.subtitleDelay - 0.1) }
                Text(String(format: "%+.1fs", controller.subtitleDelay))
                    .font(.caption.monospacedDigit())
                    .frame(width: 48)
                Button("+0.1s") { controller.setSubtitleDelay(controller.subtitleDelay + 0.1) }
            }

            HStack {
                Text("音频延迟")
                    .font(.caption)
                Spacer()
                Button("-0.1s") { controller.setAudioDelay(controller.audioDelay - 0.1) }
                Text(String(format: "%+.1fs", controller.audioDelay))
                    .font(.caption.monospacedDigit())
                    .frame(width: 48)
                Button("+0.1s") { controller.setAudioDelay(controller.audioDelay + 0.1) }
            }
        }
    }
}
