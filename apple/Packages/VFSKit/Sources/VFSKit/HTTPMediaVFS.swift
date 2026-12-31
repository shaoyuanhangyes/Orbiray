import Foundation

/// HTTP / HTTPS / HLS（.m3u8）只读 VFS 适配器：
/// - 若目标路径直接指向视频文件或 `.m3u8` 流，根目录直接返回单条可播项
/// - 若目标路径返回 HTML 目录索引（如 Nginx / Apache / Python http.server），自动解析目录与文件列表
public actor HTTPMediaVFS: VFSFileSystem {
    public nonisolated let protocolKind: VFSProtocolKind = .http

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
        self.rootPath = (try? VFSPathNormalizer.normalize(rootPath)) ?? ""
        self.session = session

        var merged = customHeaders
        if let token = bearerToken, !token.isEmpty, merged["Authorization"] == nil {
            merged["Authorization"] = "Bearer \(token)"
        } else if let user = username, !user.isEmpty, merged["Authorization"] == nil {
            let encoded = Data("\(user):\(password ?? "")".utf8).base64EncodedString()
            merged["Authorization"] = "Basic \(encoded)"
        }
        self.headers = merged
    }

    public func authHeaders() -> [String: String] {
        headers
    }

    public func resolveURL(for relativePath: String, isDirectory: Bool = false) throws -> URL {
        let normalizedRel = try VFSPathNormalizer.normalize(relativePath)
        var url = baseURL
        let basePath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // 若用户把完整文件路径直接写在 baseURL 中且 relativePath 为空，直接返回 baseURL
        if normalizedRel.isEmpty && rootPath.isEmpty && !basePath.isEmpty && Self.looksLikePlayableFile(basePath) {
            return url
        }
        let segments = [rootPath, normalizedRel]
            .filter { !$0.isEmpty }
            .flatMap { $0.split(separator: "/").map(String.init) }
        for part in segments {
            url.appendPathComponent(part, isDirectory: false)
        }
        if isDirectory {
            if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                if !comps.path.hasSuffix("/") {
                    comps.path += "/"
                }
                if let resolved = comps.url {
                    url = resolved
                }
            }
        }
        return url
    }

    public func listDirectory(at relativePath: String = "") async throws -> [VFSEntry] {
        let normalizedDir = try VFSPathNormalizer.normalize(relativePath)

        // 直连单文件或 HLS .m3u8 入口：无需抓取整个视频内容，直接返回可播条目
        if normalizedDir.isEmpty {
            let directCandidate = try resolveURL(for: "", isDirectory: false)
            if Self.looksLikePlayableFile(directCandidate.path) {
                let name = directCandidate.lastPathComponent.isEmpty ? "stream.m3u8" : directCandidate.lastPathComponent
                let headInfo = try? await probeHead(url: directCandidate)
                let mime = headInfo?.contentType ?? VFSMimeType.forFilename(name)
                return [
                    VFSEntry(
                        name: name,
                        relativePath: "",
                        isDirectory: false,
                        size: headInfo?.size ?? 0,
                        contentType: mime
                    )
                ]
            }
        }

        let dirURL = try resolveURL(for: normalizedDir, isDirectory: true)
        var req = URLRequest(url: dirURL)
        req.httpMethod = "GET"
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        // 流式读取响应头：若无后缀端点直接返回 video/* / mpegurl，立即结束连接并返回单条可播项，绝不将数 GB 视频全量读入 RAM。
        let (bytes, response) = try await session.bytes(for: req)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("HTTP 认证失败（HTTP \(http.statusCode)）")
            }
            if http.statusCode == 404 {
                throw VFSError.notFound(relativePath)
            }
            throw VFSError.connectionFailed("HTTP listing failed (HTTP \(http.statusCode))")
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let contentLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0
        if contentType.contains("mpegurl")
            || contentType.hasPrefix("video/")
            || contentType.hasPrefix("audio/")
            || contentType.contains("application/octet-stream") {
            let candidateName = dirURL.lastPathComponent
            let name = (candidateName.isEmpty || candidateName == "/") ? "stream" : candidateName
            return [
                VFSEntry(
                    name: name,
                    relativePath: normalizedDir,
                    isDirectory: false,
                    size: contentLength,
                    contentType: contentType
                )
            ]
        }

        // HTML 目录索引限流读取（上限 4 MiB），防止恶意/误配大文件引发 OOM
        let maxHTMLBytes = 4 * 1024 * 1024
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= maxHTMLBytes {
                break
            }
        }

        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return []
        }

        let links = Self.parseHTMLDirectoryLinks(html: html)
        var entries: [VFSEntry] = []
        var seen = Set<String>()

        for href in links {
            let isDir = href.hasSuffix("/")
            let stripped = href.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !stripped.isEmpty, stripped != ".", stripped != ".." else { continue }
            guard let decoded = stripped.removingPercentEncoding, !decoded.isEmpty else { continue }
            // 仅取单级子项，防止重复或越界
            guard !decoded.contains("/") else { continue }
            guard seen.insert(decoded).inserted else { continue }

            let relPath = normalizedDir.isEmpty ? decoded : "\(normalizedDir)/\(decoded)"
            entries.append(
                VFSEntry(
                    name: decoded,
                    relativePath: relPath,
                    isDirectory: isDir,
                    size: 0,
                    contentType: isDir ? "inode/directory" : VFSMimeType.forFilename(decoded)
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
        let normalized = try VFSPathNormalizer.normalize(relativePath)
        let url = try resolveURL(for: normalized, isDirectory: false)
        let head = try await probeHead(url: url)
        let name = url.lastPathComponent.isEmpty ? "stream" : url.lastPathComponent
        return VFSEntry(
            name: name,
            relativePath: normalized,
            isDirectory: false,
            size: head.size,
            contentType: head.contentType ?? VFSMimeType.forFilename(name)
        )
    }

    public func openFile(at relativePath: String) async throws -> any VFSFileHandle {
        let info = try await stat(at: relativePath)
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

    private func probeHead(url: URL) async throws -> (size: UInt64, contentType: String?) {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.connectionFailed("Invalid HTTP HEAD response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VFSError.permissionDenied("HTTP 认证失败（HTTP \(http.statusCode)）")
        }
        if http.statusCode == 404 {
            throw VFSError.notFound(url.lastPathComponent)
        }
        let headAllowed = (200...299).contains(http.statusCode)
        if !headAllowed && http.statusCode != 405 && http.statusCode != 501 {
            throw VFSError.connectionFailed("HTTP HEAD failed (HTTP \(http.statusCode))")
        }
        var size = headAllowed ? (http.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0) : 0
        var contentType = headAllowed ? http.value(forHTTPHeaderField: "Content-Type") : nil
        if size == 0 {
            // 使用 bytes(for:) 仅读取响应头后立即 cancel，杜绝服务端忽略 Range 返回 200 全文导致整部视频读进内存 OOM。
            var rangeReq = URLRequest(url: url)
            rangeReq.httpMethod = "GET"
            rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            for (k, v) in headers { rangeReq.setValue(v, forHTTPHeaderField: k) }
            do {
                let (bytes, rangeResp) = try await session.bytes(for: rangeReq)
                defer { bytes.task.cancel() }
                guard let rangeHTTP = rangeResp as? HTTPURLResponse else {
                    if !headAllowed {
                        throw VFSError.connectionFailed("Invalid HTTP Range response")
                    }
                    return (size, contentType)
                }
                let code = rangeHTTP.statusCode
                if code == 401 || code == 403 {
                    throw VFSError.permissionDenied("HTTP 认证失败（HTTP \(code)）")
                }
                if code == 404 {
                    throw VFSError.notFound(url.lastPathComponent)
                }
                if code == 206 || code == 416 {
                    if contentType == nil {
                        contentType = rangeHTTP.value(forHTTPHeaderField: "Content-Type")
                    }
                    if let cr = rangeHTTP.value(forHTTPHeaderField: "Content-Range"),
                       cr.lowercased().hasPrefix("bytes "),
                       let slash = cr.lastIndex(of: "/") {
                        let tail = cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)
                        if tail != "*", let total = UInt64(tail) {
                            size = total
                        }
                    }
                } else if code == 200 {
                    if contentType == nil {
                        contentType = rangeHTTP.value(forHTTPHeaderField: "Content-Type")
                    }
                    if let cl = rangeHTTP.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) {
                        size = cl
                    }
                } else if !headAllowed {
                    throw VFSError.connectionFailed("HTTP Range probe failed (HTTP \(code))")
                }
            } catch let error as CancellationError {
                throw error
            } catch let error as VFSError {
                throw error
            } catch {
                try Task.checkCancellation()
                if !headAllowed {
                    throw VFSError.connectionFailed(error.localizedDescription)
                }
            }
        }
        return (size, contentType)
    }

    private static func looksLikePlayableFile(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return VFSMimeType.videoExtensions.contains(ext)
    }

    static func parseHTMLDirectoryLinks(html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"href\s*=\s*["']([^"']+)["']"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var results: [String] = []
        for match in matches where match.numberOfRanges >= 2 {
            let href = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if href.isEmpty || href.hasPrefix("?") || href.hasPrefix("#") || href.hasPrefix("/")
                || href.hasPrefix("http://") || href.hasPrefix("https://")
                || href.hasPrefix("../") || href == ".." || href == "." {
                continue
            }
            results.append(href)
        }
        return results
    }
}
