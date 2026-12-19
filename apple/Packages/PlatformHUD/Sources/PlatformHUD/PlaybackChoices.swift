import CorePlayer
import SwiftUI

struct AudioTrackButtons: View {
    @ObservedObject var controller: PlayerSessionController

    var body: some View {
        if controller.audioTracks.isEmpty {
            Text(uiText("暂无可选音轨")).foregroundStyle(.secondary)
        }
        ForEach(controller.audioTracks) { track in
            Button { controller.selectAudioTrack(id: track.id) } label: {
                HStack {
                    let title = track.title.hasPrefix("Track ") ? uiText("音轨 \(track.id)", "Audio \(track.id)") : track.title
                    let detail = [track.language, track.codec?.uppercased()].compactMap { $0 }
                        .filter { !$0.isEmpty && $0 != title }
                    Text(([title] + detail).joined(separator: " · "))
                    Spacer()
                    if track.isSelected { Image(systemName: "checkmark") }
                }.contentShape(Rectangle())
            }
        }
    }
}

struct PlaybackRateButtons: View {
    @ObservedObject var controller: PlayerSessionController

    @ViewBuilder var options: some View {
        ForEach(PlaybackTimeFormatter.standardRates, id: \.self) { rate in
            let selected = abs(controller.playbackRate - rate) < 0.01
            Button { controller.setRate(rate) } label: {
                HStack {
                    Text(PlaybackTimeFormatter.formatRate(rate))
                    #if !os(macOS)
                    Spacer()
                    #endif
                    if selected { Image(systemName: "checkmark") }
                }
            }
        }
    }

    var body: some View {
        #if os(macOS)
        HStack(spacing: 6) { options }.controlSize(.small).buttonStyle(.borderless)
        #else
        options
        #endif
    }
}

#if os(iOS) || os(tvOS)
struct PlaybackChoiceMenus: View {
    @ObservedObject var controller: PlayerSessionController

    @Binding var showingRate: Bool
    @Binding var showingAudio: Bool

    private func panel<Options: View>(_ title: String, visible: Binding<Bool>, @ViewBuilder options: () -> Options) -> some View {
        VStack {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button(uiText("完成")) { visible.wrappedValue = false }
            }.padding()
            List { options() }
        }
        .foregroundStyle(.primary)
        .tint(.orange)
    }

    var body: some View {
        Button { showingRate = true } label: {
            Text(PlaybackTimeFormatter.formatRate(controller.playbackRate))
                .monospacedDigit().frame(minWidth: 52, minHeight: 44)
        }
        .accessibilityLabel(uiText("播放倍速"))
        .accessibilityValue(PlaybackTimeFormatter.formatRate(controller.playbackRate))
        .sheet(isPresented: $showingRate) {
            panel(uiText("播放倍速"), visible: $showingRate) { PlaybackRateButtons(controller: controller) }
        }
        Button { showingAudio = true } label: {
            #if os(tvOS)
            Label(uiText("音轨"), systemImage: "waveform")
            #else
            Image(systemName: "waveform").font(.title3).frame(width: 44, height: 44)
            #endif
        }
        .accessibilityLabel(uiText("音轨"))
        .accessibilityValue(controller.audioTracks.first(where: { $0.isSelected })?.title ?? "")
        .sheet(isPresented: $showingAudio) {
            panel(uiText("音轨"), visible: $showingAudio) { AudioTrackButtons(controller: controller) }
        }
    }
}
#endif
