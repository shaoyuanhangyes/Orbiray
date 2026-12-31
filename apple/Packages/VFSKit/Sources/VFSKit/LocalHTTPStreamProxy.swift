import Foundation
import Network
import Security

public struct StreamRegistration: Equatable, Sendable {
    public let token: String
    public let url: URL

    public init(token: String, url: URL) {
        self.token = token
        self.url = url
    }
}

public struct HTTPByteRange: Equatable, Sendable {
    public let start: UInt64
    public let end: UInt64

    public var length: UInt64 {
        end - start + 1
    }

    public init(start: UInt64, end: UInt64) {
        self.start = start
        self.end = end
    }

    /// 解析单个 HTTP Range 请求头（如 `bytes=0-1023`, `bytes=500-`, `bytes=-256`）。
    /// 返回 `.success(range)` 或 `.failure(())` 表示 416 Range Not Satisfiable。
    public static func parse(_ headerValue: String, totalLength: UInt64) -> Result<HTTPByteRange, RangeParseError> {
        guard totalLength > 0 else { return .failure(.unsatisfiable) }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else {
            return .failure(.unsatisfiable)
        }
        let spec = String(trimmed.dropFirst("bytes=".count))
            .split(separator: ",", maxSplits: 1)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .failure(.unsatisfiable) }

        let startStr = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endStr = String(parts[1]).trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            // Suffix range: bytes=-N
            guard let suffix = UInt64(endStr), suffix > 0 else {
                return .failure(.unsatisfiable)
            }
            let clampedSuffix = min(suffix, totalLength)
            return .success(HTTPByteRange(start: totalLength - clampedSuffix, end: totalLength - 1))
        }

        guard let start = UInt64(startStr), start < totalLength else {
            return .failure(.unsatisfiable)
        }

        if endStr.isEmpty {
            return .success(HTTPByteRange(start: start, end: totalLength - 1))
        }

        guard let rawEnd = UInt64(endStr), rawEnd >= start else {
            return .failure(.unsatisfiable)
        }
        let end = min(rawEnd, totalLength - 1)
        return .success(HTTPByteRange(start: start, end: end))
    }
}

public enum RangeParseError: Error, Equatable {
    case unsatisfiable
}

/// 单个注册资源的有界预读缓冲与在途任务控制器。
private actor RegisteredStreamResource {
    let handle: any VFSFileHandle
    let filename: String
    let chunkSize: Int
    let maxCacheBytes: Int

    private var cache: [UInt64: Data] = [:]
    private var cacheOrder: [UInt64] = []
    private var cachedBytes: Int = 0

    private var activeTasks: [UInt64: Task<Void, Never>] = [:]
    private var activeStreamOrder: [UInt64] = []
    private let maxConcurrentStreams: Int = 2
    private var pending: (offset: UInt64, task: Task<Data, Error>)?
    private var generation: UInt64 = 0
    private var isClosed: Bool = false

    init(handle: any VFSFileHandle, filename: String, chunkSize: Int, maxCacheBytes: Int) {
        self.handle = handle
        self.filename = filename
        self.chunkSize = max(16 * 1024, chunkSize)
        self.maxCacheBytes = max(self.chunkSize, maxCacheBytes)
    }

    /// 新请求到来时允许短探测请求（如 AVPlayer `bytes=0-1`）及有界并发流（最多 2 路）共存，
    /// 避免并发 Range 探测误杀正在播放的主流；连续快速拖动仍自动取消最早的过期请求。
    func beginNewRequest(
        isShortProbe: Bool = false,
        onCancelled: @escaping @Sendable () -> Void = {},
        _ operation: @escaping @Sendable (UInt64) async -> Void
    ) {
        guard !isClosed else {
            onCancelled()
            return
        }
        generation &+= 1
        let currentGen = generation
        if !isShortProbe {
            activeStreamOrder.append(currentGen)
            while activeStreamOrder.count > maxConcurrentStreams {
                let evictedGen = activeStreamOrder.removeFirst()
                if let old = activeTasks.removeValue(forKey: evictedGen) {
                    old.cancel()
                }
            }
        }
        let task = Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.finishRequest(generation: currentGen)
                }
            }
            guard !Task.isCancelled, let self, await self.isActive(generation: currentGen) else {
                onCancelled()
                return
            }
            await operation(currentGen)
        }
        activeTasks[currentGen] = task
    }

    private func finishRequest(generation gen: UInt64) {
        activeTasks.removeValue(forKey: gen)
        activeStreamOrder.removeAll { $0 == gen }
    }

    func isActive(generation gen: UInt64) -> Bool {
        !isClosed && activeTasks[gen] != nil
    }

    func readBytes(at offset: UInt64, count: Int) async throws -> Data {
        guard count > 0, offset < handle.length else { return Data() }

        let alignedOffset = (offset / UInt64(chunkSize)) * UInt64(chunkSize)
        let chunkData: Data

        if let hit = cache[alignedOffset] {
            chunkData = hit
        } else {
            let read = fetch(at: alignedOffset)
            do {
                chunkData = try await read.value
            } catch {
                if pending?.task == read { pending = nil }
                throw error
            }
            try Task.checkCancellation()
            if pending?.task == read { pending = nil }
            storeInBoundedCache(offset: alignedOffset, data: chunkData)
        }

        let nextOffset = alignedOffset + UInt64(chunkSize)
        if nextOffset < handle.length, UInt64(count) > nextOffset - offset,
           cache[nextOffset] == nil {
            _ = fetch(at: nextOffset)
        }

        let innerStart = Int(offset - alignedOffset)
        guard innerStart < chunkData.count else { return Data() }
        let available = min(count, chunkData.count - innerStart)
        return chunkData.subdata(in: innerStart..<(innerStart + available))
    }

    func close() async {
        isClosed = true
        generation &+= 1
        for (_, task) in activeTasks {
            task.cancel()
        }
        activeTasks.removeAll()
        activeStreamOrder.removeAll()
        pending?.task.cancel()
        pending = nil
        cache.removeAll()
        cacheOrder.removeAll()
        cachedBytes = 0
        await handle.cancel()
        await handle.close()
    }

    // Share one in-flight block between read-ahead and foreground reads.
    private func fetch(at offset: UInt64) -> Task<Data, Error> {
        if let pending, pending.offset == offset { return pending.task }
        pending?.task.cancel()
        let length = Int(min(UInt64(chunkSize), handle.length - offset))
        let task = Task { [handle] in
            var bytes = Data()
            while bytes.count < length {
                try Task.checkCancellation()
                let part = try await handle.read(at: offset + UInt64(bytes.count), length: length - bytes.count)
                guard !part.isEmpty else { throw VFSError.connectionFailed("Unexpected end of stream") }
                if bytes.isEmpty { bytes = part } else { bytes.append(part) }
            }
            return bytes
        }
        pending = (offset, task)
        return task
    }

    private func storeInBoundedCache(offset: UInt64, data: Data) {
        guard !data.isEmpty else { return }
        if let existing = cache.removeValue(forKey: offset) {
            cachedBytes -= existing.count
            cacheOrder.removeAll { $0 == offset }
        }
        cache[offset] = data
        cacheOrder.append(offset)
        cachedBytes += data.count

        while cachedBytes > maxCacheBytes, !cacheOrder.isEmpty {
            let evictedKey = cacheOrder.removeFirst()
            if let removed = cache.removeValue(forKey: evictedKey) {
                cachedBytes -= removed.count
            }
        }
    }
}

/// 绑定 `127.0.0.1` 的轻量级回环 HTTP/1.1 Range 代理：
/// - 随机会话令牌限定单个资源
/// - 支持 HEAD / 200 / 206 / 416 / 403
/// - 连续 Seek 自动取消旧在途读取，内置有界预读缓冲
public actor LocalHTTPStreamProxy {
    public private(set) var port: UInt16 = 0
    public private(set) var isRunning = false

    private let chunkSize: Int?
    private let maxCacheBytesPerResource: Int?
    private let queue = DispatchQueue(label: "com.orbiray.vfskit.loopback-proxy", qos: .userInitiated)
    private var listener: NWListener?
    private var startTask: Task<UInt16, Error>?
    private var resources: [String: RegisteredStreamResource] = [:]

    public init(chunkSize: Int? = nil, maxCacheBytesPerResource: Int? = nil) {
        self.chunkSize = chunkSize
        self.maxCacheBytesPerResource = maxCacheBytesPerResource
    }

    public func start() async throws -> UInt16 {
        if isRunning, port != 0 {
            return port
        }
        if let existing = startTask {
            return try await existing.value
        }

        let task = Task<UInt16, Error> {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host.ipv4(.loopback),
                port: .any
            )
            let nwListener = try NWListener(using: params)
            self.listener = nwListener

            let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
                final class ResumeGuard: @unchecked Sendable {
                    private let lock = NSLock()
                    private var resumed = false
                    func tryResume() -> Bool {
                        lock.lock()
                        defer { lock.unlock() }
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                }
                let guardFlag = ResumeGuard()
                nwListener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if let assigned = nwListener.port?.rawValue, assigned > 0, guardFlag.tryResume() {
                            continuation.resume(returning: assigned)
                        }
                    case .failed(let err):
                        if guardFlag.tryResume() {
                            continuation.resume(throwing: err)
                        }
                    case .cancelled:
                        if guardFlag.tryResume() {
                            continuation.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }

                nwListener.newConnectionHandler = { [weak self] connection in
                    Task { [weak self] in
                        await self?.handleConnection(connection)
                    }
                }

                nwListener.start(queue: queue)
            }

            self.port = boundPort
            self.isRunning = true
            return boundPort
        }
        startTask = task
        do {
            let bound = try await task.value
            startTask = nil
            return bound
        } catch {
            startTask = nil
            if !isRunning {
                listener?.cancel()
                listener = nil
            }
            throw error
        }
    }

    public func stop() async {
        startTask?.cancel()
        startTask = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        port = 0
        for token in resources.keys { StreamIssues.shared.record(nil, token: token) }
        let allResources = resources.values
        resources.removeAll()
        for res in allResources {
            await res.close()
        }
    }

    public func register(handle: any VFSFileHandle, filename: String = "media.bin") async throws -> StreamRegistration {
        let activePort = try await start()
        let token = Self.generateRandomToken()
        // Amortize SMB round trips when AVFoundation scans fragmented movies.
        // Keep small files and other transports on the lower-memory defaults.
        let largeSMB = handle is SMBFileHandle && handle.length >= 64 * 1024 * 1024
        let resource = RegisteredStreamResource(
            handle: handle,
            filename: filename,
            chunkSize: chunkSize ?? (largeSMB ? 512 * 1024 : 256 * 1024),
            maxCacheBytes: maxCacheBytesPerResource ?? (largeSMB ? 8 : 2) * 1024 * 1024
        )
        resources[token] = resource

        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "media.bin"
        guard let url = URL(string: "http://127.0.0.1:\(activePort)/stream/\(token)/\(encodedName)") else {
            throw VFSError.invalidPath("Unable to construct loopback URL")
        }
        return StreamRegistration(token: token, url: url)
    }

    public func unregister(token: String) async {
        if let resource = resources.removeValue(forKey: token) {
            StreamIssues.shared.record(nil, token: token)
            await resource.close()
        }
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)

        receiveRequestHeader(on: connection, buffer: Data()) { [weak self] requestData in
            guard let self else {
                connection.cancel()
                return
            }
            Task {
                await self.processRequest(data: requestData, on: connection)
            }
        }
    }

    private nonisolated func receiveRequestHeader(
        on connection: NWConnection,
        buffer: Data,
        completion: @escaping @Sendable (Data?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, isComplete, error in
            if error != nil {
                completion(nil)
                return
            }
            var nextBuffer = buffer
            if let data {
                nextBuffer.append(data)
            }
            let separator = Data("\r\n\r\n".utf8)
            if nextBuffer.range(of: separator) != nil {
                completion(nextBuffer)
            } else if isComplete || nextBuffer.count > 64 * 1024 {
                completion(nextBuffer.isEmpty ? nil : nextBuffer)
            } else {
                self.receiveRequestHeader(on: connection, buffer: nextBuffer, completion: completion)
            }
        }
    }

    private func processRequest(data: Data?, on connection: NWConnection) async {
        guard let data, let text = String(data: data, encoding: .utf8) else {
            sendSimpleResponse(on: connection, status: "400 Bad Request")
            return
        }

        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleResponse(on: connection, status: "400 Bad Request")
            return
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponse(on: connection, status: "400 Bad Request")
            return
        }

        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        guard method == "GET" || method == "HEAD" else {
            sendSimpleResponse(on: connection, status: "405 Method Not Allowed", extraHeaders: ["Allow": "GET, HEAD"])
            return
        }

        // Expect /stream/<token> or /stream/<token>/<filename> (strip optional query string first)
        let pathOnly = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let pathComponents = pathOnly.split(separator: "/").map(String.init)
        guard pathComponents.count >= 2, pathComponents[0] == "stream" else {
            sendSimpleResponse(on: connection, status: "404 Not Found")
            return
        }

        let token = pathComponents[1]
        guard let resource = resources[token] else {
            sendSimpleResponse(on: connection, status: "403 Forbidden")
            return
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let totalLength = resource.handle.length
        let contentType = resource.handle.contentType

        if method == "HEAD" {
            let headHeaders: [String: String] = [
                "Content-Type": contentType,
                "Content-Length": "\(totalLength)",
                "Accept-Ranges": "bytes",
                "Cache-Control": "no-store",
                "Connection": "close"
            ]
            sendResponseHeader(on: connection, status: "200 OK", headers: headHeaders, closeAfter: true)
            return
        }

        let targetRange: HTTPByteRange
        let isPartial: Bool
        if let rangeHeader = headers["range"] {
            switch HTTPByteRange.parse(rangeHeader, totalLength: totalLength) {
            case .success(let parsed):
                targetRange = parsed
                isPartial = true
            case .failure:
                sendSimpleResponse(
                    on: connection,
                    status: "416 Range Not Satisfiable",
                    extraHeaders: ["Content-Range": "bytes */\(totalLength)"]
                )
                return
            }
        } else {
            if totalLength == 0 {
                let emptyHeaders: [String: String] = [
                    "Content-Type": contentType,
                    "Content-Length": "0",
                    "Accept-Ranges": "bytes",
                    "Cache-Control": "no-store",
                    "Connection": "close"
                ]
                sendResponseHeader(on: connection, status: "200 OK", headers: emptyHeaders, closeAfter: true)
                return
            }
            targetRange = HTTPByteRange(start: 0, end: totalLength - 1)
            isPartial = false
        }

        let status = isPartial ? "206 Partial Content" : "200 OK"
        var responseHeaders: [String: String] = [
            "Content-Type": contentType,
            "Content-Length": "\(targetRange.length)",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Connection": "close"
        ]
        if isPartial {
            responseHeaders["Content-Range"] = "bytes \(targetRange.start)-\(targetRange.end)/\(totalLength)"
        }

        let finalResponseHeaders = responseHeaders
        let isShortProbe = isPartial && targetRange.length <= 64 * 1024
        await resource.beginNewRequest(isShortProbe: isShortProbe, onCancelled: {
            connection.cancel()
        }) { gen in
            guard await self.sendHeaderAsync(on: connection, status: status, headers: finalResponseHeaders) else {
                connection.cancel()
                return
            }
            var cursor = targetRange.start
            let endInclusive = targetRange.end

            while cursor <= endInclusive {
                if Task.isCancelled {
                    connection.cancel()
                    return
                }
                let stillActiveBeforeRead = await resource.isActive(generation: gen)
                if !stillActiveBeforeRead {
                    connection.cancel()
                    return
                }
                let remaining = endInclusive - cursor + 1
                let toRead = Int(clamping: remaining)
                do {
                    let chunk = try await resource.readBytes(at: cursor, count: toRead)
                    if chunk.isEmpty { break }
                    if Task.isCancelled {
                        connection.cancel()
                        return
                    }
                    let stillActiveAfterRead = await resource.isActive(generation: gen)
                    if !stillActiveAfterRead {
                        connection.cancel()
                        return
                    }
                    let sentOK = await self.sendChunkAsync(on: connection, data: chunk)
                    if !sentOK {
                        connection.cancel()
                        return
                    }
                    if cursor == targetRange.start { StreamIssues.shared.record(nil, token: token) }
                    cursor += UInt64(chunk.count)
                } catch {
                    if !Task.isCancelled, !(error is CancellationError),
                       let issue = PlaybackIssue.classify(error), await resource.isActive(generation: gen) {
                        StreamIssues.shared.record(issue, token: token)
                    }
                    connection.cancel()
                    return
                }
            }

            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private nonisolated func sendSimpleResponse(
        on connection: NWConnection,
        status: String,
        extraHeaders: [String: String] = [:]
    ) {
        var headers = extraHeaders
        headers["Content-Length"] = "0"
        headers["Connection"] = "close"
        sendResponseHeader(on: connection, status: status, headers: headers, closeAfter: true)
    }

    private nonisolated func sendResponseHeader(
        on connection: NWConnection,
        status: String,
        headers: [String: String],
        closeAfter: Bool
    ) {
        var raw = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers {
            raw += "\(k): \(v)\r\n"
        }
        raw += "\r\n"
        let data = Data(raw.utf8)
        connection.send(content: data, isComplete: closeAfter, completion: .contentProcessed { _ in
            if closeAfter {
                connection.cancel()
            }
        })
    }

    private nonisolated func sendHeaderAsync(
        on connection: NWConnection,
        status: String,
        headers: [String: String]
    ) async -> Bool {
        var raw = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers {
            raw += "\(k): \(v)\r\n"
        }
        raw += "\r\n"
        return await sendChunkAsync(on: connection, data: Data(raw.utf8))
    }

    private nonisolated func sendChunkAsync(on connection: NWConnection, data: Data) async -> Bool {
        final class SendGuard: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private var continuation: CheckedContinuation<Bool, Never>?
            private var pendingResult: Bool?

            func install(_ cont: CheckedContinuation<Bool, Never>) {
                lock.lock()
                if let result = pendingResult {
                    resumed = true
                    lock.unlock()
                    cont.resume(returning: result)
                    return
                }
                continuation = cont
                lock.unlock()
            }

            func finish(_ value: Bool) {
                lock.lock()
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                if let cont = continuation {
                    continuation = nil
                    lock.unlock()
                    cont.resume(returning: value)
                } else {
                    pendingResult = value
                    lock.unlock()
                }
            }
        }
        let sendGuard = SendGuard()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                sendGuard.install(continuation)
                if Task.isCancelled {
                    connection.cancel()
                    sendGuard.finish(false)
                    return
                }
                connection.send(content: data, isComplete: false, completion: .contentProcessed { error in
                    sendGuard.finish(error == nil)
                })
            }
        } onCancel: {
            connection.cancel()
            sendGuard.finish(false)
        }
    }

    private static func generateRandomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }
}

public enum PlaybackIssue: Sendable {
    case authentication, timeout, decoding, network

    public static func classify(_ message: String) -> PlaybackIssue? {
        let lower = message.lowercased()
        if lower.range(of: #"\b(?:http(?:/\d(?:\.\d)?)?|status(?: code)?)\s*[:=]?\s*(401|403)\b"#, options: .regularExpression) != nil ||
            lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("permission denied") {
            return .authentication
        }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("超时") {
            return .timeout
        }
        if lower.contains("decode") || lower.contains("unknown format") || lower.contains("unrecognized file format") || lower.contains("解码") || lower.contains("codec") || lower.contains("corrupt") {
            return .decoding
        }
        if lower.contains("network") || lower.contains("connect") || lower.contains("offline") || lower.contains("unreachable") {
            return .network
        }
        return nil
    }

    public static func classify(_ error: Error) -> PlaybackIssue? {
        if let vfs = error as? VFSError {
            switch vfs {
            case .permissionDenied: return .authentication
            case .connectionFailed(let msg): return classify(msg) ?? .network
            default: break
            }
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .cancelled: return nil
            case .userAuthenticationRequired, .noPermissionsToReadFile: return .authentication
            case .timedOut: return .timeout
            case .cannotDecodeRawData, .cannotDecodeContentData, .cannotParseResponse: return .decoding
            default: return .network
            }
        }
        return classify(error.localizedDescription)
    }

    public func text(english: Bool) -> String {
        switch self {
        case .authentication: return english ? "Authentication failed." : "认证失败，请检查权限。"
        case .timeout: return english ? "Connection timed out." : "连接超时，请稍后重试。"
        case .decoding: return english ? "Media decoding error." : "媒体解码失败。"
        case .network: return english ? "Network unavailable." : "网络连接异常。"
        }
    }
}

public final class StreamIssues: @unchecked Sendable {
    public static let shared = StreamIssues()
    private let lock = NSLock()
    private var entries: [(key: String, issue: PlaybackIssue)] = []

    func record(_ issue: PlaybackIssue?, token: String) {
        guard !token.isEmpty else { return }
        let key = token
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.key == key }
        if let issue {
            if entries.count >= 32 { entries.removeFirst() }
            entries.append((key, issue))
        }
    }

    public func issue(for url: URL?) -> PlaybackIssue? {
        guard let url, url.host == "127.0.0.1",
              url.pathComponents.count >= 3, url.pathComponents[1] == "stream" else { return nil }
        let key = url.pathComponents[2]
        lock.lock()
        defer { lock.unlock() }
        return entries.first { $0.key == key }?.issue
    }
}
