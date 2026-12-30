import CorePlayer
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct SubtitleControls: View {
    @ObservedObject var controller: PlayerSessionController
    var onLoadExternalSubtitle: (() -> Void)?
    var onSearchOnlineSubtitle: (() -> Void)? = nil
    var onOpenSubtitleBrowser: (() -> Void)? = nil

    private static var availableSubtitleFonts: [String] {
        var curated = ["PingFang SC", "Hiragino Sans GB", "Heiti SC", "Songti SC", "SF Pro", "Helvetica Neue", "Arial"]
        #if os(macOS)
        let installed = Set(NSFontManager.shared.availableFontFamilies)
        curated = curated.filter { installed.contains($0) }
        #else
        let installed = Set(UIFont.familyNames)
        curated = curated.filter { installed.contains($0) }
        #endif
        return curated
    }

    private static var colorPresets: [(hex: String, color: Color, name: String)] {
        [
            ("#FFFFFF", Color.white, uiText("白色", "White")),
            ("#FFE066", Color(red: 1.0, green: 0.878, blue: 0.4), uiText("暖黄", "Yellow")),
            ("#66E0FF", Color(red: 0.4, green: 0.878, blue: 1.0), uiText("青蓝", "Cyan")),
            ("#7AE582", Color(red: 0.478, green: 0.898, blue: 0.51), uiText("浅绿", "Green"))
        ]
    }

    private func formattedTrackTitle(_ track: MediaTrack) -> String {
        if track.title.hasPrefix("外挂 · ") {
            return uiText("外挂 · ", "External · ") + track.title.dropFirst(5)
        }
        if track.title.hasPrefix("Track ") {
            let lang = MediaTrackFormatter.localizedLanguageName(for: track.language)
            let codec = MediaTrackFormatter.formattedCodec(track.codec)
            let head = lang ?? (uiText("内嵌字幕", "Embedded") + " \(track.id)")
            var parts = [head]
            if let codec { parts.append(codec) }
            if track.isForced { parts.append(uiText("强制", "Forced")) }
            if track.isHearingImpaired { parts.append("SDH") }
            return parts.joined(separator: " · ")
        }
        return MediaTrackFormatter.displayTitle(for: track)
    }

    private static func swiftUIColor(fromHex hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return .white }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private static func hexString(from color: Color) -> String? {
        #if os(macOS)
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let r = Int((max(0, min(1, ns.redComponent)) * 255).rounded())
        let g = Int((max(0, min(1, ns.greenComponent)) * 255).rounded())
        let b = Int((max(0, min(1, ns.blueComponent)) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
        #else
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return String(
            format: "#%02X%02X%02X",
            Int((max(0, min(1, r)) * 255).rounded()),
            Int((max(0, min(1, g)) * 255).rounded()),
            Int((max(0, min(1, b)) * 255).rounded())
        )
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(uiText("字幕轨道", "Subtitles"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if onOpenSubtitleBrowser != nil || onSearchOnlineSubtitle != nil || onLoadExternalSubtitle != nil {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            if let onOpenSubtitleBrowser {
                                Button {
                                    onOpenSubtitleBrowser()
                                } label: {
                                    Label(uiText("字幕浏览器", "Browser"), systemImage: "text.alignleft")
                                        .font(.caption)
                                }
                                #if !os(tvOS)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                #endif
                            }
                            if let onSearchOnlineSubtitle {
                                Button {
                                    onSearchOnlineSubtitle()
                                } label: {
                                    Label(uiText("在线字幕", "Online Subs"), systemImage: "globe")
                                        .font(.caption)
                                }
                                #if !os(tvOS)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                #endif
                                .disabled(!controller.supportsExternalSubtitleImport)
                            }
                            if let onLoadExternalSubtitle {
                                Button {
                                    onLoadExternalSubtitle()
                                } label: {
                                    Label(uiText("外挂字幕…", "External…"), systemImage: "plus.circle")
                                        .font(.caption)
                                }
                                #if !os(tvOS)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                #endif
                                .disabled(!controller.supportsExternalSubtitleImport)
                            }
                        }
                    }
                }
            }

            rowButton(
                title: uiText("关闭字幕", "Off"),
                selected: controller.subtitleTracks.allSatisfy({ !$0.isSelected })
            ) {
                controller.selectSubtitleTrack(id: -1)
            }

            ForEach(controller.subtitleTracks) { track in
                let label = formattedTrackTitle(track)
                rowButton(title: label, selected: track.isSelected) {
                    controller.selectSubtitleTrack(id: track.id)
                }
                #if os(macOS)
                .help(track.title)
                #endif
            }

            ForEach(controller.subtitleChoices) { choice in
                if !controller.subtitleTracks.contains(where: { $0.title == "外挂 · " + choice.name }) {
                    Button { controller.choose(choice) } label: {
                        HStack {
                            Text(uiText("外挂 · ", "External · ") + choice.name)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Spacer()
                            if controller.fetchingChoice == choice.id { ProgressView() }
                        }
                        .contentShape(Rectangle())
                    }
                    #if !os(tvOS)
                    .buttonStyle(.plain)
                    #endif
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                delayRow(
                    label: uiText("字幕延迟", "Subtitle Delay"),
                    value: controller.subtitleDelay,
                    set: controller.setSubtitleDelay
                )
                delayRow(
                    label: uiText("音轨延迟", "Audio Delay"),
                    value: controller.audioDelay,
                    set: controller.setAudioDelay
                )

                // 上/下一句字幕跳转与单句复读（对标 PotPlayer）
                HStack(spacing: 8) {
                    Text(uiText("按句导航", "Line Jump"))
                        .font(.caption)
                    Spacer()
                    Button {
                        _ = controller.seekSubtitle(delta: -1)
                    } label: {
                        Label(uiText("上句", "Prev"), systemImage: "chevron.left")
                            .font(.caption)
                    }
                    Button {
                        _ = controller.toggleSentenceRepeat()
                    } label: {
                        Label(
                            controller.sentenceRepeatCue != nil ? uiText("复读中", "Looping") : uiText("复读", "Repeat"),
                            systemImage: "repeat.1"
                        )
                        .font(.caption)
                        .foregroundStyle(controller.sentenceRepeatCue != nil ? Color.accentColor : Color.primary)
                    }
                    Button {
                        _ = controller.seekSubtitle(delta: 1)
                    } label: {
                        Label(uiText("下句", "Next"), systemImage: "chevron.right")
                            .font(.caption)
                    }
                }

                if controller.supportsMPVTuning {
                    HStack(spacing: 8) {
                        Text(uiText("时间轴拉伸", "FPS Stretch"))
                            .font(.caption)
                        Spacer(minLength: 8)
                        #if os(tvOS)
                        Button(String(format: "%.3fx", controller.tuning.subtitleSpeed)) {
                            let all = SubtitleSpeedPreset.allCases
                            let curIdx = all.firstIndex(where: { abs($0.factor - controller.tuning.subtitleSpeed) < 0.0005 }) ?? 0
                            let next = all[(curIdx + 1) % all.count]
                            _ = controller.setSubtitleSpeed(next.factor)
                        }
                        .font(.caption.monospacedDigit())
                        #else
                        Menu {
                            ForEach(SubtitleSpeedPreset.allCases) { preset in
                                Button {
                                    _ = controller.setSubtitleSpeed(preset.factor)
                                } label: {
                                    if abs(preset.factor - controller.tuning.subtitleSpeed) < 0.0005 {
                                        Label(preset.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(preset.displayName)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(String(format: "%.3fx", controller.tuning.subtitleSpeed))
                                    .font(.caption.monospacedDigit())
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(Color.accentColor)
                        }
                        #if os(macOS)
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        #endif
                        #endif
                    }
                }

                if !controller.supportsDelayAdjustment {
                    HStack(spacing: 8) {
                        Text(uiText("当前 AV 内核不支持延迟调整", "Delay unavailable on AVPlayer"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if controller.mpvBackend.isAvailable {
                            Button(uiText("切换 MPV", "Switch to MPV")) {
                                controller.enableAdvancedPlayback()
                            }
                            .font(.caption2.weight(.semibold))
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(uiText("字幕字号", "Size"))
                        .font(.caption)
                    Spacer()
                    ForEach([75, 85, 100, 125, 150], id: \.self) { size in
                        Button("\(size)%") { controller.applySubtitleStyle(size: size) }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(controller.subtitleScalePercent == size ? Color.accentColor : Color.secondary)
                    }
                }

                HStack {
                    Text(uiText("字幕颜色", "Color"))
                        .font(.caption)
                    Spacer()
                    ForEach(Self.colorPresets, id: \.hex) { preset in
                        Button {
                            controller.applySubtitleStyle(color: preset.hex)
                        } label: {
                            #if os(tvOS)
                            HStack(spacing: 6) {
                                Circle().fill(preset.color).frame(width: 20, height: 20)
                                Text(preset.name).font(.caption)
                                if controller.subtitleColorHex == preset.hex {
                                    Image(systemName: "checkmark").font(.caption2)
                                }
                            }
                            #else
                            Circle()
                                .fill(preset.color)
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle().stroke(
                                        controller.subtitleColorHex == preset.hex ? Color.accentColor : Color.white.opacity(0.45),
                                        lineWidth: controller.subtitleColorHex == preset.hex ? 2.2 : 0.8
                                    )
                                )
                            #endif
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
                        .accessibilityLabel(preset.name)
                    }
                    #if !os(tvOS)
                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { Self.swiftUIColor(fromHex: controller.subtitleColorHex) },
                            set: { picked in
                                if let hex = Self.hexString(from: picked) {
                                    controller.applySubtitleStyle(color: hex)
                                }
                            }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                    .frame(width: 24, height: 24)
                    #endif
                }

                HStack {
                    Text(uiText("背景不透明度", "Background"))
                        .font(.caption)
                    Spacer()
                    ForEach([0, 25, 50, 75], id: \.self) { opacity in
                        Button("\(opacity)%") { controller.applySubtitleStyle(backOpacity: opacity) }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(controller.subtitleBackOpacityPercent == opacity ? Color.accentColor : Color.secondary)
                    }
                }

                if controller.supportsMPVTuning {
                    #if os(tvOS)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(uiText("字幕字体", "Font")).font(.caption)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                Button(uiText("内置 Noto Sans CJK", "Bundled Noto Sans CJK")) {
                                    controller.applySubtitleStyle(fontFamily: "")
                                }
                                .font(.caption)
                                .foregroundStyle(controller.tuning.subtitleFontFamily.isEmpty ? Color.accentColor : Color.secondary)
                                ForEach(Self.availableSubtitleFonts, id: \.self) { family in
                                    Button(family) {
                                        controller.applySubtitleStyle(fontFamily: family)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(controller.tuning.subtitleFontFamily == family ? Color.accentColor : Color.secondary)
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(uiText("字符编码", "Encoding")).font(.caption)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(SubtitleEncodingOption.allCases) { enc in
                                    Button(enc.displayName) {
                                        controller.applySubtitleStyle(encoding: enc)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(controller.tuning.subtitleEncoding == enc ? Color.accentColor : Color.secondary)
                                }
                            }
                        }
                    }
                    #else
                    HStack(spacing: 8) {
                        Text(uiText("字幕字体", "Font"))
                            .font(.caption)
                            .layoutPriority(1)
                        Spacer(minLength: 8)
                        Menu {
                            Button {
                                controller.applySubtitleStyle(fontFamily: "")
                            } label: {
                                if controller.tuning.subtitleFontFamily.isEmpty {
                                    Label(uiText("内置 Noto Sans CJK", "Bundled Noto Sans CJK"), systemImage: "checkmark")
                                } else {
                                    Text(uiText("内置 Noto Sans CJK", "Bundled Noto Sans CJK"))
                                }
                            }
                            ForEach(Self.availableSubtitleFonts, id: \.self) { family in
                                Button {
                                    controller.applySubtitleStyle(fontFamily: family)
                                } label: {
                                    if controller.tuning.subtitleFontFamily == family {
                                        Label(family, systemImage: "checkmark")
                                    } else {
                                        Text(family)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(controller.tuning.subtitleFontFamily.isEmpty
                                     ? uiText("内置 Noto Sans CJK", "Bundled Noto Sans CJK")
                                     : controller.tuning.subtitleFontFamily)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(Color.accentColor)
                        }
                        #if os(macOS)
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        #endif
                        .frame(maxWidth: 185, alignment: .trailing)
                    }

                    HStack(spacing: 8) {
                        Text(uiText("字符编码", "Encoding"))
                            .font(.caption)
                            .layoutPriority(1)
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(SubtitleEncodingOption.allCases) { enc in
                                Button {
                                    controller.applySubtitleStyle(encoding: enc)
                                } label: {
                                    if controller.tuning.subtitleEncoding == enc {
                                        Label(enc.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(enc.displayName)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(controller.tuning.subtitleEncoding.displayName)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(Color.accentColor)
                        }
                        #if os(macOS)
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        #endif
                        .frame(maxWidth: 185, alignment: .trailing)
                    }
                    #endif

                    HStack {
                        Text(uiText("垂直位置", "Position"))
                            .font(.caption)
                        Spacer()
                        ForEach([85, 92, 96, 100], id: \.self) { pos in
                            Button("\(pos)%") { controller.applySubtitleStyle(position: pos) }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(controller.subtitlePositionPercent == pos ? Color.accentColor : Color.secondary)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(uiText("底部边距", "Bottom Margin"))
                            .font(.caption)
                        Spacer()
                        stepperButton("-") { controller.applySubtitleStyle(marginY: controller.tuning.subtitleMarginY - 6) }
                        Text("\(controller.tuning.subtitleMarginY)")
                            .font(.caption.monospacedDigit())
                            .frame(width: 28, alignment: .center)
                        stepperButton("+") { controller.applySubtitleStyle(marginY: controller.tuning.subtitleMarginY + 6) }
                    }

                    if controller.tuning.secondary >= 0 {
                        delayRow(
                            label: uiText("第二字幕延迟", "2nd Sub Delay"),
                            value: controller.tuning.secondarySubtitleDelay,
                            set: { controller.applySubtitleStyle(secondaryDelay: $0) }
                        )
                    }
                }

                if controller.supportsMPVTuning {
                    HStack(spacing: 6) {
                        Text(uiText("描边宽度", "Outline"))
                            .font(.caption)
                        Spacer()
                        stepperButton("-") { controller.applySubtitleStyle(border: controller.subtitleBorderSize - 1) }
                        Text("\(controller.subtitleBorderSize)")
                            .font(.caption.monospacedDigit())
                            .frame(width: 24, alignment: .center)
                        stepperButton("+") { controller.applySubtitleStyle(border: controller.subtitleBorderSize + 1) }
                    }

                    HStack(spacing: 6) {
                        Text(uiText("文字阴影", "Shadow"))
                            .font(.caption)
                        Spacer()
                        stepperButton("-") { controller.applySubtitleStyle(shadow: controller.subtitleShadowOffset - 1) }
                        Text("\(controller.subtitleShadowOffset)")
                            .font(.caption.monospacedDigit())
                            .frame(width: 24, alignment: .center)
                        stepperButton("+") { controller.applySubtitleStyle(shadow: controller.subtitleShadowOffset + 1) }
                    }

                    // HDR 字幕防刺眼压暗（sub-hdr-peak）
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(uiText("HDR 字幕亮度（防刺眼）", "HDR Subtitle Peak"))
                                .font(.caption)
                            Spacer()
                            Text(controller.tuning.subtitleHDRPeak == 0 ? uiText("自动", "Auto") : "\(controller.tuning.subtitleHDRPeak) nit")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 6) {
                            ForEach([0, 100, 150, 203, 300], id: \.self) { nit in
                                Button(nit == 0 ? uiText("自动", "Auto") : "\(nit)") {
                                    controller.applySubtitleStyle(hdrPeak: nit)
                                }
                                .font(.caption2.monospacedDigit().weight(controller.tuning.subtitleHDRPeak == nit ? .bold : .regular))
                                .foregroundStyle(controller.tuning.subtitleHDRPeak == nit ? Color.accentColor : Color.secondary)
                                #if !os(tvOS)
                                .buttonStyle(.plain)
                                .frame(maxWidth: .infinity, minHeight: 26)
                                .background(
                                    controller.tuning.subtitleHDRPeak == nit ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                #endif
                            }
                        }
                    }

                    // 位图字幕（PGS / VobSub / DVB）黑边定位、灰度与边缘柔化
                    Toggle(uiText("字幕移至底部黑边", "Place in Black Bars"), isOn: Binding(
                        get: { controller.tuning.subtitleUseMargins },
                        set: { controller.applySubtitleStyle(useMargins: $0) }
                    ))
                    .font(.caption)

                    Toggle(uiText("位图字幕转灰度（PGS / VobSub）", "Grayscale Bitmap Subs"), isOn: Binding(
                        get: { controller.tuning.subtitleGrayscale },
                        set: { controller.applySubtitleStyle(grayscale: $0) }
                    ))
                    .font(.caption)

                    HStack(spacing: 6) {
                        Text(uiText("位图边缘柔化", "Bitmap Smoothing"))
                            .font(.caption)
                        Spacer()
                        stepperButton("-") { controller.applySubtitleStyle(gauss: controller.tuning.subtitleGauss - 0.5) }
                        Text(String(format: "%.1f", controller.tuning.subtitleGauss))
                            .font(.caption.monospacedDigit())
                            .frame(width: 28, alignment: .center)
                        stepperButton("+") { controller.applySubtitleStyle(gauss: controller.tuning.subtitleGauss + 0.5) }
                    }
                } else {
                    Toggle(uiText("文字描边", "Text Outline"), isOn: Binding(
                        get: { controller.subtitleBorderSize > 0 },
                        set: { controller.applySubtitleStyle(border: $0 ? 3 : 0) }
                    ))
                    .font(.caption)
                }

                Toggle(uiText("粗体字幕", "Bold Subtitles"), isOn: Binding(
                    get: { controller.subtitleBold },
                    set: { controller.applySubtitleStyle(bold: $0) }
                ))
                .font(.caption)

                if controller.supportsMPVTuning {
                    Toggle(uiText("强制覆盖 ASS 样式", "Override ASS Style"), isOn: Binding(
                        get: { controller.subtitleOverrideASS },
                        set: { controller.applySubtitleStyle(overrideASS: $0) }
                    ))
                    .font(.caption)
                }

                HStack {
                    if !controller.supportsSubtitleStyling {
                        Text(uiText("当前未加载可调样式的字幕轨道", "Subtitle styling unavailable"))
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

    @ViewBuilder
    private func stepperButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(symbol)
                .font(.caption.weight(.semibold))
                .frame(width: 24, height: 24)
                .background(.white.opacity(0.12), in: Circle())
                .contentShape(Circle())
        }
        #if !os(tvOS)
        .buttonStyle(.plain)
        #endif
    }

    @ViewBuilder
    private func rowButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                }
            }
            .contentShape(Rectangle())
        }
        #if !os(tvOS)
        .buttonStyle(.plain)
        #endif
    }

    @ViewBuilder
    private func delayRow(label: String, value: Double, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption)
                Spacer()
                Text(String(format: "%+.1fs", value))
                    .font(.caption.monospacedDigit().weight(.medium))
                if abs(value) > 0.01 {
                    Button(uiText("重置", "Reset")) { set(0) }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .disabled(!controller.supportsDelayAdjustment)
                }
            }
            HStack(spacing: 6) {
                ForEach([-0.5, -0.1, 0.1, 0.5], id: \.self) { delta in
                    Button(String(format: "%+.1f", delta)) { set(value + delta) }
                        .font(.caption2.monospacedDigit().weight(.medium))
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        #endif
                        .disabled(!controller.supportsDelayAdjustment)
                }
            }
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
                Text(uiText("字幕", "Subtitles")).font(.headline)
                Spacer()
                Button(uiText("完成", "Done")) { dismiss() }
            }.padding()
            ScrollView {
                #if os(iOS)
                SubtitleControls(
                    controller: controller,
                    onLoadExternalSubtitle: { importing = true },
                    onSearchOnlineSubtitle: onSearchOnlineSubtitle.map { action in
                        {
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(180))
                                action()
                            }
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
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(180))
                                action()
                            }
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
                guard ["ass","ssa","srt","vtt","smi","sami","sub","sup","idx"].contains(url.pathExtension.lowercased()) else {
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
