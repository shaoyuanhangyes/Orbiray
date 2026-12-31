import Darwin
import Foundation
import Network

/// 发现的局域网 DLNA / UPnP 投屏渲染设备（MediaRenderer / AVTransport:1）。
public struct DLNADevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let manufacturer: String
    public let locationURL: URL
    public let avTransportControlURL: URL

    public init(
        id: String,
        name: String,
        manufacturer: String = "",
        locationURL: URL,
        avTransportControlURL: URL
    ) {
        self.id = id
        self.name = name
        self.manufacturer = manufacturer
        self.locationURL = locationURL
        self.avTransportControlURL = avTransportControlURL
    }
}

/// 纯函数协议解析与构造工具（可在单元测试离线验证 SSDP/UPnP/SOAP 报文）。
public enum DLNAProtocolCodec {
    public static let ssdpMulticastHost = "239.255.255.250"
    public static let ssdpPort: UInt16 = 1900

    public static var mSearchPayload: String {
        [
            "M-SEARCH * HTTP/1.1",
            "HOST: 239.255.255.250:1900",
            "MAN: \"ssdp:discover\"",
            "MX: 2",
            "ST: urn:schemas-upnp-org:device:MediaRenderer:1",
            "",
            ""
        ].joined(separator: "\r\n")
    }

    public static func extractLocationURL(from ssdpResponse: String) -> URL? {
        for line in ssdpResponse.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("location:") {
                let raw = trimmed.dropFirst("location:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if let url = URL(string: raw), let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https") {
                    return url
                }
            }
        }
        return nil
    }

    public static func parseDeviceDescription(xml: String, locationURL: URL) -> DLNADevice? {
        func firstTag(_ tag: String, in text: String) -> String? {
            let pattern = "<(?:[a-zA-Z0-9_-]+:)?\(tag)[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9_-]+:)?\(tag)>"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  match.numberOfRanges >= 2,
                  let range = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 查找包含 AVTransport 的 <service> 块并提取 controlURL
        let servicePattern = "<(?:[a-zA-Z0-9_-]+:)?service[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9_-]+:)?service>"
        guard let serviceRegex = try? NSRegularExpression(pattern: servicePattern, options: [.caseInsensitive]) else {
            return nil
        }
        let matches = serviceRegex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))
        var controlPath: String?
        for m in matches {
            guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: xml) else { continue }
            let block = String(xml[r])
            if let st = firstTag("serviceType", in: block), st.localizedCaseInsensitiveContains("AVTransport") {
                if let ctrl = firstTag("controlURL", in: block), !ctrl.isEmpty {
                    controlPath = ctrl
                    break
                }
            }
        }
        guard let controlPath else { return nil }

        let baseURL: URL
        if let urlBase = firstTag("URLBase", in: xml), let parsedBase = URL(string: urlBase) {
            baseURL = parsedBase
        } else {
            var comps = URLComponents(url: locationURL, resolvingAgainstBaseURL: false)
            comps?.path = ""
            comps?.query = nil
            comps?.fragment = nil
            baseURL = comps?.url ?? locationURL
        }
        guard let resolvedControlURL = URL(string: controlPath, relativeTo: baseURL)?.absoluteURL else {
            return nil
        }

        let name = firstTag("friendlyName", in: xml) ?? (locationURL.host ?? "DLNA TV")
        let manufacturer = firstTag("manufacturer", in: xml) ?? ""
        let udn = firstTag("UDN", in: xml) ?? resolvedControlURL.absoluteString

        return DLNADevice(
            id: udn,
            name: decodeXMLEntities(name),
            manufacturer: decodeXMLEntities(manufacturer),
            locationURL: locationURL,
            avTransportControlURL: resolvedControlURL
        )
    }

    public static func formatSOAPTime(_ seconds: Double) -> String {
        let clamped = max(0, Int((seconds.isFinite ? seconds : 0).rounded()))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    public static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func decodeXMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    public static func soapEnvelope(action: String, bodyInner: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
              \(bodyInner)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """
    }

    public static func didlLiteMetadata(title: String, streamURL: URL, mimeType: String) -> String {
        let safeTitle = escapeXML(title)
        let safeURL = escapeXML(streamURL.absoluteString)
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
          <item id="0" parentID="-1" restricted="1">
            <dc:title>\(safeTitle)</dc:title>
            <upnp:class>object.item.videoItem</upnp:class>
            <res protocolInfo="http-get:*:\(mimeType):DLNA.ORG_OP=01;DLNA.ORG_CI=0">\(safeURL)</res>
          </item>
        </DIDL-Lite>
        """
    }

    public static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "mov": return "video/quicktime"
        case "ts", "m2ts": return "video/mp2t"
        case "avi": return "video/x-msvideo"
        case "webm": return "video/webm"
        case "m3u8": return "application/vnd.apple.mpegurl"
        default: return "video/mp4"
        }
    }

    /// 查找本机局域网 IPv4（优先 `en0` Wi-Fi），供局域网 DLNA 电视拉流。
    public static func primaryLANIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                let name = String(cString: current.pointee.ifa_name)
                if name == "en0" { return ip }
                if fallback == nil { fallback = ip }
            }
        }
        return fallback
    }
}

/// 轻量局域网 HTTP/1.1 Range 文件服务器：当投屏本地视频到局域网 DLNA 电视时按需启动，停止投屏即刻关闭。
private final class DLNALANFileServer: @unchecked Sendable {
    private let fileURL: URL
    private let fileSize: UInt64
    private let mimeType: String
    private let token: String
    private let queue = DispatchQueue(label: "com.orbiray.dlna-http-server", qos: .userInitiated)
    private var listener: NWListener?
    private(set) var streamURL: URL

    init?(fileURL: URL) {
        guard fileURL.isFileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 0,
              let lanIP = DLNAProtocolCodec.primaryLANIPv4Address() else {
            return nil
        }
        self.fileURL = fileURL
        self.fileSize = size
        self.mimeType = DLNAProtocolCodec.mimeType(for: fileURL)
        self.token = UUID().uuidString.replacingOccurrences(of: "-", with: "")

        let params = NWParameters.tcp
        guard let listener = try? NWListener(using: params) else { return nil }
        self.listener = listener
        let sem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                boundPort = listener.port?.rawValue ?? 0
                sem.signal()
            case .failed, .cancelled:
                sem.signal()
            default:
                break
            }
        }
        self.streamURL = URL(string: "http://\(lanIP):1/\(token)")!
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + .seconds(2))
        guard boundPort > 0,
              let url = URL(string: "http://\(lanIP):\(boundPort)/\(token)/\(fileURL.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video.mp4")") else {
            stop()
            return nil
        }
        self.streamURL = url
    }

    deinit { stop() }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self, error == nil, let data,
                  let text = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let lines = text.components(separatedBy: "\r\n")
            let first = lines.first?.split(separator: " ") ?? []
            guard first.count >= 2 else { conn.cancel(); return }
            let method = String(first[0]).uppercased()
            let reqPath = String(first[1])
            guard reqPath.hasPrefix("/\(self.token)/") else {
                let resp = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            var startOffset: UInt64 = 0
            var endOffset: UInt64 = self.fileSize - 1
            var isRange = false
            for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
                let val = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if val.lowercased().hasPrefix("bytes=") {
                    let pair = val.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                    if pair.count == 2 && self.fileSize > 0 {
                        if pair[0].isEmpty, let suffix = UInt64(pair[1]), suffix > 0 {
                            let clampedSuffix = min(suffix, self.fileSize)
                            startOffset = self.fileSize - clampedSuffix
                            endOffset = self.fileSize - 1
                            isRange = true
                        } else if let s = UInt64(pair[0]), s < self.fileSize {
                            let e = pair[1].isEmpty ? (self.fileSize - 1) : min(UInt64(pair[1]) ?? (self.fileSize - 1), self.fileSize - 1)
                            if s <= e {
                                startOffset = s
                                endOffset = e
                                isRange = true
                            }
                        }
                    }
                }
            }
            let contentLength = endOffset - startOffset + 1
            let statusLine = isRange ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
            var headers = [
                statusLine,
                "Content-Type: \(self.mimeType)",
                "Accept-Ranges: bytes",
                "Content-Length: \(contentLength)",
                "transferMode.dlna.org: Streaming",
                "contentFeatures.dlna.org: DLNA.ORG_OP=01;DLNA.ORG_CI=0",
                "Connection: close"
            ]
            if isRange {
                headers.append("Content-Range: bytes \(startOffset)-\(endOffset)/\(self.fileSize)")
            }
            let headerData = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            if method == "HEAD" {
                conn.send(content: headerData, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            conn.send(content: headerData, completion: .contentProcessed { [weak self] sendErr in
                guard let self, sendErr == nil else { conn.cancel(); return }
                self.streamChunks(conn: conn, offset: startOffset, remaining: contentLength)
            })
        }
    }

    private func streamChunks(conn: NWConnection, offset: UInt64, remaining: UInt64) {
        guard remaining > 0 else {
            conn.cancel()
            return
        }
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else {
            conn.cancel()
            return
        }
        let chunkSize = Int(min(remaining, 256 * 1024))
        do {
            try fh.seek(toOffset: offset)
            let chunk = try fh.read(upToCount: chunkSize) ?? Data()
            try? fh.close()
            guard !chunk.isEmpty else { conn.cancel(); return }
            let nextOff = offset + UInt64(chunk.count)
            let nextRem = remaining - UInt64(chunk.count)
            conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
                guard let self, err == nil else { conn.cancel(); return }
                self.streamChunks(conn: conn, offset: nextOff, remaining: nextRem)
            })
        } catch {
            try? fh.close()
            conn.cancel()
        }
    }
}

/// 局域网 DLNA / UPnP 发现与投屏管理器（支持 iOS 与 macOS）。
@MainActor
public final class DLNACastManager: ObservableObject {
    public static let shared = DLNACastManager()

    @Published public private(set) var devices: [DLNADevice] = []
    @Published public private(set) var isScanning: Bool = false
    @Published public private(set) var activeDevice: DLNADevice?
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var estimatedPosition: Double = 0
    @Published public private(set) var isPlayingRemote: Bool = false

    private var lastPositionAnchor: Double = 0
    private var lastPositionUptime: TimeInterval = 0
    private var scanTask: Task<Void, Never>?
    private var localServer: DLNALANFileServer?
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 6.0
        return URLSession(configuration: cfg)
    }()

    private init() {}

    public func startDiscovery() {
        scanTask?.cancel()
        isScanning = true
        errorMessage = nil
        statusMessage = uiText("正在搜索局域网 DLNA / UPnP 电视与盒子…", "Scanning LAN for DLNA / UPnP renderers…")

        scanTask = Task { [weak self] in
            let locations = await Task.detached(priority: .userInitiated) {
                Self.sendSSDPSearchAndCollectLocations(durationSeconds: 2.2)
            }.value
            guard !Task.isCancelled, let self else { return }

            var found: [DLNADevice] = []
            for loc in locations {
                if Task.isCancelled { return }
                if let dev = await self.fetchDeviceDescription(from: loc),
                   !found.contains(where: { $0.id == dev.id }) {
                    found.append(dev)
                }
            }
            guard !Task.isCancelled else { return }
            self.devices = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.isScanning = false
            self.statusMessage = found.isEmpty
                ? uiText("未发现 DLNA 投屏设备（请确认与电视处于同一局域网）", "No DLNA devices found on this LAN")
                : uiText("已发现 \(found.count) 台 DLNA 设备", "Found \(found.count) DLNA device(s)")
        }
    }

    public func stopDiscovery() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    public func cast(url: URL, title: String, to device: DLNADevice, startPosition: Double = 0) async -> Bool {
        errorMessage = nil
        localServer?.stop()
        localServer = nil

        let castURL: URL
        if url.isFileURL {
            guard let server = DLNALANFileServer(fileURL: url) else {
                errorMessage = uiText("无法创建局域网投屏流（请检查 Wi-Fi 连接）", "Failed to start LAN cast server")
                return false
            }
            localServer = server
            castURL = server.streamURL
        } else if let host = url.host?.lowercased(), host == "127.0.0.1" || host == "localhost" {
            errorMessage = uiText("当前为本机回环代理流（如 SMB），DLNA 电视无法直接访问；建议使用 AirPlay 或离线缓存后投屏。", "Loopback proxy streams cannot be accessed directly by DLNA TVs; use AirPlay or download offline first.")
            return false
        } else {
            castURL = url
        }

        let mime = DLNAProtocolCodec.mimeType(for: castURL)
        let didl = DLNAProtocolCodec.didlLiteMetadata(title: title, streamURL: castURL, mimeType: mime)
        let setURIBody = """
        <InstanceID>0</InstanceID>
        <CurrentURI>\(DLNAProtocolCodec.escapeXML(castURL.absoluteString))</CurrentURI>
        <CurrentURIMetaData>\(DLNAProtocolCodec.escapeXML(didl))</CurrentURIMetaData>
        """
        let setOK = await sendSOAP(action: "SetAVTransportURI", bodyInner: setURIBody, to: device)
        guard setOK else {
            errorMessage = uiText("投屏失败：\(device.name) 拒绝了当前媒体地址", "Cast failed: \(device.name) rejected media URI")
            localServer?.stop()
            localServer = nil
            return false
        }

        let playOK = await sendSOAP(
            action: "Play",
            bodyInner: "<InstanceID>0</InstanceID><Speed>1</Speed>",
            to: device
        )
        guard playOK else {
            errorMessage = uiText("投屏启动播放失败", "Failed to start playback on \(device.name)")
            localServer?.stop()
            localServer = nil
            return false
        }

        activeDevice = device
        isPlayingRemote = true
        lastPositionAnchor = max(0, startPosition.isFinite ? startPosition : 0)
        lastPositionUptime = ProcessInfo.processInfo.systemUptime
        estimatedPosition = lastPositionAnchor
        statusMessage = uiText("正在投屏至 \(device.name)", "Casting to \(device.name)")
        if startPosition > 2 {
            await seek(to: startPosition)
        }
        return true
    }

    public var currentPosition: Double {
        guard activeDevice != nil else { return 0 }
        guard isPlayingRemote else { return max(0, lastPositionAnchor) }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - lastPositionUptime)
        return max(0, lastPositionAnchor + elapsed)
    }

    public func play() async {
        guard let device = activeDevice else { return }
        if await sendSOAP(action: "Play", bodyInner: "<InstanceID>0</InstanceID><Speed>1</Speed>", to: device) {
            isPlayingRemote = true
            lastPositionUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    public func pause() async {
        guard let device = activeDevice else { return }
        let pos = currentPosition
        if await sendSOAP(action: "Pause", bodyInner: "<InstanceID>0</InstanceID>", to: device) {
            lastPositionAnchor = pos
            estimatedPosition = pos
            isPlayingRemote = false
        }
    }

    public func seek(to seconds: Double) async {
        guard let device = activeDevice else { return }
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let target = DLNAProtocolCodec.formatSOAPTime(clamped)
        if await sendSOAP(
            action: "Seek",
            bodyInner: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(target)</Target>",
            to: device
        ) {
            lastPositionAnchor = clamped
            lastPositionUptime = ProcessInfo.processInfo.systemUptime
            estimatedPosition = clamped
        }
    }

    /// 优先通过 UPnP `GetPositionInfo` 查询电视实时进度，不可用时回退到本地估算进度后执行相对跳转。
    public func seekBy(delta seconds: Double) async {
        guard let device = activeDevice, seconds.isFinite else { return }
        let liveBase = await queryPositionSeconds(on: device) ?? currentPosition
        await seek(to: max(0, liveBase + seconds))
    }

    private func queryPositionSeconds(on device: DLNADevice) async -> Double? {
        guard let xml = await sendSOAPResponse(
            action: "GetPositionInfo",
            bodyInner: "<InstanceID>0</InstanceID>",
            to: device
        ) else { return nil }
        guard let startRange = xml.range(of: "<RelTime>"),
              let endRange = xml.range(of: "</RelTime>", range: startRange.upperBound..<xml.endIndex) else {
            return nil
        }
        let raw = String(xml[startRange.upperBound..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let comps = raw.split(separator: ":").compactMap { Double($0) }
        guard comps.count == 3 else { return nil }
        let total = comps[0] * 3600 + comps[1] * 60 + comps[2]
        guard total.isFinite, total >= 0 else { return nil }
        lastPositionAnchor = total
        lastPositionUptime = ProcessInfo.processInfo.systemUptime
        estimatedPosition = total
        return total
    }

    public func stopCasting() async {
        if let device = activeDevice {
            _ = await sendSOAP(action: "Stop", bodyInner: "<InstanceID>0</InstanceID>", to: device)
        }
        activeDevice = nil
        isPlayingRemote = false
        lastPositionAnchor = 0
        estimatedPosition = 0
        localServer?.stop()
        localServer = nil
        statusMessage = nil
    }

    private func fetchDeviceDescription(from locationURL: URL) async -> DLNADevice? {
        guard let (data, response) = try? await session.data(from: locationURL),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        return DLNAProtocolCodec.parseDeviceDescription(xml: xml, locationURL: locationURL)
    }

    private func sendSOAP(action: String, bodyInner: String, to device: DLNADevice) async -> Bool {
        await sendSOAPResponse(action: action, bodyInner: bodyInner, to: device) != nil
    }

    private func sendSOAPResponse(action: String, bodyInner: String, to device: DLNADevice) async -> String? {
        var req = URLRequest(url: device.avTransportControlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(DLNAProtocolCodec.soapEnvelope(action: action, bodyInner: bodyInner).utf8)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private nonisolated static func sendSSDPSearchAndCollectLocations(durationSeconds: Double) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = DLNAProtocolCodec.ssdpPort.bigEndian
        inet_pton(AF_INET, DLNAProtocolCodec.ssdpMulticastHost, &dst.sin_addr)

        let payload = Array(DLNAProtocolCodec.mSearchPayload.utf8)
        for _ in 0..<2 {
            payload.withUnsafeBytes { raw in
                withUnsafePointer(to: &dst) { dstPtr in
                    dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        var seen = Set<String>()
        var urls: [URL] = []
        let deadline = Date().addingTimeInterval(durationSeconds)
        var buffer = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            let received = recv(fd, &buffer, buffer.count, 0)
            if received > 0 {
                if let text = String(bytes: buffer[0..<received], encoding: .utf8),
                   let url = DLNAProtocolCodec.extractLocationURL(from: text),
                   seen.insert(url.absoluteString).inserted {
                    urls.append(url)
                }
            }
        }
        return urls
    }
}
