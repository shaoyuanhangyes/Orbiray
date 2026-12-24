import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
public final class OrbirayTheme: ObservableObject {
    public static let shared = OrbirayTheme()

    public static let defaultRed: Double = 0.259   // #42
    public static let defaultGreen: Double = 0.522 // #85
    public static let defaultBlue: Double = 0.957  // #F4

    private static let keyR = "orbiray.theme.r"
    private static let keyG = "orbiray.theme.g"
    private static let keyB = "orbiray.theme.b"

    @Published public var red: Double { didSet { save() } }
    @Published public var green: Double { didSet { save() } }
    @Published public var blue: Double { didSet { save() } }

    public var accent: Color {
        Color(red: red, green: green, blue: blue)
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X",
               Int((red * 255).rounded()),
               Int((green * 255).rounded()),
               Int((blue * 255).rounded()))
    }

    private init() {
        let d = UserDefaults.standard
        if d.object(forKey: Self.keyR) != nil,
           d.object(forKey: Self.keyG) != nil,
           d.object(forKey: Self.keyB) != nil {
            self.red = min(max(d.double(forKey: Self.keyR), 0), 1)
            self.green = min(max(d.double(forKey: Self.keyG), 0), 1)
            self.blue = min(max(d.double(forKey: Self.keyB), 0), 1)
        } else {
            self.red = Self.defaultRed
            self.green = Self.defaultGreen
            self.blue = Self.defaultBlue
        }
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(red, forKey: Self.keyR)
        d.set(green, forKey: Self.keyG)
        d.set(blue, forKey: Self.keyB)
    }

    public func setRGB(r: Double, g: Double, b: Double) {
        red = min(max(r, 0), 1)
        green = min(max(g, 0), 1)
        blue = min(max(b, 0), 1)
    }

    public func setColor(_ color: Color) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if canImport(UIKit)
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        setRGB(r: Double(r), g: Double(g), b: Double(b))
        #elseif canImport(AppKit)
        if let srgb = NSColor(color).usingColorSpace(.sRGB) {
            srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
            setRGB(r: Double(r), g: Double(g), b: Double(b))
        }
        #endif
    }

    public func reset() {
        setRGB(r: Self.defaultRed, g: Self.defaultGreen, b: Self.defaultBlue)
    }
}

public extension Color {
    /// 全局主题强调色（默认 Gemini 品牌蓝 #4285F4，可在设置中自定义 RGB）。
    @MainActor static var orbirayAccent: Color {
        OrbirayTheme.shared.accent
    }
}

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
