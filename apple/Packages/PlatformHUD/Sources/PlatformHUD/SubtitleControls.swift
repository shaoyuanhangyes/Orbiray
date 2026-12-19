import CorePlayer
import SwiftUI
import UniformTypeIdentifiers

struct SubtitleControls: View {
    @ObservedObject var controller: PlayerSessionController
    var onLoadExternalSubtitle: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(uiText("字幕轨道"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onLoadExternalSubtitle {
                    Button {
                        onLoadExternalSubtitle()
                    } label: {
                        Label(uiText("加载外挂字幕…"), systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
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

            HStack {
                Text(uiText("字幕延迟"))
                    .font(.caption)
                Spacer()
                Button("-0.1s") { controller.setSubtitleDelay(controller.subtitleDelay - 0.1) }
                Text(String(format: "%+.1fs", controller.subtitleDelay))
                    .font(.caption.monospacedDigit())
                    .fixedSize()
                Button("+0.1s") { controller.setSubtitleDelay(controller.subtitleDelay + 0.1) }
            }

        }
    }
}

#if os(iOS) || os(tvOS)
struct SubtitleSheet: View {
    @ObservedObject var controller: PlayerSessionController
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
                SubtitleControls(controller: controller, onLoadExternalSubtitle: { importing = true })
                    .padding(.horizontal)
                #else
                SubtitleControls(controller: controller, onLoadExternalSubtitle: nil).padding()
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
