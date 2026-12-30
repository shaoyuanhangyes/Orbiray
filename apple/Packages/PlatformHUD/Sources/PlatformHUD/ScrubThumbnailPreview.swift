import CoreGraphics
import CorePlayer
import SwiftUI

struct ScrubThumbnailOverlay: View {
    let image: CGImage?
    let seconds: Double
    var chapterTitle: String? = nil
    var deltaSeconds: Double? = nil

    var body: some View {
        VStack(spacing: 5) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 152, height: 86)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(.white.opacity(0.28), lineWidth: 0.8)
                    )
            }
            if let chapterTitle, !chapterTitle.isEmpty {
                Text(chapterTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.72), in: Capsule())
            }
            HStack(spacing: 6) {
                Text(PlaybackTimeFormatter.format(seconds))
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.white)
                if let deltaSeconds, abs(deltaSeconds) >= 1 {
                    Text("(\(PlaybackTimeFormatter.formatDelta(deltaSeconds)))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.78))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.black.opacity(0.78), in: Capsule())
        }
        .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
        .allowsHitTesting(false)
    }
}
