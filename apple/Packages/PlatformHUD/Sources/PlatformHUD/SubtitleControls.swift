import CorePlayer
import SwiftUI
import UniformTypeIdentifiers

struct SubtitleControls: View {
    @ObservedObject var controller: PlayerSessionController
    var onLoadExternalSubtitle: (() -> Void)?
    var onSearchOnlineSubtitle: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text(uiText("字幕轨道"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onSearchOnlineSubtitle {
                    Button {
                        onSearchOnlineSubtitle()
                    } label: {
                        Label(uiText("在线字幕", "Online Subs"), systemImage: "globe")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!controller.supportsExternalSubtitleImport)
                }
                if let onLoadExternalSubtitle {
                    Button {
                        onLoadExternalSubtitle()
                    } label: {
                        Label(uiText("加载外挂字幕…"), systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!controller.supportsExternalSubtitleImport)
                }
            }

            Button {
                controller.selectSubtitleTrack(id: -1)
            } label: {
                HStack {
                    Text(uiText("关闭字幕"))
                    Spacer()
                    if controller.subtitleTracks.allSatisfy({ !$0.isSelected }) {
                        Image(systemName: "checkmark")
                    }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ForEach(controller.subtitleTracks) { track in
                Button {
                    controller.selectSubtitleTrack(id: track.id)
                } label: {
                    HStack {
                        Text(track.title.hasPrefix("Track ") ? uiText("内嵌字幕", "Embedded") + " \(track.id) · " + (track.codec?.uppercased() ?? uiText("未知格式", "Unknown")) : track.title.replacingOccurrences(of: "外挂 · ", with: uiText("外挂 · ")))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .help(track.title)
                        Spacer()
                        if track.isSelected {
                            Image(systemName: "checkmark")
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            ForEach(controller.subtitleChoices) { choice in
                if !controller.subtitleTracks.contains(where: { $0.title == "外挂 · " + choice.name }) {
                    Button { controller.choose(choice) } label: {
                        HStack {
                            Text("外挂 · " + choice.name).lineLimit(2).truncationMode(.middle)
                            Spacer()
                            if controller.fetchingChoice == choice.id { ProgressView() }
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(uiText("字幕延迟"))
                        .font(.caption)
                    Spacer()
                    Button("-0.1s") { controller.setSubtitleDelay(controller.subtitleDelay - 0.1) }
                    Text(String(format: "%+.1fs", controller.subtitleDelay))
                        .font(.caption.monospacedDigit())
                        .fixedSize()
                    Button("+0.1s") { controller.setSubtitleDelay(controller.subtitleDelay + 0.1) }
                    if abs(controller.subtitleDelay) > 0.01 {
                        Button(uiText("重置", "Reset")) { controller.setSubtitleDelay(0) }
                            .font(.caption)
                    }
                }

                HStack {
                    Text(uiText("音轨延迟"))
                        .font(.caption)
                    Spacer()
                    Button("-0.1s") { controller.setAudioDelay(controller.audioDelay - 0.1) }
                    Text(String(format: "%+.1fs", controller.audioDelay))
                        .font(.caption.monospacedDigit())
                        .fixedSize()
                    Button("+0.1s") { controller.setAudioDelay(controller.audioDelay + 0.1) }
                    if abs(controller.audioDelay) > 0.01 {
                        Button(uiText("重置", "Reset")) { controller.setAudioDelay(0) }
                            .font(.caption)
                    }
                }

                if !controller.supportsDelayAdjustment {
                    Text(uiText("当前 AV 内核不支持音轨/字幕延迟调整", "Audio/subtitle delay unavailable on AVPlayer"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!controller.supportsDelayAdjustment)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(uiText("字幕字号", "Subtitle Size"))
                        .font(.caption)
                    Spacer()
                    ForEach([85, 100, 125, 150], id: \.self) { size in
                        Button("\(size)%") { controller.applySubtitleStyle(size: size) }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(controller.subtitleScalePercent == size ? Color.accentColor : Color.secondary)
                    }
                }

                HStack {
                    Text(uiText("字幕颜色", "Subtitle Color"))
                        .font(.caption)
                    Spacer()
                    ForEach([
                        ("#FFFFFF", Color.white, "白"),
                        ("#FFE066", Color(red: 1.0, green: 0.878, blue: 0.4), "黄"),
                        ("#66E0FF", Color(red: 0.4, green: 0.878, blue: 1.0), "青"),
                        ("#7AE582", Color(red: 0.478, green: 0.898, blue: 0.51), "绿")
                    ], id: \.0) { preset in
                        Button {
                            controller.applySubtitleStyle(color: preset.0)
                        } label: {
                            Circle()
                                .fill(preset.1)
                                .frame(width: 18, height: 18)
                                .overlay(
                                    Circle().stroke(controller.subtitleColorHex == preset.0 ? Color.accentColor : Color.white.opacity(0.45),
                                                    lineWidth: controller.subtitleColorHex == preset.0 ? 2 : 0.8)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(preset.2)
                    }
                }

                HStack {
                    Text(uiText("描边宽度", "Outline Width"))
                        .font(.caption)
                    Spacer()
                    Button("-") { controller.applySubtitleStyle(border: controller.subtitleBorderSize - 1) }
                    Text("\(controller.subtitleBorderSize)")
                        .font(.caption.monospacedDigit())
                        .frame(width: 24, alignment: .center)
                    Button("+") { controller.applySubtitleStyle(border: controller.subtitleBorderSize + 1) }
                }

                Toggle(uiText("强制覆盖 ASS 样式", "Override ASS Style"), isOn: Binding(
                    get: { controller.subtitleOverrideASS },
                    set: { controller.applySubtitleStyle(overrideASS: $0) }
                ))
                .font(.caption)

                HStack {
                    if !controller.supportsSubtitleStyling {
                        Text(uiText("当前 AV 内核不支持字幕样式调整", "Style unavailable on AVPlayer"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(uiText("还原样式", "Reset Style")) {
                        controller.resetSubtitleStyle()
                    }
                    .font(.caption)
                }
            }
            .disabled(!controller.supportsSubtitleStyling)

        }
    }
}

#if os(iOS) || os(tvOS)
struct SubtitleSheet: View {
    @ObservedObject var controller: PlayerSessionController
    var onSearchOnlineSubtitle: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var importError = false

    var body: some View {
        VStack {
            HStack {
                Text(uiText("字幕")).font(.headline)
                Spacer()
                Button(uiText("完成")) { dismiss() }
            }.padding()
            ScrollView {
                #if os(iOS)
                SubtitleControls(
                    controller: controller,
                    onLoadExternalSubtitle: { importing = true },
                    onSearchOnlineSubtitle: onSearchOnlineSubtitle.map { action in
                        {
                            dismiss()
                            action()
                        }
                    }
                )
                    .padding(.horizontal)
                #else
                SubtitleControls(
                    controller: controller,
                    onLoadExternalSubtitle: nil,
                    onSearchOnlineSubtitle: onSearchOnlineSubtitle.map { action in
                        {
                            dismiss()
                            action()
                        }
                    }
                ).padding()
                #endif
                if let error = controller.subtitleError { Text(error).foregroundStyle(.orange) }
            }
        }
        .padding(.bottom)
        #if os(iOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                guard ["ass","ssa","srt","vtt","smi","sami","sub","sup"].contains(url.pathExtension.lowercased()) else {
                    importError = true
                    return
                }
                try controller.importSubtitle(url)
            } catch { importError = true }
        }
        .alert(uiText("无法导入字幕，请选择可读取的字幕文件"), isPresented: $importError) { Button(uiText("好")) {} }
        #endif
    }
}
#endif
