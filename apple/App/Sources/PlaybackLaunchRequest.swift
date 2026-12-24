import CorePlayer
import Foundation

public enum OrbirayProcessSession {
    /// 当前 App 进程生命周期唯一标识，用于拦截 macOS 系统状态恢复残留的旧播放窗请求。
    public static let currentId: String = UUID().uuidString
}

/// 统一播放启动请求：
/// - 离线/双击本地文件：`itemId == nil`，零阻塞直接起播，不触发任何后端请求
/// - 媒体库播放/续播：`itemId 为本机文件标识`，从 `startPosition` 起播并在暂停/关闭时保存本机进度
/// - 网络媒体源点播：`playbackSessionId` 指向内存态请求头与关窗释放句柄（绝不序列化敏感凭据）
public struct PlaybackLaunchRequest: Codable, Hashable, Identifiable, Sendable {
    public var id: String {
        "\(launchSessionId)#\(playbackSessionId ?? url.absoluteString)#\(itemId ?? "local")#\(Int(startPosition))"
    }

    public let url: URL
    public let title: String
    public let itemId: String?
    public let startPosition: Double
    public let baseRevision: Int64
    public let launchSessionId: String
    /// 内存态播放会话标识（用于在播放窗中取请求头并在关闭窗口时释放代理/连接资源）。
    public let playbackSessionId: String?
    /// 可选显式容器扩展名提示（例如 Emby/Jellyfin/Plex 流地址不含扩展名时指定 `mkv`/`mp4`）。
    public let hintsExtension: String?
    /// 可选媒体源标识与相对路径（用于媒体服务器进度回写与离线字幕缓存键）。
    public let sourceKey: String?
    public let relativePath: String?
    /// 已保存的每片音轨、字幕（含显式关闭）与播放偏好。
    public let savedPreference: PlaybackTrackPreference?
    /// 可选本机海报/剧照文件路径（用于 iOS 锁屏 NowPlaying 封面）。
    public let artworkURL: URL?

    public var isFromCurrentProcess: Bool {
        launchSessionId == OrbirayProcessSession.currentId
    }

    public init(
        url: URL,
        title: String? = nil,
        itemId: String? = nil,
        startPosition: Double = 0,
        baseRevision: Int64 = 0,
        launchSessionId: String = OrbirayProcessSession.currentId,
        playbackSessionId: String? = nil,
        hintsExtension: String? = nil,
        sourceKey: String? = nil,
        relativePath: String? = nil,
        savedPreference: PlaybackTrackPreference? = nil,
        artworkURL: URL? = nil
    ) {
        self.url = url
        self.title = title ?? url.lastPathComponent
        self.itemId = itemId
        self.startPosition = max(0, startPosition)
        self.baseRevision = max(0, baseRevision)
        self.launchSessionId = launchSessionId
        self.playbackSessionId = playbackSessionId
        self.hintsExtension = hintsExtension
        self.sourceKey = sourceKey
        self.relativePath = relativePath
        self.savedPreference = savedPreference
        self.artworkURL = artworkURL
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
