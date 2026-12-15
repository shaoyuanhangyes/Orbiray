import Foundation

public enum OrbirayProcessSession {
    /// 当前 App 进程生命周期唯一标识，用于拦截 macOS 系统状态恢复残留的旧播放窗请求。
    public static let currentId: String = UUID().uuidString
}

/// 统一播放启动请求：
/// - 离线/双击本地文件：`itemId == nil`，零阻塞直接起播，不触发任何后端请求
/// - 媒体库播放/续播：`itemId == file_id`，从 `startPosition` 起播并在暂停/关闭时回传进度
public struct PlaybackLaunchRequest: Codable, Hashable, Identifiable, Sendable {
    public var id: String {
        "\(launchSessionId)#\(url.absoluteString)#\(itemId ?? "local")#\(Int(startPosition))"
    }

    public let url: URL
    public let title: String
    public let itemId: String?
    public let startPosition: Double
    public let baseRevision: Int64
    public let launchSessionId: String

    public var isFromCurrentProcess: Bool {
        launchSessionId == OrbirayProcessSession.currentId
    }

    public init(
        url: URL,
        title: String? = nil,
        itemId: String? = nil,
        startPosition: Double = 0,
        baseRevision: Int64 = 0,
        launchSessionId: String = OrbirayProcessSession.currentId
    ) {
        self.url = url
        self.title = title ?? url.lastPathComponent
        self.itemId = itemId
        self.startPosition = max(0, startPosition)
        self.baseRevision = max(0, baseRevision)
        self.launchSessionId = launchSessionId
    }
}
