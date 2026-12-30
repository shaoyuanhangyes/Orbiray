import Foundation

/// WebDAV 只读随机访问句柄（基于 HTTP Range 请求）。
public actor WebDAVFileHandle: VFSFileHandle {
    public let length: UInt64
    public let contentType: String

    private let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private var isClosed = false
    private var cancelEpoch: UInt64 = 0

    public init(
        url: URL,
        length: UInt64,
        contentType: String,
        headers: [String: String],
        session: URLSession
    ) {
        self.url = url
        self.length = length
        self.contentType = contentType
        self.headers = headers
        self.session = session
    }

    public func read(at offset: UInt64, length readLength: Int) async throws -> Data {
        guard !isClosed else { throw VFSError.closed }
        if Task.isCancelled { throw VFSError.cancelled }
        guard readLength > 0, offset < self.length else { return Data() }

        let epoch = cancelEpoch
        let clamped = min(UInt64(readLength), self.length - offset)
        let endInclusive = offset + clamped - 1

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("bytes=\(offset)-\(endInclusive)", forHTTPHeaderField: "Range")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let (asyncBytes, response) = try await session.bytes(for: req)
        if isClosed { throw VFSError.closed }
        if cancelEpoch != epoch || Task.isCancelled { throw VFSError.cancelled }

        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid WebDAV HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("WebDAV HTTP \(http.statusCode)")
            }
            if http.statusCode == 404 {
                throw VFSError.notFound(url.lastPathComponent)
            }
            throw VFSError.connectionFailed("WebDAV Range read failed (HTTP \(http.statusCode))")
        }
        guard http.statusCode == 206 else {
            // 服务端忽略 Range 返回 200/其他 2xx：绝不将整片缓冲进内存，立即取消读取并明确报错
            asyncBytes.task.cancel()
            throw VFSError.unsupported("WebDAV server ignored Range request (HTTP \(http.statusCode))")
        }

        // 严格校验 206 Content-Range：必须存在、格式合法、起止与请求匹配、总长合法且实际返回字节数一致
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let parsedRange = WebDAVVFS.parseContentRange(contentRange) else {
            asyncBytes.task.cancel()
            throw VFSError.connectionFailed("WebDAV 206 missing or invalid Content-Range")
        }
        let expectedEnd = offset + clamped - 1
        guard parsedRange.start == offset,
              parsedRange.end == expectedEnd,
              parsedRange.total >= parsedRange.end + 1,
              (length == 0 || parsedRange.total == length) else {
            asyncBytes.task.cancel()
            throw VFSError.connectionFailed(
                "WebDAV 206 Content-Range mismatch (expected \(offset)-\(expectedEnd)/\(length), got \(parsedRange.start)-\(parsedRange.end)/\(parsedRange.total))"
            )
        }

        // 校验 Content-Length（若存在必须与请求的 targetCount 严格一致）
        let targetCount = Int(clamped)
        if let contentLengthStr = http.value(forHTTPHeaderField: "Content-Length"),
           let contentLength = Int(contentLengthStr.trimmingCharacters(in: .whitespaces)),
           contentLength != targetCount {
            asyncBytes.task.cancel()
            throw VFSError.connectionFailed("WebDAV 206 Content-Length mismatch (expected \(targetCount), got \(contentLength))")
        }

        // 按 64 KiB 块批量拷贝，避免逐字节 append 与逐字节 actor 状态检查的吞吐瓶颈
        var data = Data()
        data.reserveCapacity(targetCount)
        var chunk = [UInt8]()
        let chunkCap = 64 * 1024
        chunk.reserveCapacity(min(targetCount, chunkCap))

        for try await byte in asyncBytes {
            if data.count + chunk.count >= targetCount {
                // 收到超过请求长度的多余字节，严格拒绝而不是静默截断
                asyncBytes.task.cancel()
                throw VFSError.connectionFailed("WebDAV 206 body exceeds requested length (\(targetCount) bytes)")
            }
            chunk.append(byte)
            if chunk.count >= chunkCap {
                if isClosed {
                    asyncBytes.task.cancel()
                    throw VFSError.closed
                }
                if cancelEpoch != epoch || Task.isCancelled {
                    asyncBytes.task.cancel()
                    throw VFSError.cancelled
                }
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            if isClosed { throw VFSError.closed }
            if cancelEpoch != epoch || Task.isCancelled { throw VFSError.cancelled }
            data.append(contentsOf: chunk)
        }
        guard data.count == targetCount else {
            throw VFSError.connectionFailed("WebDAV 206 truncated body (expected \(targetCount) bytes, got \(data.count))")
        }
        return data
    }

    public func cancel() async {
        cancelEpoch &+= 1
    }

    public func close() async {
        isClosed = true
        cancelEpoch &+= 1
    }
}

/// WebDAV 只读 VFS 适配器：支持 HTTP/HTTPS、Basic/Bearer 认证、`PROPFIND Depth: 1` 目录列举、`HEAD` stat 与 Range 随机读。
public actor WebDAVVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind = .webdav

    public let baseURL: URL
    public let rootPath: String
    private let headers: [String: String]
    private let session: URLSession

    public init(
        baseURL: URL,
        rootPath: String = "",
        username: String? = nil,
        password: String? = nil,
        bearerToken: String? = nil,
        customHeaders: [String: String] = [:],
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.baseURL = baseURL
        self.rootPath = (try? Self.normalizeDAVPath(rootPath)) ?? rootPath
        self.session = session

        var merged = customHeaders
        if let token = bearerToken, !token.isEmpty, merged["Authorization"] == nil {
            merged["Authorization"] = "Bearer \(token)"
        } else if let user = username, !user.isEmpty, merged["Authorization"] == nil {
            let raw = "\(user):\(password ?? "")"
            let encoded = Data(raw.utf8).base64EncodedString()
            merged["Authorization"] = "Basic \(encoded)"
        }
        self.headers = merged
    }

    public func authHeaders() -> [String: String] {
        headers
    }

    // WebDAV names may contain significant leading/trailing spaces.
    private static func normalizeDAVPath(_ path: String) throws -> String {
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard !parts.contains(".."), !path.contains("\0"), !path.contains("\\") else {
            throw VFSError.invalidPath(path)
        }
        return parts.joined(separator: "/")
    }

    public func resolveURL(for relativePath: String, isDirectory: Bool = false) throws -> URL {
        let normalizedRel = try Self.normalizeDAVPath(relativePath)
        var url = baseURL
        let baseComponents = [try Self.normalizeDAVPath(rootPath), normalizedRel]
            .filter { !$0.isEmpty }
            .flatMap { $0.split(separator: "/").map(String.init) }
        for part in baseComponents {
            url.appendPathComponent(part, isDirectory: false)
        }
        if isDirectory, !url.absoluteString.hasSuffix("/") {
            url = URL(string: url.absoluteString + "/") ?? url
        }
        return url
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        let normalizedDir = try Self.normalizeDAVPath(relativePath)
        let dirURL = try resolveURL(for: normalizedDir, isDirectory: true)

        var req = URLRequest(url: dirURL)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:getcontentlength/>
            <D:getcontenttype/>
            <D:getlastmodified/>
            <D:resourcetype/>
          </D:prop>
        </D:propfind>
        """.utf8)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid WebDAV PROPFIND response")
        }
        guard http.statusCode == 207 || (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("WebDAV 认证失败（HTTP \(http.statusCode)）")
            }
            if http.statusCode == 404 {
                throw VFSError.notFound(relativePath)
            }
            throw VFSError.connectionFailed("WebDAV PROPFIND failed (HTTP \(http.statusCode))")
        }

        let rawItems = try WebDAVMultiStatusParser.parse(data: data)
        let requestedPath = dirURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var entries: [VFSEntry] = []
        for item in rawItems {
            guard let itemPath = Self.hrefPath(item.href), itemPath != requestedPath,
                  let last = itemPath.split(separator: "/").last else { continue }
            let decodedName = String(last)
            let entryRelPath = normalizedDir.isEmpty ? decodedName : "\(normalizedDir)/\(decodedName)"
            let mime = item.isDirectory
                ? "inode/directory"
                : (item.contentType?.isEmpty == false ? item.contentType! : VFSMimeType.forFilename(decodedName))

            entries.append(
                VFSEntry(
                    name: decodedName,
                    relativePath: entryRelPath,
                    isDirectory: item.isDirectory,
                    size: item.contentLength,
                    modifiedAt: item.lastModified,
                    contentType: mime
                )
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public func stat(at relativePath: String) async throws -> VFSEntry {
        let normalized = try Self.normalizeDAVPath(relativePath)
        let url = try resolveURL(for: normalized, isDirectory: false)
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid WebDAV HEAD response")
        }

        let name = URL(fileURLWithPath: normalized).lastPathComponent
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VFSError.permissionDenied("WebDAV 认证失败（HTTP \(http.statusCode)）")
        }
        if http.statusCode == 404 {
            throw VFSError.notFound(relativePath)
        }

        // HEAD 成功且带有效 Content-Length 时直接返回
        if (200...299).contains(http.statusCode),
           let size = http.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init),
           size > 0 {
            let mime = http.value(forHTTPHeaderField: "Content-Type") ?? VFSMimeType.forFilename(name)
            return VFSEntry(
                name: name,
                relativePath: normalized,
                isDirectory: false,
                size: size,
                contentType: mime
            )
        }

        // HEAD 405 或缺少有效 Content-Length 时，改用 GET Range: bytes=0-0 探测文件总长度与随机读能力
        if http.statusCode == 405 || (200...299).contains(http.statusCode) {
            return try await probeStatWithRangeGET(url: url, normalized: normalized, name: name, fallbackMime: http.value(forHTTPHeaderField: "Content-Type"))
        }

        throw VFSError.connectionFailed("WebDAV HEAD failed (HTTP \(http.statusCode))")
    }

    private func probeStatWithRangeGET(url: URL, normalized: String, name: String, fallbackMime: String?) async throws -> VFSEntry {
        var rangeReq = URLRequest(url: url)
        rangeReq.httpMethod = "GET"
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (k, v) in headers {
            rangeReq.setValue(v, forHTTPHeaderField: k)
        }

        let (asyncBytes, response) = try await session.bytes(for: rangeReq)
        defer { asyncBytes.task.cancel() }

        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid WebDAV Range probe response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VFSError.permissionDenied("WebDAV 认证失败（HTTP \(http.statusCode)）")
        }
        if http.statusCode == 404 {
            throw VFSError.notFound(normalized)
        }
        guard (200...299).contains(http.statusCode) else {
            throw VFSError.connectionFailed("WebDAV Range probe failed (HTTP \(http.statusCode))")
        }
        guard http.statusCode == 206,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = Self.parseContentRange(contentRange),
              parsed.start == 0,
              parsed.total > 0 else {
            throw VFSError.unsupported("WebDAV server does not support Range requests or valid Content-Range (HTTP \(http.statusCode))")
        }

        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? fallbackMime ?? VFSMimeType.forFilename(name)
        return VFSEntry(
            name: name,
            relativePath: normalized,
            isDirectory: false,
            size: parsed.total,
            contentType: mime
        )
    }

    /// 解析 `Content-Range: bytes <start>-<end>/<total>`。
    public static func parseContentRange(_ header: String) -> (start: UInt64, end: UInt64, total: UInt64)? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst(6)
        let parts = spec.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let total = UInt64(parts[1].trimmingCharacters(in: .whitespaces)),
              total > 0 else {
            return nil
        }
        let rangeParts = parts[0].split(separator: "-", maxSplits: 1)
        guard rangeParts.count == 2,
              let start = UInt64(rangeParts[0].trimmingCharacters(in: .whitespaces)),
              let end = UInt64(rangeParts[1].trimmingCharacters(in: .whitespaces)),
              start <= end else {
            return nil
        }
        return (start, end, total)
    }

    /// 普通播放准备阶段专用：仅发一次 `GET Range: bytes=0-0` 探测随机读能力与总长度，避免重复 `HEAD`。
    /// - 401/403 抛出 `permissionDenied`（不回退）
    /// - 404 抛出 `notFound`（不回退）
    /// - 5xx 等服务端错误抛出 `connectionFailed`（不回退）
    /// - 200 / 无效 Content-Range 抛出 `unsupported`（供上层安全回退带鉴权直连）
    public func openFileWithRangeProbe(at relativePath: String) async throws -> any VFSFileHandle {
        let normalized = try Self.normalizeDAVPath(relativePath)
        let url = try resolveURL(for: normalized, isDirectory: false)
        let name = URL(fileURLWithPath: normalized).lastPathComponent
        let info = try await probeStatWithRangeGET(url: url, normalized: normalized, name: name, fallbackMime: nil)
        return WebDAVFileHandle(
            url: url,
            length: info.size,
            contentType: info.contentType,
            headers: headers,
            session: session
        )
    }

    public func openFile(at relativePath: String) async throws -> any VFSFileHandle {
        let info = try await stat(at: relativePath)
        guard !info.isDirectory else {
            throw VFSError.invalidPath("Cannot open WebDAV directory as file: \(relativePath)")
        }
        let url = try resolveURL(for: relativePath, isDirectory: false)
        return WebDAVFileHandle(
            url: url,
            length: info.size,
            contentType: info.contentType,
            headers: headers,
            session: session
        )
    }

    public func directPlaybackTarget(for entry: VFSEntry) throws -> RemotePlaybackTarget {
        let url = try resolveURL(for: entry.relativePath, isDirectory: false)
        let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
        return .directURL(
            url: url,
            headers: headers,
            title: entry.name,
            hintsExtension: ext.isEmpty ? nil : ext,
            onRelease: nil
        )
    }

    /// 删除 WebDAV 远端文件或目录（HTTP `DELETE`）。
    public func deleteItem(at relativePath: String, isDirectory: Bool = false) async throws {
        let targetURL = try resolveURL(for: relativePath, isDirectory: isDirectory)
        var req = URLRequest(url: targetURL)
        req.httpMethod = "DELETE"
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid WebDAV DELETE response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("WebDAV 拒绝删除（HTTP \(http.statusCode)）")
            }
            if http.statusCode == 404 {
                throw VFSError.notFound(relativePath)
            }
            throw VFSError.connectionFailed("WebDAV DELETE failed (HTTP \(http.statusCode))")
        }
    }

    /// 重命名 WebDAV 远端同目录文件或文件夹（HTTP `MOVE` + `Overwrite: F` 防止误覆盖）。
    public func renameItem(at relativePath: String, to newName: String, isDirectory: Bool = false) async throws -> String {
        let cleaned = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains("/"), !cleaned.contains("\\"), cleaned != ".", cleaned != ".." else {
            throw VFSError.invalidPath("Invalid WebDAV destination name: \(newName)")
        }
        let normalizedRel = try Self.normalizeDAVPath(relativePath)
        let parentRel = (normalizedRel as NSString).deletingLastPathComponent
        let newRel = (parentRel.isEmpty || parentRel == ".") ? cleaned : "\(parentRel)/\(cleaned)"

        let srcURL = try resolveURL(for: normalizedRel, isDirectory: isDirectory)
        let dstURL = try resolveURL(for: newRel, isDirectory: isDirectory)

        var req = URLRequest(url: srcURL)
        req.httpMethod = "MOVE"
        req.setValue(dstURL.absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("F", forHTTPHeaderField: "Overwrite")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid WebDAV MOVE response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("WebDAV 拒绝重命名（HTTP \(http.statusCode)）")
            }
            if http.statusCode == 412 {
                throw VFSError.invalidPath("目标文件名已存在")
            }
            throw VFSError.connectionFailed("WebDAV MOVE failed (HTTP \(http.statusCode))")
        }
        return newRel
    }

    // Decode each href segment once. A literal "%20" arrives as "%2520".
    private static func hrefPath(_ href: String) -> String? {
        let raw: String
        if let parts = URLComponents(string: href), parts.scheme != nil {
            raw = parts.percentEncodedPath
        } else {
            raw = href
        }
        var names = [String]()
        for segment in raw.split(separator: "/") {
            let name = String(segment).removingPercentEncoding ?? String(segment)
            guard !name.contains("/"), !name.contains("\\"), !name.contains("\0"),
                  name != ".", name != ".." else { return nil }
            names.append(name)
        }
        return names.joined(separator: "/")
    }
}

private struct WebDAVRawItem {
    var href: String = ""
    var displayName: String?
    var contentLength: UInt64 = 0
    var contentType: String?
    var lastModified: Date?
    var isDirectory: Bool = false
}

private final class WebDAVMultiStatusParser: NSObject, XMLParserDelegate {
    private var items: [WebDAVRawItem] = []
    private var currentItem: WebDAVRawItem?
    private var currentText = ""
    private var inResourceType = false

    static func parse(data: Data) throws -> [WebDAVRawItem] {
        let delegate = WebDAVMultiStatusParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.items.isEmpty else {
            throw VFSError.connectionFailed("WebDAV 目录响应不完整")
        }
        return delegate.items
    }

    private func localName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...]).lowercased()
        }
        return elementName.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        currentText = ""
        switch name {
        case "response":
            currentItem = WebDAVRawItem()
        case "resourcetype":
            inResourceType = true
        case "collection":
            if inResourceType {
                currentItem?.isDirectory = true
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href":
            if currentItem?.href.isEmpty == true {
                currentItem?.href = trimmed
                if trimmed.hasSuffix("/") {
                    currentItem?.isDirectory = true
                }
            }
        case "displayname":
            if !trimmed.isEmpty {
                currentItem?.displayName = trimmed
            }
        case "getcontentlength":
            if let len = UInt64(trimmed) {
                currentItem?.contentLength = len
            }
        case "getcontenttype":
            if !trimmed.isEmpty {
                currentItem?.contentType = trimmed
            }
        case "getlastmodified":
            if !trimmed.isEmpty {
                currentItem?.lastModified = Self.parseHTTPDate(trimmed)
            }
        case "resourcetype":
            inResourceType = false
        case "response":
            if let item = currentItem, !item.href.isEmpty {
                items.append(item)
            }
            currentItem = nil
        default:
            break
        }
        currentText = ""
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in ["EEE, dd MMM yyyy HH:mm:ss zzz", "yyyy-MM-dd'T'HH:mm:ssZ"] {
            formatter.dateFormat = fmt
            if let d = formatter.date(from: value) {
                return d
            }
        }
        return nil
    }
}
