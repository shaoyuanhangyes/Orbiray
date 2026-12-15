import Foundation

/// M2 实时同步 WebSocket 文本事件（GET /api/v1/ws/sync）。
public enum SyncEventType: String, Codable, Equatable, Sendable {
    case ready
    case reset
    case progressChanged = "progress_changed"
    case libraryChanged = "library_changed"
    case sourceDeleted = "source_deleted"
}

public struct SyncEventMessage: Codable, Equatable, Sendable {
    public let type: SyncEventType
    public let cursor: Int64
    public let itemId: String?
    public let revision: Int64?
    public let sourceId: String?

    enum CodingKeys: String, CodingKey {
        case type
        case cursor
        case itemId = "item_id"
        case revision
        case sourceId = "source_id"
    }

    public init(
        type: SyncEventType,
        cursor: Int64,
        itemId: String? = nil,
        revision: Int64? = nil,
        sourceId: String? = nil
    ) {
        self.type = type
        self.cursor = cursor
        self.itemId = itemId
        self.revision = revision
        self.sourceId = sourceId
    }
}

/// 原生 WebSocket 实时同步客户端（对齐 `GET /api/v1/ws/sync`）：
/// - 握手携带 `Authorization: Bearer <access_token>`
/// - 断线重连携带 `?since=<lastCursor>` 按序补发后再收 `ready`
/// - 收到 `reset` 或变更通知后由上层通过 REST 拉取最新数据
public actor SyncWebSocketClient {
    public let baseURL: URL
    private let session: URLSession
    private let decoder = JSONDecoder()

    public private(set) var lastProcessedCursor: Int64 = 0
    public private(set) var isConnected: Bool = false

    private var socketTask: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?

    public init(
        baseURL: URL = OrbirayAPIClient.defaultBaseURL,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.session = session
    }

    public static func makeWebSocketURL(baseURL: URL, since cursor: Int64?) throws -> URL {
        let trimmed = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var comps = URLComponents(string: "\(trimmed)/ws/sync") else {
            throw APIClientError.invalidURL("\(trimmed)/ws/sync")
        }
        switch comps.scheme?.lowercased() {
        case "https": comps.scheme = "wss"
        case "http": comps.scheme = "ws"
        case "ws", "wss": break
        default: throw APIClientError.invalidURL(baseURL.absoluteString)
        }
        if let cursor, cursor >= 0 {
            comps.queryItems = [URLQueryItem(name: "since", value: String(cursor))]
        }
        guard let url = comps.url else {
            throw APIClientError.invalidURL(baseURL.absoluteString)
        }
        return url
    }

    public func setLastProcessedCursor(_ cursor: Int64) {
        lastProcessedCursor = max(0, cursor)
    }

    public func connect(
        accessToken: String,
        since: Int64? = nil,
        onEvent: @escaping @Sendable (SyncEventMessage) async -> Void,
        onDisconnect: (@Sendable (Error?) async -> Void)? = nil
    ) throws {
        disconnect()
        let effectiveSince = since ?? (lastProcessedCursor > 0 ? lastProcessedCursor : nil)
        let wsURL = try Self.makeWebSocketURL(baseURL: baseURL, since: effectiveSince)
        var request = URLRequest(url: wsURL)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let task = session.webSocketTask(with: request)
        self.socketTask = task
        self.isConnected = true
        task.resume()

        self.receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task, onEvent: onEvent, onDisconnect: onDisconnect)
        }
    }

    public func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil
        isConnected = false
    }

    public func applyIncomingEvent(_ event: SyncEventMessage) {
        if event.type == .reset {
            lastProcessedCursor = max(0, event.cursor)
        } else if event.cursor > lastProcessedCursor {
            lastProcessedCursor = event.cursor
        }
    }

    private func runReceiveLoop(
        task: URLSessionWebSocketTask,
        onEvent: @escaping @Sendable (SyncEventMessage) async -> Void,
        onDisconnect: (@Sendable (Error?) async -> Void)?
    ) async {
        while !Task.isCancelled && socketTask === task {
            do {
                let message = try await task.receive()
                guard socketTask === task else { return }
                switch message {
                case .string(let text):
                    if let data = text.data(using: .utf8),
                       let event = try? decoder.decode(SyncEventMessage.self, from: data) {
                        applyIncomingEvent(event)
                        await onEvent(event)
                    }
                case .data(let data):
                    if let event = try? decoder.decode(SyncEventMessage.self, from: data) {
                        applyIncomingEvent(event)
                        await onEvent(event)
                    }
                @unknown default:
                    break
                }
            } catch {
                guard socketTask === task else { return }
                isConnected = false
                if !Task.isCancelled {
                    await onDisconnect?(error)
                }
                return
            }
        }
    }
}
