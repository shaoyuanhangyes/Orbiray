import SwiftUI

/// 菜单栏与工具栏模板标志：按品牌资产规范从 App 主包读取 `OrbirayMark`。
public struct OrbirayMarkView: View {
    public var size: CGFloat

    public init(size: CGFloat = 18) {
        self.size = size
    }

    public var body: some View {
        Image("OrbirayMark", bundle: .main)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel("Orbiray")
    }
}

public struct MediaSpecBadges: View {
    public let resolution: String?
    public let hdrType: String?
    public let videoCodec: String?
    public let audioCodec: String?

    public init(
        resolution: String? = nil,
        hdrType: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil
    ) {
        self.resolution = resolution
        self.hdrType = hdrType
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
    }

    public var badgeLabels: [String] {
        var result: [String] = []
        if let resolution, !resolution.isEmpty {
            result.append(resolution.uppercased())
        }
        if let hdrType, !hdrType.isEmpty {
            switch hdrType.lowercased() {
            case "dolby_vision": result.append("Dolby Vision")
            case "hdr10": result.append("HDR10")
            default: result.append(hdrType.uppercased())
            }
        }
        if let videoCodec, !videoCodec.isEmpty {
            result.append(videoCodec.uppercased())
        }
        if let audioCodec, !audioCodec.isEmpty {
            switch audioCodec.lowercased() {
            case "atmos": result.append("Dolby Atmos")
            default: result.append(audioCodec.uppercased())
            }
        }
        return result
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(badgeLabels, id: \.self) { label in
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(.primary.opacity(0.15), lineWidth: 0.6)
                    )
            }
        }
    }
}
