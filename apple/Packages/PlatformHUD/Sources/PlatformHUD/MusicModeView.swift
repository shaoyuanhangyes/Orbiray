import CorePlayer
import SwiftUI

/// IINA 风格紧凑音乐 / 音频迷你播放模式（支持封面展示、实时进度/A-B/循环控制、音量调节与内嵌可切换播放列表）。
public struct MusicModeView: View {
    @ObservedObject public var controller: PlayerSessionController
    public let title: String
    public var artworkData: Data?
    public var onPrevious: (() -> Void)?
    public var onNext: (() -> Void)?
    public var onExitMusicMode: () -> Void
    public var onClose: (() -> Void)?

    @Environment(\.playerQueue) private var queue
    @State private var showingPlaylist = false
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0

    public init(
        controller: PlayerSessionController,
        title: String,
        artworkData: Data? = nil,
        onPrevious: (() -> Void)? = nil,
        onNext: (() -> Void)? = nil,
        onExitMusicMode: @escaping () -> Void,
        onClose: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.title = title
        self.artworkData = artworkData
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.onExitMusicMode = onExitMusicMode
        self.onClose = onClose
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
        VStack(spacing: 16) {
            // 顶栏：模式标识 + 返回视频模式 + 关闭
            HStack(spacing: 10) {
                Label(uiText("音乐模式", "Music Mode"), systemImage: "music.note")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onExitMusicMode()
                } label: {
                    Label(uiText("返回视频", "Video Mode"), systemImage: "film")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    #if !os(tvOS)
                    .buttonStyle(.plain)
                    #endif
                }
            }

            // 封面与标题
            HStack(spacing: 16) {
                artworkThumbnail
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 0.8)
                    )

                VStack(alignment: .leading, spacing: 6) {
                    Text(title.isEmpty ? uiText("正在播放", "Now Playing") : title)
                        .font(.headline)
                        .lineLimit(2)
                        .foregroundStyle(.white)
                    HStack(spacing: 8) {
                        if let audio = controller.audioTracks.first(where: \.isSelected) {
                            Text(MediaTrackFormatter.displayTitle(for: audio))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if controller.abLoopA != nil {
                            Text(controller.abLoopB != nil ? "A-B" : "A…")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.25), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text("\(PlaybackTimeFormatter.format(isScrubbing ? scrubPosition : controller.currentTime)) / \(PlaybackTimeFormatter.format(controller.duration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.72))
                }
                Spacer(minLength: 0)
            }

            // 实时频谱可视化条（联动播放状态、音量与 10 段 EQ 增益）
            AudioSpectrumVisualizerBar(
                isPlaying: controller.state.isPlaying && !controller.isMuted && controller.volume > 0.01,
                volume: Double(controller.volume),
                eqBands: controller.tuning.eqBands
            )
            .frame(height: 30)

            // 进度滑块（tvOS 使用只读进度条 + 遥控快进退按钮）
            #if os(tvOS)
            VStack(spacing: 8) {
                ProgressView(value: min(max(controller.currentTime, 0), max(controller.duration, 1)), total: max(controller.duration, 1))
                HStack(spacing: 24) {
                    Button {
                        controller.seekBy(delta: -PlaybackTimeFormatter.configuredSkipSeconds, exact: !PlaybackTimeFormatter.preferKeyframeSeek)
                    } label: {
                        Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: false))
                    }
                    Button {
                        controller.seekBy(delta: PlaybackTimeFormatter.configuredSkipSeconds, exact: !PlaybackTimeFormatter.preferKeyframeSeek)
                    } label: {
                        Image(systemName: PlaybackTimeFormatter.skipSymbol(forward: true))
                    }
                }
            }
            #else
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubPosition : controller.currentTime },
                    set: { val in
                        scrubPosition = val
                        if !isScrubbing { controller.seek(to: val, exact: false) }
                    }
                ),
                in: 0...max(controller.duration, 1),
                onEditingChanged: { editing in
                    if editing && !isScrubbing {
                        scrubPosition = controller.currentTime
                    }
                    isScrubbing = editing
                    if !editing {
                        controller.seek(to: scrubPosition, exact: true)
                    }
                }
            )
            .controlSize(.small)
            #endif

            // 主播控按钮行
            HStack(spacing: 20) {
                Button {
                    _ = controller.cycleLoopMode()
                } label: {
                    Image(systemName: controller.loopMode.systemImage)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(controller.loopMode == .none ? Color.white.opacity(0.55) : Color.accentColor)
                }
                #if !os(tvOS)
                .buttonStyle(.plain)
                #endif

                Button {
                    onPrevious?()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 16, weight: .medium))
                }
                #if !os(tvOS)
                .buttonStyle(.plain)
                #endif
                .disabled(onPrevious == nil)

                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.state.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 36, weight: .semibold))
                }
                #if !os(tvOS)
                .buttonStyle(.plain)
                #endif

                Button {
                    onNext?()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 16, weight: .medium))
                }
                #if !os(tvOS)
                .buttonStyle(.plain)
                #endif
                .disabled(onNext == nil)

                Button {
                    showingPlaylist.toggle()
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(showingPlaylist ? Color.accentColor : Color.white.opacity(0.75))
                }
                #if !os(tvOS)
                .buttonStyle(.plain)
                #endif
                .disabled(queue.labels.count <= 1)
            }
            .foregroundStyle(.white)

            // 音量条（仅 macOS 使用应用内音量；iOS 沿用系统硬件音量，避免静音后退回视频模式无法通过实体键恢复）
            #if os(macOS)
            HStack(spacing: 10) {
                Button { controller.toggleMute() } label: {
                    Image(systemName: controller.isMuted || controller.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                Slider(
                    value: Binding(
                        get: { controller.isMuted ? 0 : Double(controller.volume) },
                        set: { controller.setVolume(Float($0)) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)
            }
            #endif

            // 可折叠内嵌播放列表
            if showingPlaylist && queue.labels.count > 1 {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(queue.labels.indices, id: \.self) { idx in
                            Button {
                                queue.select(idx)
                            } label: {
                                HStack {
                                    Text("\(idx + 1).")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, alignment: .trailing)
                                    Text(queue.labels[idx])
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    if idx == queue.selected {
                                        Image(systemName: "waveform")
                                            .font(.caption2)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
        }
        #if os(tvOS)
        .onPlayPauseCommand {
            controller.togglePlayPause()
        }
        .onExitCommand {
            onExitMusicMode()
        }
        #endif
        .padding(20)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.45).clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
        .colorScheme(.dark)
    }

    @ViewBuilder
    private var artworkThumbnail: some View {
        #if os(macOS)
        if let artworkData, let nsImage = NSImage(data: artworkData) {
            Image(nsImage: nsImage).resizable().scaledToFill()
        } else {
            placeholderArtwork
        }
        #else
        if let artworkData, let uiImage = UIImage(data: artworkData) {
            Image(uiImage: uiImage).resizable().scaledToFill()
        } else {
            placeholderArtwork
        }
        #endif
    }

    private var placeholderArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.45), Color.black.opacity(0.85)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.note.list")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
        }
    }
}

/// 音频模式多频段频谱可视化条（响应播放状态、静音音量与 10 段 EQ 增益曲线）。
private struct AudioSpectrumVisualizerBar: View {
    let isPlaying: Bool
    let volume: Double
    let eqBands: [Int]

    private func barHeight(index idx: Int, time t: TimeInterval) -> CGFloat {
        guard isPlaying else { return 4 }
        let bandIndex = min(max(0, idx / 2), max(0, eqBands.count - 1))
        let eqBoost = eqBands.indices.contains(bandIndex) ? (1.0 + Double(eqBands[bandIndex]) / 24.0) : 1.0
        let p1 = sin(t * (4.2 + Double(idx % 5) * 0.85) + Double(idx) * 0.72)
        let p2 = cos(t * (2.6 + Double(idx % 3) * 1.15) - Double(idx) * 0.43)
        let raw = 0.25 + 0.55 * abs(p1 * 0.65 + p2 * 0.35)
        let level = min(1.0, max(0.10, raw * max(0.35, volume) * eqBoost))
        return CGFloat(max(3.0, 28.0 * level))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !isPlaying)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(0..<20, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.45)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: barHeight(index: idx, time: t))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}
