import CoreGraphics
import CorePlayer
import SwiftUI

struct ScrubThumbnailOverlay: View {
    let image: CGImage?
    let seconds: Double

    var body: some View {
        VStack(spacing: 4) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 144, height: 81)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(.white.opacity(0.28), lineWidth: 0.8)
                    )
            }
            Text(PlaybackTimeFormatter.format(seconds))
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.black.opacity(0.75), in: Capsule())
        }
        .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
        .allowsHitTesting(false)
    }
}
