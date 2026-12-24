import CorePlayer
import SwiftUI

/// 三端通用的播完倒计时连播浮层（Up Next）：支持立即播放下一集或随时取消。
public struct UpNextOverlay: View {
    public let nextTitle: String
    public let secondsRemaining: Int
    public let onPlayNow: () -> Void
    public let onCancel: () -> Void

    #if os(tvOS)
    private enum FocusTarget: Hashable { case playNow, cancel }
    @FocusState private var focused: FocusTarget?
    #endif

    public init(
        nextTitle: String,
        secondsRemaining: Int,
        onPlayNow: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.nextTitle = nextTitle
        self.secondsRemaining = secondsRemaining
        self.onPlayNow = onPlayNow
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "forward.end.fill")
                    .foregroundStyle(.white.opacity(0.9))
                Text(uiText("即将播放下一集（\(max(0, secondsRemaining)) 秒）", "Up Next in \(max(0, secondsRemaining))s"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .monospacedDigit()
            }

            Text(nextTitle)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)

            HStack(spacing: 12) {
                Button(action: onPlayNow) {
                    Label(uiText("立即播放", "Play Now"), systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                #if os(tvOS)
                .focused($focused, equals: .playNow)
                #endif

                Button(action: onCancel) {
                    Text(uiText("取消", "Cancel"))
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                #if os(tvOS)
                .focused($focused, equals: .cancel)
                #endif
            }
        }
        .padding(18)
        .frame(maxWidth: 360, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.white.opacity(0.18), lineWidth: 1)
        )
        .colorScheme(.dark)
        .shadow(color: .black.opacity(0.45), radius: 16, y: 8)
        #if os(tvOS)
        .onAppear { focused = .playNow }
        .onExitCommand { onCancel() }
        #endif
    }
}
