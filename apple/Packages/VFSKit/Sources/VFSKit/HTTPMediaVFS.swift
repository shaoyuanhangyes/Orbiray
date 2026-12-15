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
        if isDirectory, !url.absoluteString.hasSuffix("/") {
            url = URL(string: url.absoluteString + "/") ?? url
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

        let (data, response) = try await session.data(for: req)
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
        if contentType.contains("mpegurl") || contentType.hasPrefix("video/") {
            let name = dirURL.lastPathComponent.isEmpty ? "stream" : dirURL.lastPathComponent
            return [
                VFSEntry(
                    name: name,
                    relativePath: normalizedDir,
                    isDirectory: false,
                    size: UInt64(data.count),
                    contentType: contentType
                )
            ]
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
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VFSError.permissionDenied("HTTP 认证失败（HTTP \(http.statusCode)）")
            }
            if http.statusCode == 404 {
                throw VFSError.notFound(url.lastPathComponent)
            }
            throw VFSError.connectionFailed("HTTP HEAD failed (HTTP \(http.statusCode))")
        }
        let size = http.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) ?? 0
        return (size, http.value(forHTTPHeaderField: "Content-Type"))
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
