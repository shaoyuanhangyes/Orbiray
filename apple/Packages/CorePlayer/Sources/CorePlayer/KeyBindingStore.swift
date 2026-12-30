import Foundation
#if os(macOS)
import AppKit
#endif

/// 所有可自定义快捷键绑定的播放器动作。
public enum PlayerCommandAction: String, CaseIterable, Identifiable, Sendable, Codable {
    case playPause
    case seekBackward
    case seekForward
    case seekBackwardLarge
    case seekForwardLarge
    case previousItem
    case nextItem
    case previousChapter
    case nextChapter
    case volumeUp
    case volumeDown
    case toggleMute
    case toggleFullscreen
    case togglePiP
    case speedUp
    case speedDown
    case speedReset
    case cycleAudio
    case cycleSubtitle
    case toggleSubtitle
    case cycleAspect
    case toggleStats
    case subDelayMinus
    case subDelayPlus
    case frameBack
    case frameStep
    case screenshot
    case screenshotVideoOnly
    case cycleABLoop
    case cycleLoopMode
    case rotateCW
    case toggleMusicMode
    case addBookmark
    case openSettings
    case openPlaylist
    case previousSubtitleCue
    case nextSubtitleCue
    case toggleSentenceRepeat
    case toggleSubtitleBrowser
    case toggleContinuousScreenshot
    case generateStoryboard
    case seekBackwardExtra
    case seekForwardExtra
    case cycleAlwaysOnTop
    case bossKey
    case toggleMotionInterpolation
    case customMPVCommand

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .playPause: return uiText("播放 / 暂停", "Play / Pause")
        case .seekBackward: return uiText("快退", "Seek Backward")
        case .seekForward: return uiText("快进", "Seek Forward")
        case .seekBackwardLarge: return uiText("大幅快退 (60s)", "Seek Backward 60s")
        case .seekForwardLarge: return uiText("大幅快进 (60s)", "Seek Forward 60s")
        case .previousItem: return uiText("上一个影片 / 集", "Previous Item")
        case .nextItem: return uiText("下一个影片 / 集", "Next Item")
        case .previousChapter: return uiText("上一章节", "Previous Chapter")
        case .nextChapter: return uiText("下一章节", "Next Chapter")
        case .volumeUp: return uiText("增大音量", "Volume Up")
        case .volumeDown: return uiText("减小音量", "Volume Down")
        case .toggleMute: return uiText("静音切换", "Toggle Mute")
        case .toggleFullscreen: return uiText("全屏切换", "Toggle Fullscreen")
        case .togglePiP: return uiText("画中画切换", "Toggle Picture-in-Picture")
        case .speedUp: return uiText("加速 (+0.25x)", "Speed Up")
        case .speedDown: return uiText("减速 (-0.25x)", "Speed Down")
        case .speedReset: return uiText("恢复原速 (1x)", "Reset Speed")
        case .cycleAudio: return uiText("切换音轨", "Cycle Audio Track")
        case .cycleSubtitle: return uiText("切换字幕", "Cycle Subtitle Track")
        case .toggleSubtitle: return uiText("开关字幕", "Toggle Subtitles")
        case .cycleAspect: return uiText("切换画面比例", "Cycle Aspect Ratio")
        case .toggleStats: return uiText("播放统计浮层", "Toggle Stats Overlay")
        case .subDelayMinus: return uiText("字幕延迟 -0.1s", "Subtitle Delay -0.1s")
        case .subDelayPlus: return uiText("字幕延迟 +0.1s", "Subtitle Delay +0.1s")
        case .frameBack: return uiText("逐帧后退", "Step Frame Backward")
        case .frameStep: return uiText("逐帧前进", "Step Frame Forward")
        case .screenshot: return uiText("截屏（含字幕）", "Screenshot (with Subtitles)")
        case .screenshotVideoOnly: return uiText("截屏（纯画面）", "Screenshot (Video Only)")
        case .cycleABLoop: return uiText("A-B 循环切换", "Cycle A-B Loop")
        case .cycleLoopMode: return uiText("循环模式切换", "Cycle Loop Mode")
        case .rotateCW: return uiText("画面顺时针旋转 90°", "Rotate Video 90° CW")
        case .toggleMusicMode: return uiText("音乐迷你模式", "Toggle Music Mode")
        case .addBookmark: return uiText("添加时间书签", "Add Bookmark")
        case .openSettings: return uiText("打开播放设置", "Open Playback Settings")
        case .openPlaylist: return uiText("打开播放列表", "Toggle Playlist")
        case .previousSubtitleCue: return uiText("上一句字幕", "Previous Subtitle Line")
        case .nextSubtitleCue: return uiText("下一句字幕", "Next Subtitle Line")
        case .toggleSentenceRepeat: return uiText("单句字幕复读", "Repeat Current Subtitle")
        case .toggleSubtitleBrowser: return uiText("字幕浏览器", "Subtitle Browser")
        case .toggleContinuousScreenshot: return uiText("连续截屏开关", "Toggle Continuous Screenshot")
        case .generateStoryboard: return uiText("生成故事板拼图", "Generate Storyboard")
        case .seekBackwardExtra: return uiText("超长快退", "Extra-Long Seek Backward")
        case .seekForwardExtra: return uiText("超长快进", "Extra-Long Seek Forward")
        case .cycleAlwaysOnTop: return uiText("切换窗口置顶", "Cycle Always on Top")
        case .bossKey: return uiText("老板键（静音隐藏）", "Boss Key (Mute & Hide)")
        case .toggleMotionInterpolation: return uiText("帧率平滑补帧开关", "Toggle Motion Interpolation")
        case .customMPVCommand: return uiText("自定义 mpv 命令", "Custom mpv Command")
        }
    }

    /// 导出标准 `mpv` `input.conf` 时使用的有效 mpv 命令字符串。
    public var mpvCommandString: String {
        switch self {
        case .playPause: return "cycle pause"
        case .seekBackward: return "seek -5"
        case .seekForward: return "seek 5"
        case .seekBackwardLarge: return "seek -60"
        case .seekForwardLarge: return "seek 60"
        case .previousItem: return "playlist-prev"
        case .nextItem: return "playlist-next"
        case .previousChapter: return "add chapter -1"
        case .nextChapter: return "add chapter 1"
        case .volumeUp: return "add volume 5"
        case .volumeDown: return "add volume -5"
        case .toggleMute: return "cycle mute"
        case .toggleFullscreen: return "cycle fullscreen"
        case .togglePiP: return "cycle ontop"
        case .speedUp: return "add speed 0.25"
        case .speedDown: return "add speed -0.25"
        case .speedReset: return "set speed 1.0"
        case .cycleAudio: return "cycle audio"
        case .cycleSubtitle: return "cycle sub"
        case .toggleSubtitle: return "cycle sub-visibility"
        case .cycleAspect: return "cycle-values video-aspect-override \"16:9\" \"4:3\" \"2.35:1\" \"-1\""
        case .toggleStats: return "script-binding stats/display-stats-toggle"
        case .subDelayMinus: return "add sub-delay -0.1"
        case .subDelayPlus: return "add sub-delay 0.1"
        case .frameBack: return "frame-back-step"
        case .frameStep: return "frame-step"
        case .screenshot: return "screenshot subtitles"
        case .screenshotVideoOnly: return "screenshot video"
        case .cycleABLoop: return "ab-loop"
        case .cycleLoopMode: return "cycle-values loop-file \"inf\" \"no\""
        case .rotateCW: return "cycle-values video-rotate 90 180 270 0"
        case .toggleMusicMode: return "# toggle-music-mode"
        case .addBookmark: return "# add-bookmark"
        case .openSettings: return "# open-settings"
        case .openPlaylist: return "# open-playlist"
        case .previousSubtitleCue: return "sub-seek -1"
        case .nextSubtitleCue: return "sub-seek 1"
        case .toggleSentenceRepeat: return "# toggle-sentence-repeat"
        case .toggleSubtitleBrowser: return "# toggle-subtitle-browser"
        case .toggleContinuousScreenshot: return "# toggle-continuous-screenshot"
        case .generateStoryboard: return "# generate-storyboard"
        case .seekBackwardExtra: return "seek -300"
        case .seekForwardExtra: return "seek 300"
        case .cycleAlwaysOnTop: return "cycle ontop"
        case .bossKey: return "# boss-key"
        case .toggleMotionInterpolation: return "cycle interpolation"
        case .customMPVCommand: return ""
        }
    }
}

/// 跨平台按键组合描述（使用 macOS Carbon 虚拟键码与标准修饰键）。
/// 相等性与哈希仅比较物理 `keyCode` 与修饰键，忽略随输入法/Shift 变化的 `keyLabel`。
public struct KeyChord: Equatable, Hashable, Sendable, Codable {
    public static let unassignedKeyCode: UInt16 = .max

    public var keyCode: UInt16
    public var keyLabel: String
    public var command: Bool
    public var option: Bool
    public var control: Bool
    public var shift: Bool

    public var isAssigned: Bool {
        keyCode != Self.unassignedKeyCode
    }

    public init(
        keyCode: UInt16,
        keyLabel: String,
        command: Bool = false,
        option: Bool = false,
        control: Bool = false,
        shift: Bool = false
    ) {
        self.keyCode = keyCode
        self.keyLabel = keyLabel
        self.command = command
        self.option = option
        self.control = control
        self.shift = shift
    }

    public static func == (lhs: KeyChord, rhs: KeyChord) -> Bool {
        lhs.keyCode == rhs.keyCode
            && lhs.command == rhs.command
            && lhs.option == rhs.option
            && lhs.control == rhs.control
            && lhs.shift == rhs.shift
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCode)
        hasher.combine(command)
        hasher.combine(option)
        hasher.combine(control)
        hasher.combine(shift)
    }

    public var displayString: String {
        guard isAssigned else { return uiText("未绑定", "Unassigned") }
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        s += keyLabel
        return s
    }

    public var mpvKeyString: String {
        guard isAssigned else { return "" }
        var parts: [String] = []
        if control { parts.append("Ctrl") }
        if option { parts.append("Alt") }
        let token = Self.mpvKeyToken(for: keyCode, fallbackLabel: keyLabel, shift: shift)
        let isSingleAlpha = token.count == 1 && token.first?.isASCII == true && token.first?.isLetter == true
        if shift && !isSingleAlpha {
            parts.append("Shift")
        }
        if command { parts.append("Meta") }
        parts.append(isSingleAlpha ? (shift ? token.uppercased() : token.lowercased()) : token)
        return parts.joined(separator: "+")
    }

    #if os(macOS)
    public static func from(event: NSEvent) -> KeyChord {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let label = Self.label(for: event.keyCode, characters: event.charactersIgnoringModifiers)
        return KeyChord(
            keyCode: event.keyCode,
            keyLabel: label,
            command: mods.contains(.command),
            option: mods.contains(.option),
            control: mods.contains(.control),
            shift: mods.contains(.shift)
        )
    }
    #endif

    private static func mpvKeyToken(for keyCode: UInt16, fallbackLabel: String, shift: Bool) -> String {
        switch keyCode {
        case 49: return "SPACE"
        case 36, 76: return "ENTER"
        case 53: return "ESC"
        case 48: return "TAB"
        case 51: return "BS"
        case 117: return "DEL"
        case 115: return "HOME"
        case 119: return "END"
        case 116: return "PGUP"
        case 121: return "PGDWN"
        case 123: return "LEFT"
        case 124: return "RIGHT"
        case 125: return "DOWN"
        case 126: return "UP"
        case 20: return shift ? "SHARP" : "3"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default:
            if fallbackLabel == "#" { return "SHARP" }
            return fallbackLabel
        }
    }

    public static func label(for keyCode: UInt16, characters: String? = nil) -> String {
        switch keyCode {
        case Self.unassignedKeyCode: return uiText("未绑定", "Unassigned")
        case 49: return "Space"
        case 36: return "Return"
        case 76: return "Enter"
        case 48: return "Tab"
        case 53: return "Esc"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 115: return "Home"
        case 119: return "End"
        case 116: return "PgUp"
        case 121: return "PgDn"
        case 117: return "⌦"
        case 51: return "⌫"
        case 30: return "]"
        case 33: return "["
        case 43: return ","
        case 47: return "."
        case 44: return "/"
        case 42: return "\\"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 105: return "F13"
        case 107: return "F14"
        case 113: return "F15"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        case 29: return "0"
        default:
            if let ch = characters?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ch.isEmpty,
               ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !($0.value >= 0xF700 && $0.value <= 0xF8FF) }) {
                return ch.uppercased()
            }
            return "Key(\(keyCode))"
        }
    }
}

public struct KeyBindingEntry: Identifiable, Equatable, Sendable, Codable {
    public var id: String
    public var chord: KeyChord
    public var action: PlayerCommandAction
    /// 仅当 `action == .customMPVCommand` 时生效，例如 `"add contrast 5"`。
    public var customCommand: String?

    public init(
        id: String = UUID().uuidString,
        chord: KeyChord,
        action: PlayerCommandAction,
        customCommand: String? = nil
    ) {
        self.id = id
        self.chord = chord
        self.action = action
        self.customCommand = customCommand
    }
}

/// 内置 5 套快捷键方案（Orbiray / IINA / mpv / VLC / PotPlayer）。
public enum KeyBindingPreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case orbiray
    case iina
    case mpv
    case vlc
    case potplayer

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .orbiray: return uiText("Orbiray 默认", "Orbiray Default")
        case .iina: return "IINA"
        case .mpv: return "mpv"
        case .vlc: return "VLC"
        case .potplayer: return "PotPlayer"
        }
    }

    public var entries: [KeyBindingEntry] {
        switch self {
        case .orbiray:
            return Self.commonBase + [
                KeyBindingEntry(id: "orb-j", chord: KeyChord(keyCode: 38, keyLabel: "J"), action: .seekBackward),
                KeyBindingEntry(id: "orb-k", chord: KeyChord(keyCode: 40, keyLabel: "K"), action: .playPause),
                KeyBindingEntry(id: "orb-l", chord: KeyChord(keyCode: 37, keyLabel: "L"), action: .seekForward),
                KeyBindingEntry(id: "orb-ab", chord: KeyChord(keyCode: 37, keyLabel: "L", command: true), action: .cycleABLoop),
                KeyBindingEntry(id: "orb-loop", chord: KeyChord(keyCode: 37, keyLabel: "L", command: true, shift: true), action: .cycleLoopMode),
                KeyBindingEntry(id: "orb-shot", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true, shift: true), action: .screenshot),
                KeyBindingEntry(id: "orb-shot-v", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true, option: true, shift: true), action: .screenshotVideoOnly),
                KeyBindingEntry(id: "orb-a", chord: KeyChord(keyCode: 0, keyLabel: "A"), action: .cycleAudio),
                KeyBindingEntry(id: "orb-s", chord: KeyChord(keyCode: 1, keyLabel: "S"), action: .cycleSubtitle),
                KeyBindingEntry(id: "orb-c", chord: KeyChord(keyCode: 8, keyLabel: "C"), action: .cycleAspect),
                KeyBindingEntry(id: "orb-i", chord: KeyChord(keyCode: 34, keyLabel: "I"), action: .toggleStats),
                KeyBindingEntry(id: "orb-g", chord: KeyChord(keyCode: 5, keyLabel: "G"), action: .subDelayMinus),
                KeyBindingEntry(id: "orb-h", chord: KeyChord(keyCode: 4, keyLabel: "H"), action: .subDelayPlus),
                KeyBindingEntry(id: "orb-r", chord: KeyChord(keyCode: 15, keyLabel: "R", command: true, option: true), action: .rotateCW),
                KeyBindingEntry(id: "orb-music", chord: KeyChord(keyCode: 46, keyLabel: "M", command: true, option: true), action: .toggleMusicMode),
                KeyBindingEntry(id: "orb-bmk", chord: KeyChord(keyCode: 11, keyLabel: "B", command: true), action: .addBookmark),
                KeyBindingEntry(id: "orb-pl", chord: KeyChord(keyCode: 35, keyLabel: "P", command: true, shift: true), action: .openPlaylist),
                KeyBindingEntry(id: "orb-cfg", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true), action: .openSettings),
                KeyBindingEntry(id: "orb-sub-prev", chord: KeyChord(keyCode: 43, keyLabel: ",", option: true), action: .previousSubtitleCue),
                KeyBindingEntry(id: "orb-sub-next", chord: KeyChord(keyCode: 47, keyLabel: ".", option: true), action: .nextSubtitleCue),
                KeyBindingEntry(id: "orb-sub-rep", chord: KeyChord(keyCode: 15, keyLabel: "R", option: true), action: .toggleSentenceRepeat),
                KeyBindingEntry(id: "orb-sub-br", chord: KeyChord(keyCode: 11, keyLabel: "B", command: true, shift: true), action: .toggleSubtitleBrowser),
                KeyBindingEntry(id: "orb-ontop", chord: KeyChord(keyCode: 17, keyLabel: "T", command: true, option: true), action: .cycleAlwaysOnTop),
                KeyBindingEntry(id: "orb-boss", chord: KeyChord(keyCode: 4, keyLabel: "H", command: true, option: true), action: .bossKey),
                KeyBindingEntry(id: "orb-extra-back", chord: KeyChord(keyCode: 123, keyLabel: "←", option: true, control: true), action: .seekBackwardExtra),
                KeyBindingEntry(id: "orb-extra-fwd", chord: KeyChord(keyCode: 124, keyLabel: "→", option: true, control: true), action: .seekForwardExtra),
                KeyBindingEntry(id: "orb-cont-shot", chord: KeyChord(keyCode: 1, keyLabel: "S", control: true, shift: true), action: .toggleContinuousScreenshot),
                KeyBindingEntry(id: "orb-interp", chord: KeyChord(keyCode: 34, keyLabel: "I", option: true), action: .toggleMotionInterpolation)
            ]
        case .iina:
            return Self.commonBase + [
                KeyBindingEntry(id: "iina-shot", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true), action: .screenshot),
                KeyBindingEntry(id: "iina-shot-v", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true, shift: true), action: .screenshotVideoOnly),
                KeyBindingEntry(id: "iina-ab", chord: KeyChord(keyCode: 37, keyLabel: "L"), action: .cycleABLoop),
                KeyBindingEntry(id: "iina-loop", chord: KeyChord(keyCode: 37, keyLabel: "L", command: true), action: .cycleLoopMode),
                KeyBindingEntry(id: "iina-audio", chord: KeyChord(keyCode: 0, keyLabel: "A", command: true, control: true), action: .cycleAudio),
                KeyBindingEntry(id: "iina-sub", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true, control: true), action: .cycleSubtitle),
                KeyBindingEntry(id: "iina-sub-z", chord: KeyChord(keyCode: 6, keyLabel: "Z"), action: .subDelayMinus),
                KeyBindingEntry(id: "iina-sub-x", chord: KeyChord(keyCode: 7, keyLabel: "X"), action: .subDelayPlus),
                KeyBindingEntry(id: "iina-music", chord: KeyChord(keyCode: 46, keyLabel: "M", command: true, option: true), action: .toggleMusicMode),
                KeyBindingEntry(id: "iina-pl", chord: KeyChord(keyCode: 35, keyLabel: "P", command: true, shift: true), action: .openPlaylist),
                KeyBindingEntry(id: "iina-stats", chord: KeyChord(keyCode: 34, keyLabel: "I", command: true), action: .toggleStats),
                KeyBindingEntry(id: "iina-rot", chord: KeyChord(keyCode: 15, keyLabel: "R", command: true, option: true), action: .rotateCW),
                KeyBindingEntry(id: "iina-bmk", chord: KeyChord(keyCode: 11, keyLabel: "B", command: true), action: .addBookmark)
            ]
        case .mpv:
            return Self.commonBase + [
                KeyBindingEntry(id: "mpv-shot", chord: KeyChord(keyCode: 1, keyLabel: "S"), action: .screenshot),
                KeyBindingEntry(id: "mpv-shot-v", chord: KeyChord(keyCode: 1, keyLabel: "S", shift: true), action: .screenshotVideoOnly),
                KeyBindingEntry(id: "mpv-ab", chord: KeyChord(keyCode: 37, keyLabel: "L"), action: .cycleABLoop),
                KeyBindingEntry(id: "mpv-loop", chord: KeyChord(keyCode: 37, keyLabel: "L", shift: true), action: .cycleLoopMode),
                KeyBindingEntry(id: "mpv-sub", chord: KeyChord(keyCode: 38, keyLabel: "J"), action: .cycleSubtitle),
                KeyBindingEntry(id: "mpv-sub-tog", chord: KeyChord(keyCode: 9, keyLabel: "V"), action: .toggleSubtitle),
                KeyBindingEntry(id: "mpv-z", chord: KeyChord(keyCode: 6, keyLabel: "Z"), action: .subDelayMinus),
                KeyBindingEntry(id: "mpv-x", chord: KeyChord(keyCode: 7, keyLabel: "X"), action: .subDelayPlus),
                KeyBindingEntry(id: "mpv-stats", chord: KeyChord(keyCode: 34, keyLabel: "I"), action: .toggleStats),
                KeyBindingEntry(id: "mpv-audio", chord: KeyChord(keyCode: 20, keyLabel: "3", shift: true), action: .cycleAudio),
                KeyBindingEntry(id: "mpv-reset", chord: KeyChord(keyCode: 51, keyLabel: "⌫"), action: .speedReset),
                KeyBindingEntry(id: "mpv-bmk", chord: KeyChord(keyCode: 11, keyLabel: "B", command: true), action: .addBookmark)
            ]
        case .vlc:
            return Self.commonBase + [
                KeyBindingEntry(id: "vlc-shot", chord: KeyChord(keyCode: 1, keyLabel: "S", command: true, option: true), action: .screenshot),
                KeyBindingEntry(id: "vlc-audio", chord: KeyChord(keyCode: 11, keyLabel: "B"), action: .cycleAudio),
                KeyBindingEntry(id: "vlc-sub", chord: KeyChord(keyCode: 1, keyLabel: "S"), action: .cycleSubtitle),
                KeyBindingEntry(id: "vlc-aspect", chord: KeyChord(keyCode: 0, keyLabel: "A"), action: .cycleAspect),
                KeyBindingEntry(id: "vlc-g", chord: KeyChord(keyCode: 5, keyLabel: "G"), action: .subDelayMinus),
                KeyBindingEntry(id: "vlc-h", chord: KeyChord(keyCode: 4, keyLabel: "H"), action: .subDelayPlus),
                KeyBindingEntry(id: "vlc-loop", chord: KeyChord(keyCode: 37, keyLabel: "L"), action: .cycleLoopMode),
                KeyBindingEntry(id: "vlc-ab", chord: KeyChord(keyCode: 37, keyLabel: "L", shift: true), action: .cycleABLoop),
                KeyBindingEntry(id: "vlc-stats", chord: KeyChord(keyCode: 34, keyLabel: "I", command: true), action: .toggleStats)
            ]
        case .potplayer:
            return Self.commonBase + [
                KeyBindingEntry(id: "pot-spd-rst", chord: KeyChord(keyCode: 6, keyLabel: "Z"), action: .speedReset),
                KeyBindingEntry(id: "pot-spd-dn", chord: KeyChord(keyCode: 7, keyLabel: "X"), action: .speedDown),
                KeyBindingEntry(id: "pot-spd-up", chord: KeyChord(keyCode: 8, keyLabel: "C"), action: .speedUp),
                KeyBindingEntry(id: "pot-fback", chord: KeyChord(keyCode: 2, keyLabel: "D"), action: .frameBack),
                KeyBindingEntry(id: "pot-fstep", chord: KeyChord(keyCode: 3, keyLabel: "F", shift: true), action: .frameStep),
                KeyBindingEntry(id: "pot-shot", chord: KeyChord(keyCode: 14, keyLabel: "E", control: true), action: .screenshot),
                KeyBindingEntry(id: "pot-shot-v", chord: KeyChord(keyCode: 14, keyLabel: "E", option: true), action: .screenshotVideoOnly),
                KeyBindingEntry(id: "pot-story", chord: KeyChord(keyCode: 45, keyLabel: "N", option: true), action: .generateStoryboard),
                KeyBindingEntry(id: "pot-stats", chord: KeyChord(keyCode: 48, keyLabel: "Tab"), action: .toggleStats),
                KeyBindingEntry(id: "pot-sub-prev", chord: KeyChord(keyCode: 123, keyLabel: "←", control: true), action: .previousSubtitleCue),
                KeyBindingEntry(id: "pot-sub-next", chord: KeyChord(keyCode: 124, keyLabel: "→", control: true), action: .nextSubtitleCue),
                KeyBindingEntry(id: "pot-sub-rep", chord: KeyChord(keyCode: 15, keyLabel: "R", shift: true), action: .toggleSentenceRepeat),
                KeyBindingEntry(id: "pot-sub-br", chord: KeyChord(keyCode: 14, keyLabel: "E", option: true, shift: true), action: .toggleSubtitleBrowser),
                KeyBindingEntry(id: "pot-ontop", chord: KeyChord(keyCode: 17, keyLabel: "T", control: true), action: .cycleAlwaysOnTop),
                KeyBindingEntry(id: "pot-boss", chord: KeyChord(keyCode: 11, keyLabel: "B", control: true), action: .bossKey),
                KeyBindingEntry(id: "pot-ab", chord: KeyChord(keyCode: 42, keyLabel: "\\"), action: .cycleABLoop),
                KeyBindingEntry(id: "pot-bmk", chord: KeyChord(keyCode: 35, keyLabel: "P"), action: .addBookmark),
                KeyBindingEntry(id: "pot-extra-back", chord: KeyChord(keyCode: 123, keyLabel: "←", option: true, control: true), action: .seekBackwardExtra),
                KeyBindingEntry(id: "pot-extra-fwd", chord: KeyChord(keyCode: 124, keyLabel: "→", option: true, control: true), action: .seekForwardExtra),
                KeyBindingEntry(id: "pot-cont-shot", chord: KeyChord(keyCode: 14, keyLabel: "E", control: true, shift: true), action: .toggleContinuousScreenshot),
                KeyBindingEntry(id: "pot-interp", chord: KeyChord(keyCode: 34, keyLabel: "I", option: true), action: .toggleMotionInterpolation)
            ]
        }
    }

    private static var commonBase: [KeyBindingEntry] {
        [
            KeyBindingEntry(id: "base-space", chord: KeyChord(keyCode: 49, keyLabel: "Space"), action: .playPause),
            KeyBindingEntry(id: "base-left", chord: KeyChord(keyCode: 123, keyLabel: "←"), action: .seekBackward),
            KeyBindingEntry(id: "base-right", chord: KeyChord(keyCode: 124, keyLabel: "→"), action: .seekForward),
            KeyBindingEntry(id: "base-opt-left", chord: KeyChord(keyCode: 123, keyLabel: "←", option: true), action: .seekBackwardLarge),
            KeyBindingEntry(id: "base-opt-right", chord: KeyChord(keyCode: 124, keyLabel: "→", option: true), action: .seekForwardLarge),
            KeyBindingEntry(id: "base-prev", chord: KeyChord(keyCode: 123, keyLabel: "←", shift: true), action: .previousItem),
            KeyBindingEntry(id: "base-next", chord: KeyChord(keyCode: 124, keyLabel: "→", shift: true), action: .nextItem),
            KeyBindingEntry(id: "base-ch-prev", chord: KeyChord(keyCode: 123, keyLabel: "←", command: true), action: .previousChapter),
            KeyBindingEntry(id: "base-ch-next", chord: KeyChord(keyCode: 124, keyLabel: "→", command: true), action: .nextChapter),
            KeyBindingEntry(id: "base-vol-up", chord: KeyChord(keyCode: 126, keyLabel: "↑"), action: .volumeUp),
            KeyBindingEntry(id: "base-vol-dn", chord: KeyChord(keyCode: 125, keyLabel: "↓"), action: .volumeDown),
            KeyBindingEntry(id: "base-mute", chord: KeyChord(keyCode: 46, keyLabel: "M"), action: .toggleMute),
            KeyBindingEntry(id: "base-fs", chord: KeyChord(keyCode: 3, keyLabel: "F"), action: .toggleFullscreen),
            KeyBindingEntry(id: "base-fs2", chord: KeyChord(keyCode: 3, keyLabel: "F", command: true, control: true), action: .toggleFullscreen),
            KeyBindingEntry(id: "base-pip", chord: KeyChord(keyCode: 35, keyLabel: "P", command: true, control: true), action: .togglePiP),
            KeyBindingEntry(id: "base-spd-up", chord: KeyChord(keyCode: 30, keyLabel: "]"), action: .speedUp),
            KeyBindingEntry(id: "base-spd-dn", chord: KeyChord(keyCode: 33, keyLabel: "["), action: .speedDown),
            KeyBindingEntry(id: "base-spd-rst", chord: KeyChord(keyCode: 33, keyLabel: "[", command: true, shift: true), action: .speedReset),
            KeyBindingEntry(id: "base-sub-tog", chord: KeyChord(keyCode: 5, keyLabel: "G", command: true, control: true), action: .toggleSubtitle),
            KeyBindingEntry(id: "base-fback", chord: KeyChord(keyCode: 43, keyLabel: ","), action: .frameBack),
            KeyBindingEntry(id: "base-fstep", chord: KeyChord(keyCode: 47, keyLabel: "."), action: .frameStep)
        ]
    }
}

/// 持久化快捷键管理器：支持 4 套预设、单键编辑、冲突检测、自定义 mpv 命令绑定与 `input.conf` 导出。
@MainActor
public final class KeyBindingStore: ObservableObject {
    public static let shared = KeyBindingStore()

    @Published public var activePreset: KeyBindingPreset {
        didSet { persist() }
    }
    @Published public var bindings: [KeyBindingEntry] {
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private static let presetKey = "Orbiray.keyBindings.preset.v1"
    private static let entriesKey = "Orbiray.keyBindings.entries.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let preset = defaults.string(forKey: Self.presetKey).flatMap(KeyBindingPreset.init(rawValue:)) ?? .orbiray
        self.activePreset = preset
        if let data = defaults.data(forKey: Self.entriesKey),
           let decoded = try? JSONDecoder().decode([KeyBindingEntry].self, from: data),
           !decoded.isEmpty {
            self.bindings = decoded
        } else {
            self.bindings = preset.entries
        }
    }

    private func persist() {
        defaults.set(activePreset.rawValue, forKey: Self.presetKey)
        if let data = try? JSONEncoder().encode(bindings) {
            defaults.set(data, forKey: Self.entriesKey)
        }
    }

    public func applyPreset(_ preset: KeyBindingPreset) {
        activePreset = preset
        bindings = preset.entries
    }

    public func resetToCurrentPreset() {
        bindings = activePreset.entries
    }

    public func match(chord: KeyChord) -> KeyBindingEntry? {
        guard chord.isAssigned else { return nil }
        return bindings.first { $0.chord.isAssigned && $0.chord == chord }
    }

    public func upsert(_ entry: KeyBindingEntry) {
        // 仅移除占用同一有效按键的冲突条目（未分配占位键不互相覆盖）
        if entry.chord.isAssigned {
            bindings.removeAll { $0.id != entry.id && $0.chord.isAssigned && $0.chord == entry.chord }
        }
        if let idx = bindings.firstIndex(where: { $0.id == entry.id }) {
            bindings[idx] = entry
        } else {
            bindings.append(entry)
        }
    }

    public func remove(id: String) {
        bindings.removeAll { $0.id == id }
    }

    public func exportInputConf() -> String {
        var lines = ["# Orbiray key bindings (\(activePreset.rawValue))"]
        for entry in bindings {
            guard entry.chord.isAssigned else { continue }
            let rawCmd = entry.action == .customMPVCommand
                ? (entry.customCommand ?? "")
                : entry.action.mpvCommandString
            let cmd = rawCmd
                .components(separatedBy: .newlines)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let keyStr = entry.chord.mpvKeyString
            guard !keyStr.isEmpty, !cmd.isEmpty else { continue }
            lines.append("\(keyStr) \(cmd)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
