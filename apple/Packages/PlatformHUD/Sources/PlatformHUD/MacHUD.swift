import CorePlayer
import SwiftUI

/// macOS 底部居中悬浮圆角毛玻璃胶囊播控条（对标 IINA 极简交互）。
public struct MacHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var onOpenFile: (() -> Void)?

    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var showTrackSheet = false

    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController,
        title: String = "",
        onOpenFile: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.visibility = visibility
        self.title = title
        self.onOpenFile = onOpenFile
    }

    public var body: some View {
        VStack {
            if visibility.isVisible && !title.isEmpty {
                HStack {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(controller.activeBackendType == .mpv ? "MPV" : "AV")
                        .font(.caption2.monospaced().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 18)
                .padding(.horizontal, 24)
                .transition(.opacity)
            }

            Spacer()

            if visibility.isVisible {
                VStack(spacing: 10) {
                    // 进度条行
                    HStack(spacing: 10) {
                        Text(PlaybackTimeFormatter.format(isScrubbing ? scrubPosition : controller.currentTime))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 48, alignment: .leading)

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
                                if !editing {
                                    controller.seek(to: scrubPosition, exact: true)
                                }
                                visibility.reveal(isPlaying: controller.state.isPlaying)
                            }
                        )
                        #endif

                        Text(PlaybackTimeFormatter.format(controller.duration))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 48, alignment: .trailing)
                    }

                    // 控制按钮行
                    HStack(spacing: 18) {
                        if let onOpenFile {
                            Button(action: onOpenFile) {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.plain)
                            .help("打开本地视频")
                        }

                        Menu {
                            ForEach(PlaybackTimeFormatter.standardRates, id: \.self) { rate in
                                Button {
                                    controller.setRate(rate)
                                } label: {
                                    HStack {
                                        Text(PlaybackTimeFormatter.formatRate(rate))
                                        if abs(controller.playbackRate - rate) < 0.01 {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(PlaybackTimeFormatter.formatRate(controller.playbackRate))
                                .font(.caption.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .menuStyle(.borderlessButton)

                        Spacer()

                        Button {
                            controller.seekBy(delta: -10, exact: false)
                            visibility.reveal(isPlaying: controller.state.isPlaying)
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)

                        Button {
                            controller.togglePlayPause()
                            visibility.reveal(isPlaying: controller.state.isPlaying)
                        } label: {
                            Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                                .contentTransition(.symbolEffect(.replace))
                                .frame(width: 34, height: 34)
                        }
                        .buttonStyle(.plain)

                        Button {
                            controller.seekBy(delta: 10, exact: false)
                            visibility.reveal(isPlaying: controller.state.isPlaying)
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            showTrackSheet.toggle()
                        } label: {
                            Image(systemName: "captions.bubble")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        #if os(tvOS)
                        .sheet(isPresented: $showTrackSheet) {
                            TrackAndDelayPanel(controller: controller)
                                .padding()
                        }
                        #else
                        .popover(isPresented: $showTrackSheet) {
                            TrackAndDelayPanel(controller: controller)
                                .frame(width: 280)
                                .padding()
                        }
                        #endif
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: 640)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(0.32), radius: 20, y: 10)
                .padding(.bottom, 26)
                .padding(.horizontal, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: visibility.isVisible)
    }
}

public struct TrackAndDelayPanel: View {
    @ObservedObject public var controller: PlayerSessionController

    public init(controller: PlayerSessionController) {
        self.controller = controller
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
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

            Text("字幕")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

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
        }
    }
}
