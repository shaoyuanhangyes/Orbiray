import Foundation
import Combine

/// Bonjour advertises a server, not permission to index any of its volumes.
public struct AdvertisedShare: Identifiable, Hashable, Sendable {
    public let name: String
    public let host: String
    public let port: Int
    public let kind: VFSProtocolKind
    public let secure: Bool
    public let path: String

    public var id: String { "\(kind.rawValue)|\(host)|\(port)|\(path)|\(secure)" }
    public static let types: [String: VFSProtocolKind] = [
        "_smb._tcp.": .smb, "_webdav._tcp.": .webdav, "_webdavs._tcp.": .webdav,
        "_emby._tcp.": .emby, "_jellyfin._tcp.": .jellyfin, "_plexmediasvr._tcp.": .plex
    ]

    public init?(name: String, host: String, port: Int, type: String, path: String = "") {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard let kind = Self.types[type], host.hasSuffix(".local"),
              !host.contains(where: { "/@?#:\\".contains($0) || $0.isWhitespace }),
              (1...65535).contains(port) else { return nil }
        self.host = host
        self.name = name
        self.kind = kind
        self.port = port
        self.secure = type == "_webdavs._tcp." || ([.jellyfin, .emby].contains(kind) && port == 8920)
        self.path = kind == .webdav ? (try? VFSPathNormalizer.normalize(path)) ?? "" : ""
    }

    public func source(username: String, share: String = "", directory: String = "") -> NetworkMediaSourceConfig {
        let root = [path, directory].filter { !$0.isEmpty }.joined(separator: "/")
        let label = directory.isEmpty ? (share.isEmpty ? name : share) : (directory as NSString).lastPathComponent
        return NetworkMediaSourceConfig(name: label, protocolKind: kind, host: host, port: port, useHTTPS: secure,
                                        shareName: share, rootPath: root, username: username)
    }
}

@MainActor
public final class ShareDiscovery: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    @Published public private(set) var available = [AdvertisedShare]()
    @Published public private(set) var denied = false
    private var browsers = [NetServiceBrowser]()
    private var pending = [String: NetService]()
    private var resolved = [String: AdvertisedShare]()

    public func start() {
        stop()
        denied = false
        for type in AdvertisedShare.types.keys {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browsers.append(browser)
            browser.searchForServices(ofType: type, inDomain: "local.")
        }
    }

    public func stop() {
        for browser in browsers { browser.delegate = nil; browser.stop() }
        for service in pending.values { service.delegate = nil; service.stop() }
        browsers.removeAll()
        pending.removeAll()
        resolved.removeAll()
        available.removeAll()
    }

    private func key(_ service: NetService) -> String { service.type + service.name }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browsers.contains(browser), pending[key(service)] == nil else { return }
        pending[key(service)] = service
        service.delegate = self
        service.resolve(withTimeout: 6)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        if errorDict.values.contains(where: { $0.intValue == -72008 || $0.intValue == -65570 }) { denied = true }
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        pending.removeValue(forKey: key(service))?.stop()
        resolved[key(service)] = nil
        publish()
    }

    public func netServiceDidResolveAddress(_ sender: NetService) {
        guard pending[key(sender)] === sender, let host = sender.hostName else { return }
        let path = sender.txtRecordData().flatMap { NetService.dictionary(fromTXTRecord: $0)["path"] }
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        resolved[key(sender)] = AdvertisedShare(name: sender.name, host: host, port: sender.port, type: sender.type, path: path)
        publish()
    }

    private func publish() {
        var seen = Set<String>()
        available = resolved.values.sorted { $0.id < $1.id }.filter { seen.insert($0.id).inserted }
    }
}
