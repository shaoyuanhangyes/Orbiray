import CorePlayer
import SwiftUI

/// tvOS Siri Remote 焦点友好播控条（M1 基础骨架，M3 深度打磨）。
public struct TVHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    public var title: String

    @State private var subtitles = false
    @State private var showingRate = false
    @State private var showingAudio = false
    @FocusState private var focusedControl: Control?

    private enum Control: Hashable {
        case back10
        case playPause
        case forward10
        case subtitles
    }

    public init(controller: PlayerSessionController, title: String = "") {
        self.controller = controller
        self.title = title
    }

    public var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 16) {
                HStack {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text("\(PlaybackTimeFormatter.format(controller.currentTime)) / \(PlaybackTimeFormatter.format(controller.duration))")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                ProgressView(value: controller.duration > 0 ? min(controller.currentTime / controller.duration, 1.0) : 0)

                HStack(spacing: 28) {
                    Button {
                        controller.seekBy(delta: -10, exact: false)
                    } label: {
                        Image(systemName: "gobackward.10")
                    }
                    .focused($focusedControl, equals: .back10)

                    Button {
                        controller.togglePlayPause()
                    } label: {
                        Image(systemName: controller.state.isPlaying ? "pause.fill" : "play.fill")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .focused($focusedControl, equals: .playPause)

                    Button {
                        controller.seekBy(delta: 10, exact: false)
                    } label: {
                        Image(systemName: "goforward.10")
                    }
                    .focused($focusedControl, equals: .forward10)

                    #if os(tvOS)
                    PlaybackChoiceMenus(controller: controller, showingRate: $showingRate, showingAudio: $showingAudio)
                    Button(uiText("字幕"), systemImage: "captions.bubble") { subtitles = true }
                        .focused($focusedControl, equals: .subtitles)
                        .sheet(isPresented: $subtitles) { SubtitleSheet(controller: controller) }
                    #endif
                }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(32)
        }
        .onAppear {
            focusedControl = .playPause
        }
    }
}
