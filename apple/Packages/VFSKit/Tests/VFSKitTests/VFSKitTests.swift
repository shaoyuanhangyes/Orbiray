import Foundation
import XCTest
@testable import VFSKit

private actor MockLibSMB2Client: LibSMB2ClientProtocol {
    var attempts = 0
    var firstError: String?
    func failFirst(_ message: String) { firstError = message }
    var connectedEndpoint: SMBEndpoint?
    var files: [String: Data]
    var cancelCount: Int = 0
    var closedHandles: [SMBRemoteFileHandleID] = []
    private var nextHandleId: UInt64 = 1
    private var openFiles: [SMBRemoteFileHandleID: Data] = [:]

    init(files: [String: Data]) {
        self.files = files
    }

    func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws {
        attempts += 1
        if attempts == 1, let firstError { throw VFSError.connectionFailed(firstError) }
        connectedEndpoint = endpoint
    }

    func listDirectory(smbPath: String) async throws -> [VFSEntry] {
        files.keys.sorted().map { path in
            let name = URL(fileURLWithPath: path).lastPathComponent
            return VFSEntry(
                name: name,
                relativePath: path,
                isDirectory: false,
                size: UInt64(files[path]?.count ?? 0),
                contentType: VFSMimeType.forFilename(name)
            )
        }
    }

    func stat(smbPath: String) async throws -> VFSEntry {
        guard let data = files[smbPath] else {
            throw VFSError.notFound(smbPath)
        }
        let name = URL(fileURLWithPath: smbPath).lastPathComponent
        return VFSEntry(
            name: name,
            relativePath: smbPath,
            isDirectory: false,
            size: UInt64(data.count),
            contentType: VFSMimeType.forFilename(name)
        )
    }

    func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64) {
        guard let data = files[smbPath] else { throw VFSError.notFound(smbPath) }
        let id = SMBRemoteFileHandleID(nextHandleId)
        nextHandleId += 1
        openFiles[id] = data
        return (id, UInt64(data.count))
    }

    func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data {
        guard let data = openFiles[handle] else { throw VFSError.closed }
        let start = Int(offset)
        guard start < data.count else { return Data() }
        let end = min(start + length, data.count)
        return data.subdata(in: start..<end)
    }

    func cancelInFlight(handle: SMBRemoteFileHandleID) async {
        cancelCount += 1
    }

    func close(handle: SMBRemoteFileHandleID) async {
        openFiles.removeValue(forKey: handle)
        closedHandles.append(handle)
    }

    func disconnect() async {
        connectedEndpoint = nil
    }
}

final class VFSKitTests: XCTestCase {
    func testFirstSMBListingRetriesOnlyTransientRouteErrors() async throws {
        for reason in ["No route to host(65)", "NT_STATUS_LOGON_FAILURE", "NT_STATUS_BAD_NETWORK_NAME"] {
            let client = MockLibSMB2Client(files: ["demo.mkv": Data([0])])
            await client.failFirst(reason)
            let vfs = SMBVFS(endpoint: SMBEndpoint(host: "test", share: "media"), client: client)
            let transient = reason.contains("(65)")
            do {
                let entries = try await vfs.listDirectory()
                XCTAssertTrue(transient)
                XCTAssertEqual(entries.count, 1)
            } catch VFSError.connectionFailed(let message) {
                XCTAssertFalse(transient)
                XCTAssertEqual(message, reason)
            }
            let attempts = await client.attempts
            XCTAssertEqual(attempts, transient ? 2 : 1)
        }
    }

    func testLocalVFSListReadAndTraversalProtection() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-vfs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
        let movieURL = tempDir.appendingPathComponent("demo.mkv")
        try payload.write(to: movieURL)

        let vfs = LocalVFS(rootURL: tempDir)
        let entries = try await vfs.listDirectory(at: "")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.name, "demo.mkv")
        XCTAssertTrue(entries.first?.isPlayableVideo == true)

        // Path traversal must fail
        do {
            _ = try await vfs.stat(at: "../etc/passwd")
            XCTFail("Expected traversal error")
        } catch let err as VFSError {
            if case .invalidPath = err {
                // expected
            } else {
                XCTFail("Unexpected VFSError: \(err)")
            }
        }

        let handle = try await vfs.openFile(at: "demo.mkv")
        XCTAssertEqual(handle.length, UInt64(payload.count))
        let slice = try await handle.read(at: 10, length: 5)
        XCTAssertEqual(String(data: slice, encoding: .utf8), "ABCDE")

        await handle.close()
        do {
            _ = try await handle.read(at: 0, length: 4)
            XCTFail("Expected closed handle error")
        } catch let err as VFSError {
            XCTAssertEqual(err, .closed)
        }
    }

    func testSMBVFSWithMockLibSMB2AndLoopbackProxy() async throws {
        let content = Data((0..<(512 * 1024)).map { UInt8($0 % 251) })
        let mockClient = MockLibSMB2Client(files: ["Movies/4k-sample.mkv": content])
        let smbVFS = SMBVFS(
            endpoint: SMBEndpoint(host: "nas.local", port: 445, share: "media", rootPath: "Movies"),
            credentials: SMBCredentials(username: "guest", password: "secret"),
            client: mockClient
        )

        let handle = try await smbVFS.openFile(at: "4k-sample.mkv")
        let proxy = LocalHTTPStreamProxy(chunkSize: 64 * 1024, maxCacheBytesPerResource: 256 * 1024)
        let registration = try await proxy.register(handle: handle, filename: "4k-sample.mkv")

        defer {
            Task { await proxy.stop() }
        }

        let session = URLSession(configuration: .ephemeral)

        // 1. HEAD request
        var headReq = URLRequest(url: registration.url)
        headReq.httpMethod = "HEAD"
        let (_, headResp) = try await session.data(for: headReq)
        let headHTTP = try XCTUnwrap(headResp as? HTTPURLResponse)
        XCTAssertEqual(headHTTP.statusCode, 200)
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Content-Length"), "\(content.count)")

        // 2. 206 Partial Content
        var rangeReq = URLRequest(url: registration.url)
        rangeReq.setValue("bytes=1000-2023", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await session.data(for: rangeReq)
        let rangeHTTP = try XCTUnwrap(rangeResp as? HTTPURLResponse)
        XCTAssertEqual(rangeHTTP.statusCode, 206)
        XCTAssertEqual(rangeHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 1000-2023/\(content.count)")
        XCTAssertEqual(rangeData, content.subdata(in: 1000..<2024))

        // 3. 416 Range Not Satisfiable
        var invalidRangeReq = URLRequest(url: registration.url)
        invalidRangeReq.setValue("bytes=99999999-", forHTTPHeaderField: "Range")
        let (_, invalidResp) = try await session.data(for: invalidRangeReq)
        let invalidHTTP = try XCTUnwrap(invalidResp as? HTTPURLResponse)
        XCTAssertEqual(invalidHTTP.statusCode, 416)

        // 4. 403 Forbidden for wrong token
        let wrongURL = URL(string: "http://127.0.0.1:\(registration.url.port!)/stream/wrong-token/4k-sample.mkv")!
        let (_, forbiddenResp) = try await session.data(from: wrongURL)
        let forbiddenHTTP = try XCTUnwrap(forbiddenResp as? HTTPURLResponse)
        XCTAssertEqual(forbiddenHTTP.statusCode, 403)

        // 5. Unregister revokes access and closes underlying SMB handle
        await proxy.unregister(token: registration.token)
        let (_, revokedResp) = try await session.data(from: registration.url)
        let revokedHTTP = try XCTUnwrap(revokedResp as? HTTPURLResponse)
        XCTAssertEqual(revokedHTTP.statusCode, 403)

        let cancelCount = await mockClient.cancelCount
        XCTAssertGreaterThan(cancelCount, 0)
        let closedHandles = await mockClient.closedHandles
        XCTAssertEqual(closedHandles.count, 1)
    }

    func testVFSScannerRecursivePairingAndBatchLimits() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-vfs-scan-\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent("ShowA", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("mkv".utf8).write(to: sub.appendingPathComponent("ShowA.S01E01.mkv"))
        try Data("<episodedetails><title>E1</title></episodedetails>".utf8).write(to: sub.appendingPathComponent("ShowA.S01E01.nfo"))
        try Data("jpg".utf8).write(to: sub.appendingPathComponent("poster.jpg"))

        let results = try await VFSScanner().scan(fileSystem: LocalVFS(rootURL: root))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].relativePath, "ShowA/ShowA.S01E01.mkv")
        XCTAssertEqual(results[0].posterPath, "ShowA/poster.jpg")
        XCTAssertEqual(results[0].nfoXML?.contains("<title>E1</title>"), true)

        let items = (0..<205).map { ScannedVFSFile(relativePath: "ShowA/S01E\($0).mkv") }
        let batches = VFSScanner.makeBatches(from: items)
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(batches[0].count, 200)
        XCTAssertEqual(batches[1].count, 5)
    }

    func testSourceDirectoryBindingStoreAccountIsolationAndRebind() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-bindings-\(UUID().uuidString)", isDirectory: true)
        let dirA = base.appendingPathComponent("MoviesA", isDirectory: true)
        let dirB = base.appendingPathComponent("MoviesB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let storeURL = base.appendingPathComponent("bindings.json")
        let store = SourceDirectoryBindingStore(storageURL: storeURL)
        _ = try await store.bind(url: dirA, userId: "user_1", sourceId: "src_1")

        // Different user must not inherit user_1's binding
        let user2Res = await store.resolve(userId: "user_2", sourceId: "src_1")
        XCTAssertEqual(user2Res, .unbound)

        // Reload from disk and verify resolved
        let reloaded = SourceDirectoryBindingStore(storageURL: storeURL)
        let user1Res = await reloaded.resolve(userId: "user_1", sourceId: "src_1")
        if case .resolved(let resolvedURL, _) = user1Res {
            XCTAssertEqual(resolvedURL.standardizedFileURL.path, dirA.standardizedFileURL.path)
        } else {
            XCTFail("Expected resolved URL, got \(user1Res)")
        }

        // Rebind to dirB, then remove dirB to verify missingOnDisk detection
        _ = try await reloaded.bind(url: dirB, userId: "user_1", sourceId: "src_1")
        try FileManager.default.removeItem(at: dirB)
        let afterDelete = await reloaded.resolve(userId: "user_1", sourceId: "src_1")
        if case .missingOnDisk = afterDelete {
            // expected
        } else {
            XCTFail("Expected missingOnDisk, got \(afterDelete)")
        }
    }

    func testSMBFileHandleCancelEpochAndTaskCancellationWithoutPoisoningNextRead() async throws {
        actor DelayedReadSMB2Client: LibSMB2ClientProtocol {
            let payload: Data
            private var nextId: UInt64 = 1
            private var handles: Set<SMBRemoteFileHandleID> = []
            private var suspendedReadContinuation: CheckedContinuation<Void, Never>?
            private var readStartedContinuation: CheckedContinuation<Void, Never>?
            private var delayNextRead = false

            init(payload: Data) {
                self.payload = payload
            }

            func armDelayForNextRead() {
                delayNextRead = true
            }

            func waitUntilReadStarted() async {
                if suspendedReadContinuation != nil { return }
                await withCheckedContinuation { cont in
                    readStartedContinuation = cont
                }
            }

            func releaseDelayedRead() {
                suspendedReadContinuation?.resume()
                suspendedReadContinuation = nil
            }

            func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws {}
            func listDirectory(smbPath: String) async throws -> [VFSEntry] { [] }
            func stat(smbPath: String) async throws -> VFSEntry {
                VFSEntry(name: "demo.mkv", relativePath: smbPath, isDirectory: false, size: UInt64(payload.count), contentType: "video/x-matroska")
            }

            func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64) {
                let id = SMBRemoteFileHandleID(nextId)
                nextId += 1
                handles.insert(id)
                return (id, UInt64(payload.count))
            }

            func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data {
                guard handles.contains(handle) else { throw VFSError.closed }
                if Task.isCancelled { throw VFSError.cancelled }
                if delayNextRead {
                    delayNextRead = false
                    await withCheckedContinuation { cont in
                        suspendedReadContinuation = cont
                        readStartedContinuation?.resume()
                        readStartedContinuation = nil
                    }
                }
                let start = Int(offset)
                guard start < payload.count else { return Data() }
                let end = min(start + length, payload.count)
                return payload.subdata(in: start..<end)
            }

            func cancelInFlight(handle: SMBRemoteFileHandleID) async {}
            func close(handle: SMBRemoteFileHandleID) async { handles.remove(handle) }
            func disconnect() async {}
        }

        let payload = Data("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8)
        let client = DelayedReadSMB2Client(payload: payload)
        let smbVFS = SMBVFS(
            endpoint: SMBEndpoint(host: "127.0.0.1", port: 445, share: "media"),
            client: client
        )
        let handle = try await smbVFS.openFile(at: "demo.mkv")

        // 1. Cancel BEFORE read (exact LocalHTTPStreamProxy.beginNewRequest sequence) must NOT cancel the next read
        await handle.cancel()
        let firstChunk = try await handle.read(at: 0, length: 6)
        XCTAssertEqual(String(data: firstChunk, encoding: .utf8), "ABCDEF")

        // 2. Cancel DURING an in-flight read discards the stale read via cancelEpoch without poisoning the next read
        await client.armDelayForNextRead()
        let staleReadTask = Task {
            try await handle.read(at: 6, length: 4)
        }
        await client.waitUntilReadStarted()
        await handle.cancel()
        await client.releaseDelayedRead()

        do {
            _ = try await staleReadTask.value
            XCTFail("Expected stale in-flight read to throw VFSError.cancelled")
        } catch let err as VFSError {
            XCTAssertEqual(err, .cancelled)
        }

        let postCancelChunk = try await handle.read(at: 10, length: 6)
        XCTAssertEqual(String(data: postCancelChunk, encoding: .utf8), "KLMNOP")

        // 3. Cancelled Task fails immediately, and subsequent fresh Task still succeeds
        let preCancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await handle.read(at: 0, length: 4)
        }
        do {
            _ = try await preCancelledTask.value
            XCTFail("Expected cancelled Task read to throw VFSError.cancelled")
        } catch let err as VFSError {
            XCTAssertEqual(err, .cancelled)
        }

        let freshChunk = try await handle.read(at: 26, length: 10)
        XCTAssertEqual(String(data: freshChunk, encoding: .utf8), "0123456789")
        await handle.close()
    }

    func testSMBVFSNonEmptyRootPathStripsPrefixForListStatAndRecursiveScan() async throws {
        actor ShareTreeMockSMB2Client: LibSMB2ClientProtocol {
            let files: [String: Data]
            private var nextId: UInt64 = 1
            private var openFiles: [SMBRemoteFileHandleID: Data] = [:]

            init(files: [String: Data]) {
                self.files = files
            }

            func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws {}

            func listDirectory(smbPath: String) async throws -> [VFSEntry] {
                let normalized = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let prefix = normalized.isEmpty ? "" : normalized + "/"
                var seenDirs: Set<String> = []
                var entries: [VFSEntry] = []

                for (fullPath, data) in files {
                    guard prefix.isEmpty || fullPath.hasPrefix(prefix) else { continue }
                    let remainder = String(fullPath.dropFirst(prefix.count))
                    guard !remainder.isEmpty else { continue }
                    let parts = remainder.split(separator: "/", maxSplits: 1).map(String.init)
                    if parts.count == 2 {
                        let dirName = parts[0]
                        if seenDirs.insert(dirName).inserted {
                            let shareRel = normalized.isEmpty ? dirName : "\(normalized)/\(dirName)"
                            entries.append(
                                VFSEntry(
                                    name: dirName,
                                    relativePath: shareRel,
                                    isDirectory: true,
                                    size: 0,
                                    contentType: "inode/directory"
                                )
                            )
                        }
                    } else {
                        let fileName = parts[0]
                        let shareRel = normalized.isEmpty ? fileName : "\(normalized)/\(fileName)"
                        entries.append(
                            VFSEntry(
                                name: fileName,
                                relativePath: shareRel,
                                isDirectory: false,
                                size: UInt64(data.count),
                                contentType: VFSMimeType.forFilename(fileName)
                            )
                        )
                    }
                }
                return entries.sorted { $0.name < $1.name }
            }

            func stat(smbPath: String) async throws -> VFSEntry {
                let normalized = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard let data = files[normalized] else {
                    throw VFSError.notFound(normalized)
                }
                let name = URL(fileURLWithPath: normalized).lastPathComponent
                return VFSEntry(
                    name: name,
                    relativePath: normalized,
                    isDirectory: false,
                    size: UInt64(data.count),
                    contentType: VFSMimeType.forFilename(name)
                )
            }

            func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64) {
                let normalized = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard let data = files[normalized] else { throw VFSError.notFound(normalized) }
                let id = SMBRemoteFileHandleID(nextId)
                nextId += 1
                openFiles[id] = data
                return (id, UInt64(data.count))
            }

            func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data {
                guard let data = openFiles[handle] else { throw VFSError.closed }
                let start = Int(offset)
                guard start < data.count else { return Data() }
                return data.subdata(in: start..<min(start + length, data.count))
            }

            func cancelInFlight(handle: SMBRemoteFileHandleID) async {}
            func close(handle: SMBRemoteFileHandleID) async { openFiles.removeValue(forKey: handle) }
            func disconnect() async {}
        }

        let videoBytes = Data("synthetic-smb-mkv-bytes".utf8)
        let nfoBytes = Data("<episodedetails><title>Pilot</title></episodedetails>".utf8)
        let client = ShareTreeMockSMB2Client(files: [
            "Movies/Series/Season1/Show.S01E01.mkv": videoBytes,
            "Movies/Series/Season1/Show.S01E01.nfo": nfoBytes,
            "Movies/Series/Season1/poster.jpg": Data("jpg".utf8)
        ])
        let smbVFS = SMBVFS(
            endpoint: SMBEndpoint(host: "127.0.0.1", port: 445, share: "media", rootPath: "/Movies/Series/"),
            client: client
        )

        let rootEntries = try await smbVFS.listDirectory(at: "")
        XCTAssertEqual(rootEntries.map(\.relativePath), ["Season1"])
        XCTAssertEqual(rootEntries.first?.isDirectory, true)

        let seasonEntries = try await smbVFS.listDirectory(at: rootEntries[0].relativePath)
        XCTAssertEqual(
            seasonEntries.map(\.relativePath),
            ["Season1/Show.S01E01.mkv", "Season1/Show.S01E01.nfo", "Season1/poster.jpg"]
        )

        let st = try await smbVFS.stat(at: "Season1/Show.S01E01.mkv")
        XCTAssertEqual(st.relativePath, "Season1/Show.S01E01.mkv")

        let fh = try await smbVFS.openFile(at: st.relativePath)
        let readBack = try await fh.read(at: 0, length: videoBytes.count)
        XCTAssertEqual(readBack, videoBytes)
        await fh.close()

        let scanned = try await VFSScanner().scan(fileSystem: smbVFS)
        XCTAssertEqual(scanned.count, 1)
        XCTAssertEqual(scanned[0].relativePath, "Season1/Show.S01E01.mkv")
        XCTAssertEqual(scanned[0].posterPath, "Season1/poster.jpg")
        XCTAssertEqual(scanned[0].nfoXML?.contains("<title>Pilot</title>"), true)
    }

    func testNetworkSourceStoreAndCredentialIsolationCRUD() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-netsrc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configFile = dir.appendingPathComponent("network-sources.json")
        let secretFile = dir.appendingPathComponent("network-source-secrets.json")
        let store = LocalNetworkSourceStore(storageURL: configFile)
        let creds = FileNetworkSourceCredentialStore(fileURL: secretFile)

        var smb = NetworkMediaSourceConfig(
            id: "src-smb-1",
            name: "LivingRoom NAS",
            protocolKind: .smb,
            host: "192.168.1.50",
            port: 445,
            shareName: "media",
            rootPath: "Movies",
            username: "viewer"
        )
        try await store.upsert(smb)
        try creds.saveSecret(NetworkSourceSecret(password: "top-secret-pw"), for: smb.id)

        // Verify metadata JSON never contains secret password
        let rawConfigText = try String(contentsOf: configFile, encoding: .utf8)
        XCTAssertFalse(rawConfigText.contains("top-secret-pw"))
        XCTAssertEqual(try creds.loadSecret(for: smb.id)?.password, "top-secret-pw")

        // Edit & reload
        smb.name = "LivingRoom NAS 4K"
        try await store.upsert(smb)
        let reloaded = LocalNetworkSourceStore(storageURL: configFile)
        let all = await reloaded.all()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].name, "LivingRoom NAS 4K")
        XCTAssertEqual(try all[0].resolvedSMBEndpoint().share, "media")
        XCTAssertEqual(try all[0].resolvedSMBEndpoint().rootPath, "Movies")

        // Delete removes both config and secret
        try creds.deleteSecret(for: smb.id)
        try await reloaded.delete(id: smb.id)
        let remaining = await reloaded.all()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertNil(try creds.loadSecret(for: smb.id))
    }

    func testWebDAVHTTPJellyfinEmbyAndPlexAdapters() async throws {
        final class StubNetworkURLProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let h = Self.handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                do {
                    let (resp, data) = try h(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubNetworkURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { StubNetworkURLProtocol.handler = nil }

        // 1. WebDAV PROPFIND + Basic Auth + Range read + direct playback
        StubNetworkURLProtocol.handler = { req in
            let url = req.url!
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            XCTAssertTrue(auth.hasPrefix("Basic "))
            if req.httpMethod == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>/dav/movies/</D:href>
                    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>https://dav.example.local/dav/movies/%E4%B8%AD%20%2520%20%23%2B%26%20/</D:href>
                  </D:response>
                  <D:response>
                    <D:href>/dav/movies/SciFi/</D:href>
                    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>/dav/movies/Demo%204K.mkv</D:href>
                    <D:propstat><D:prop><D:getcontentlength>1024</D:getcontentlength><D:resourcetype/></D:prop></D:propstat>
                  </D:response>
                </D:multistatus>
                """
                let resp = HTTPURLResponse(url: url, statusCode: 207, httpVersion: nil, headerFields: nil)!
                return (resp, Data(xml.utf8))
            }
            if req.httpMethod == "HEAD" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "10", "Content-Type": "video/x-matroska"])!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-3/10"])!
            return (resp, Data("MKV!".utf8))
        }

        let webdav = WebDAVVFS(
            baseURL: URL(string: "https://dav.example.local")!,
            rootPath: "/dav/movies",
            username: "alice",
            password: "pw",
            session: session
        )
        let davEntries = try await webdav.listDirectory(at: "")
        XCTAssertEqual(Set(davEntries.map(\.name)), ["SciFi", "Demo 4K.mkv", "中 %20 #+& "])
        let special = try XCTUnwrap(davEntries.first { $0.name.hasPrefix("中") })
        let roundTrip = try await webdav.resolveURL(for: special.relativePath, isDirectory: true)
        XCTAssertEqual(roundTrip.path, "/dav/movies/中 %20 #+& ")
        XCTAssertTrue(davEntries[0].isDirectory)
        XCTAssertTrue(davEntries.last?.isPlayableVideo == true)
        let davHandle = try await webdav.openFile(at: "Demo 4K.mkv")
        let davChunk = try await davHandle.read(at: 0, length: 4)
        XCTAssertEqual(String(data: davChunk, encoding: .utf8), "MKV!")
        await davHandle.close()

        // 2. HTTP directory listing + HLS (.m3u8) direct stream
        StubNetworkURLProtocol.handler = { req in
            let url = req.url!
            let html = #"<a href="../">../</a><a href="Season1/">Season1/</a><a href="live.m3u8">live.m3u8</a>"#
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
            return (resp, Data(html.utf8))
        }
        let httpVFS = HTTPMediaVFS(baseURL: URL(string: "http://media.example.local:8080")!, rootPath: "/streams", session: session)
        let httpEntries = try await httpVFS.listDirectory(at: "")
        XCTAssertEqual(httpEntries.map(\.name), ["Season1", "live.m3u8"])
        XCTAssertTrue(httpEntries[1].isPlayableVideo)
        if case .directURL(let hlsURL, _, _, let ext, _) = try await httpVFS.directPlaybackTarget(for: httpEntries[1]) {
            XCTAssertEqual(hlsURL.absoluteString, "http://media.example.local:8080/streams/live.m3u8")
            XCTAssertEqual(ext, "m3u8")
        } else {
            XCTFail("Expected directURL for HLS")
        }

        // 3. Jellyfin: requires Authorization: MediaBrowser ... on login & keeps token out of playback URL
        StubNetworkURLProtocol.handler = { req in
            let url = req.url!
            let authHeader = req.value(forHTTPHeaderField: "Authorization") ?? ""
            XCTAssertTrue(authHeader.hasPrefix("MediaBrowser "), "Jellyfin must send Authorization: MediaBrowser ...")
            if url.path.hasSuffix("/Users/AuthenticateByName") {
                let json = #"{"AccessToken":"jf-secret-tok","User":{"Id":"u-1"}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path.hasSuffix("/Users/u-1/Views") {
                let json = #"{"Items":[{"Id":"lib-1","Name":"Movies","IsFolder":true,"Type":"CollectionFolder"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            let json = #"{"Items":[{"Id":"vid-9","Name":"Inception","IsFolder":false,"Container":"mkv","MediaSources":[{"Container":"mkv","Size":4096}]}]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let jellyfin = EmbyJellyfinVFS(
            kind: .jellyfin,
            baseURL: URL(string: "http://jf.example.local:8096")!,
            username: "demo",
            password: "pw",
            session: session
        )
        let jfViews = try await jellyfin.listDirectory(at: "")
        XCTAssertEqual(jfViews.first?.relativePath, "folder:lib-1")
        let jfItems = try await jellyfin.listDirectory(at: "folder:lib-1")
        XCTAssertEqual(jfItems.first?.name, "Inception")
        XCTAssertTrue(jfItems.first?.isPlayableVideo == true)
        if case .directURL(let streamURL, let headers, _, let ext, _) = try await jellyfin.directPlaybackTarget(for: jfItems[0]) {
            XCTAssertFalse(streamURL.absoluteString.contains("jf-secret-tok"), "Token must never appear in stream URL")
            XCTAssertEqual(headers["X-Emby-Token"], "jf-secret-tok")
            XCTAssertTrue(headers["Authorization"]?.contains("MediaBrowser") == true)
            XCTAssertEqual(ext, "mkv")
        } else {
            XCTFail("Expected directURL for Jellyfin item")
        }

        // 4. Plex: X-Plex-Token in headers only, token-free playback URL
        StubNetworkURLProtocol.handler = { req in
            let url = req.url!
            XCTAssertEqual(req.value(forHTTPHeaderField: "X-Plex-Token"), "plex-secret-tok")
            if url.path.hasSuffix("/library/sections") {
                let json = #"{"MediaContainer":{"Directory":[{"key":"1","title":"Films"}]}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"101","title":"Interstellar","type":"movie","Media":[{"container":"mkv","Part":[{"key":"/library/parts/55/file.mkv","size":8192,"container":"mkv"}]}]}]}}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let plex = PlexVFS(baseURL: URL(string: "http://plex.example.local:32400")!, token: "plex-secret-tok", session: session)
        let sections = try await plex.listDirectory(at: "")
        XCTAssertEqual(sections.first?.relativePath, "section:1")
        let movies = try await plex.listDirectory(at: "section:1")
        XCTAssertEqual(movies.first?.name, "Interstellar")
        if case .directURL(let streamURL, let headers, _, let ext, _) = try await plex.directPlaybackTarget(for: movies[0]) {
            XCTAssertFalse(streamURL.absoluteString.contains("plex-secret-tok"), "Plex token must never appear in stream URL")
            XCTAssertEqual(headers["X-Plex-Token"], "plex-secret-tok")
            XCTAssertEqual(ext, "mkv")
        } else {
            XCTFail("Expected directURL for Plex item")
        }
    }

    func testNetworkSourceSessionScanPosterFetchAndLibraryPlaybackTarget() async throws {
        final class ScanStubURLProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let h = Self.handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                do {
                    let (resp, data) = try h(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ScanStubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { ScanStubURLProtocol.handler = nil }

        let nfoBody = Data("<movie><title>Dune</title><year>2021</year></movie>".utf8)
        let posterBody = Data("FAKEJPEGDATA".utf8)

        ScanStubURLProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "PROPFIND" {
                let normalizedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let xml: String
                if normalizedPath == "dav/Dune" {
                    xml = """
                    <?xml version="1.0" encoding="utf-8"?>
                    <D:multistatus xmlns:D="DAV:">
                      <D:response><D:href>/dav/Dune/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
                      <D:response><D:href>/dav/Dune/Dune.2021.mkv</D:href><D:propstat><D:prop><D:getcontentlength>2048</D:getcontentlength><D:resourcetype/></D:prop></D:propstat></D:response>
                      <D:response><D:href>/dav/Dune/Dune.2021.nfo</D:href><D:propstat><D:prop><D:getcontentlength>\(nfoBody.count)</D:getcontentlength><D:resourcetype/></D:prop></D:propstat></D:response>
                      <D:response><D:href>/dav/Dune/poster.jpg</D:href><D:propstat><D:prop><D:getcontentlength>\(posterBody.count)</D:getcontentlength><D:resourcetype/></D:prop></D:propstat></D:response>
                    </D:multistatus>
                    """
                } else {
                    xml = """
                    <?xml version="1.0" encoding="utf-8"?>
                    <D:multistatus xmlns:D="DAV:">
                      <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
                      <D:response><D:href>/dav/Dune/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
                    </D:multistatus>
                    """
                }
                return (HTTPURLResponse(url: url, statusCode: 207, httpVersion: nil, headerFields: nil)!, Data(xml.utf8))
            }
            if url.path.hasSuffix(".mkv") {
                XCTAssertEqual(url.absoluteString, "https://dav.example.local/dav/Dune/Dune.2021.mkv")
                XCTAssertTrue(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
                if req.httpMethod == "HEAD" {
                    XCTFail("preparePlaybackTarget should probe with bytes=0-0 directly without redundant HEAD")
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "1024"])!, Data())
                }
                if req.value(forHTTPHeaderField: "Range") == "bytes=0-0" {
                    return (HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-0/1024"])!, Data([0]))
                }
                XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=10-13")
                return (HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 10-13/1024"])!, Data([1,2,3,4]))
            }
            if url.path.hasSuffix(".nfo") {
                if req.httpMethod == "HEAD" {
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(nfoBody.count)"])!, Data())
                }
                return (HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: nil,
                    headerFields: ["Content-Range": "bytes 0-\(nfoBody.count - 1)/\(nfoBody.count)"]
                )!, nfoBody)
            }
            if url.path.hasSuffix("poster.jpg") {
                if req.httpMethod == "HEAD" {
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(posterBody.count)"])!, Data())
                }
                return (HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: nil,
                    headerFields: ["Content-Range": "bytes 0-\(posterBody.count - 1)/\(posterBody.count)"]
                )!, posterBody)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = NetworkMediaSourceConfig(
            id: "src-dav-1",
            name: "NAS WebDAV",
            protocolKind: .webdav,
            host: "https://dav.example.local",
            rootPath: "/dav",
            username: "viewer",
            isSyncedWithBackend: true
        )
        let netSession = NetworkSourceSession(
            config: config,
            secret: NetworkSourceSecret(password: "pw"),
            urlSession: session
        )

        let scanned = try await netSession.scan(maxDepth: 4)
        XCTAssertEqual(scanned.count, 1)
        XCTAssertEqual(scanned[0].relativePath, "Dune/Dune.2021.mkv")
        XCTAssertEqual(scanned[0].posterPath, "Dune/poster.jpg")
        XCTAssertEqual(scanned[0].nfoXML?.contains("<title>Dune</title>"), true)

        let fetchedPoster = await netSession.fetchFileData(relativePath: "Dune/poster.jpg")
        XCTAssertEqual(fetchedPoster, posterBody)

        let target = try await netSession.preparePlaybackTarget(relativePath: "Dune/Dune.2021.mkv", title: "Dune")
        if case .proxiedFile(let handle, let filename, let title, let ext, let release) = target {
            XCTAssertEqual(filename, "Dune.2021.mkv")
            XCTAssertEqual(title, "Dune")
            XCTAssertEqual(ext, "mkv")
            let bytes = try await handle.read(at: 10, length: 4)
            XCTAssertEqual(bytes, Data([1,2,3,4]))
            await release()
            do {
                _ = try await handle.read(at: 0, length: 1)
                XCTFail("Released handle must be closed")
            } catch VFSError.closed {}
        } else {
            XCTFail("Expected WebDAV range proxy")
        }
        await netSession.disconnect()
    }

    func testWebDAVP1RegressionRangeIgnoreHead405MissingLengthAndAuth() async throws {
        final class MockWebDAVURLProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let handler = Self.handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                do {
                    let (resp, data) = try handler(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockWebDAVURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { MockWebDAVURLProtocol.handler = nil }

        let base = URL(string: "https://dav.example.local")!
        let dav = WebDAVVFS(baseURL: base, rootPath: "/dav", username: "viewer", password: "pw", session: session)

        // 1. HEAD 正常带长度但 GET 忽略 Range 返回 200 -> 播放准备回退直连且保留鉴权头
        MockWebDAVURLProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "HEAD" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "1048576"])!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(repeating: 0xAB, count: 64))
        }
        let sourceConfig = NetworkMediaSourceConfig(
            id: "src-dav-p1",
            name: "DAV P1",
            protocolKind: .webdav,
            host: "https://dav.example.local",
            rootPath: "/dav",
            username: "viewer",
            isSyncedWithBackend: true
        )
        let netSession = NetworkSourceSession(config: sourceConfig, secret: NetworkSourceSecret(password: "pw"), urlSession: session)
        let fallbackTarget = try await netSession.preparePlaybackTarget(relativePath: "movie.mkv", title: "Movie")
        if case .directURL(_, let headers, _, _, _) = fallbackTarget {
            XCTAssertTrue(headers["Authorization"]?.hasPrefix("Basic ") == true)
        } else {
            XCTFail("Expected directURL fallback when GET ignores Range with 200")
        }

        // 2. HEAD 405 -> 回退 bytes=0-0 探测总长度
        MockWebDAVURLProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "HEAD" {
                return (HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil)!, Data())
            }
            XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=0-0")
            return (HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-0/2048"])!, Data([0]))
        }
        let entry405 = try await dav.stat(at: "movie.mkv")
        XCTAssertEqual(entry405.size, 2048)

        // 3. HEAD 200 缺 Content-Length -> 回退 bytes=0-0 探测总长度
        MockWebDAVURLProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "HEAD" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }
            XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=0-0")
            return (HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-0/4096"])!, Data([0]))
        }
        let entryNoLen = try await dav.stat(at: "movie.mkv")
        XCTAssertEqual(entryNoLen.size, 4096)

        // 4. 403 鉴权拒绝 -> 直接抛出 permissionDenied，不误回退直连
        MockWebDAVURLProtocol.handler = { req in
            (HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!, Data())
        }
        do {
            _ = try await netSession.preparePlaybackTarget(relativePath: "movie.mkv", title: "Movie")
            XCTFail("Expected permissionDenied on 403")
        } catch VFSError.permissionDenied {}

        await netSession.disconnect()
    }

    func testOfflineDownloadCompanionSubtitlesAndServerExtensionExtraction() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-offline-sub-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = OfflineDownloadEngine(storageDirectory: dir)
        let srt = Data("1\n00:00:01,000 --> 00:00:02,000\nOffline Subtitle\n".utf8)
        let srcKey = "src-offline"
        let relPath = "Shows/Ep01.mkv"
        await engine.saveCompanionSubtitle(sourceKey: srcKey, relativePath: relPath, filename: "Episode.zh.srt", data: srt)

        let found = await engine.companionSubtitleURLs(sourceKey: srcKey, relativePath: relPath)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.lastPathComponent, "Episode.zh.srt")

        // Delete removes companion subtitles directory too
        let itemId = OfflineDownloadItem.stableId(sourceKey: srcKey, relativePath: relPath)
        await engine.delete(id: itemId)
        let afterDelete = await engine.companionSubtitleURLs(sourceKey: srcKey, relativePath: relPath)
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testOfflineDownloadCompanionPathTraversalGuardStorageAndReEnqueueNoDeadlock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-offline-audit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = OfflineDownloadEngine(storageDirectory: dir, maxConcurrentDownloads: 1)
        let srt = Data("1\n00:00:01,000 --> 00:00:02,000\nSafe Sub\n".utf8)
        let srcKey = "src-guard"
        let relPath = "Movie.mkv"

        // Traversal filenames must be rejected
        await engine.saveCompanionSubtitle(sourceKey: srcKey, relativePath: relPath, filename: "../escape.srt", data: srt)
        await engine.saveCompanionSubtitle(sourceKey: srcKey, relativePath: relPath, filename: "..", data: srt)
        await engine.saveCompanionSubtitle(sourceKey: srcKey, relativePath: relPath, filename: ".", data: srt)
        let afterTraversal = await engine.companionSubtitleURLs(sourceKey: srcKey, relativePath: relPath)
        XCTAssertTrue(afterTraversal.isEmpty)

        // requireExistingItem: true must not recreate subtitle dir for non-existent/deleted item
        await engine.saveCompanionSubtitle(
            sourceKey: srcKey,
            relativePath: relPath,
            filename: "Movie.zh.srt",
            data: srt,
            requireExistingItem: true
        )
        let afterMissing = await engine.companionSubtitleURLs(sourceKey: srcKey, relativePath: relPath)
        XCTAssertTrue(afterMissing.isEmpty)

        // Normal companion subtitle counts toward totalStorageBytes()
        await engine.saveCompanionSubtitle(
            sourceKey: srcKey,
            relativePath: relPath,
            filename: "Movie.zh.srt",
            data: srt,
            requireExistingItem: false
        )
        let storageWithSub = await engine.totalStorageBytes()
        XCTAssertGreaterThanOrEqual(storageWithSub, UInt64(srt.count))

        // Re-enqueuing an active download at maxConcurrentDownloads == 1 must not deadlock
        let payload = Data(repeating: 0x5A, count: 8192)
        final class SlowHandle: VFSFileHandle, @unchecked Sendable {
            let length: UInt64
            let contentType = "video/x-matroska"
            let payload: Data
            init(payload: Data) { self.payload = payload; self.length = UInt64(payload.count) }
            func read(at offset: UInt64, length readLen: Int) async throws -> Data {
                try await Task.sleep(for: .milliseconds(40))
                let start = Int(min(offset, self.length))
                let end = min(start + readLen, payload.count)
                return start < end ? payload[start..<end] : Data()
            }
            func cancel() async {}
            func close() async {}
        }

        _ = try await engine.enqueueOrResume(
            sourceId: "src-1",
            sourceKey: srcKey,
            relativePath: "A.mkv",
            filename: "A.mkv",
            title: "Movie A",
            expectedSize: UInt64(payload.count),
            openHandle: { SlowHandle(payload: payload) }
        )
        // Immediately re-enqueue the same active item (previously left stale activeTasks entry and deadlocked)
        _ = try await engine.enqueueOrResume(
            sourceId: "src-1",
            sourceKey: srcKey,
            relativePath: "A.mkv",
            filename: "A.mkv",
            title: "Movie A",
            expectedSize: UInt64(payload.count),
            openHandle: { SlowHandle(payload: payload) }
        )
        // Queue a second item right behind it to prove queue advances cleanly
        _ = try await engine.enqueueOrResume(
            sourceId: "src-1",
            sourceKey: srcKey,
            relativePath: "B.mkv",
            filename: "B.mkv",
            title: "Movie B",
            expectedSize: UInt64(payload.count),
            openHandle: { SlowHandle(payload: payload) }
        )

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let items = await engine.allItems()
            if items.count == 2 && items.allSatisfy({ $0.state == .completed }) {
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        let finalItems = await engine.allItems()
        XCTAssertEqual(finalItems.count, 2)
        XCTAssertTrue(finalItems.allSatisfy { $0.state == .completed }, "Re-enqueuing active download must not deadlock subsequent queue items")
    }

    func testHTTPMediaVFSHead405FallsBackToRangeProbeWithoutFullBodyDownload() async throws {
        final class AuditHTTPProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let h = Self.handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                do {
                    let (resp, data) = try h(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [AuditHTTPProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { AuditHTTPProtocol.handler = nil }

        // HEAD returns 405 -> falls back to Range bytes=0-0 and parses Content-Range total length
        AuditHTTPProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "HEAD" {
                return (HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil)!, Data())
            }
            XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=0-0")
            return (
                HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-0/123456789"])!,
                Data([0x00])
            )
        }
        let http = HTTPMediaVFS(baseURL: URL(string: "http://stream.example.local")!, session: session)
        let entry = try await http.stat(at: "video.mkv")
        XCTAssertEqual(entry.size, 123_456_789)

        // HEAD 405 + GET Range 403 must throw permissionDenied (never succeed with error page Content-Type)
        AuditHTTPProtocol.handler = { req in
            let url = req.url!
            if req.httpMethod == "HEAD" {
                return (HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!, Data("Forbidden".utf8))
        }
        do {
            _ = try await http.stat(at: "secret.mkv")
            XCTFail("Expected permissionDenied when HEAD 405 falls back to 403 Range probe")
        } catch VFSError.permissionDenied {}
    }

    func testMediaServerOpenFileRejectsHead401AndCompanionSubtitlesFilterVobSubPairs() async throws {
        final class ServerHead401Protocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let h = Self.handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                do {
                    let (resp, data) = try h(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ServerHead401Protocol.self]
        let session = URLSession(configuration: cfg)
        defer { ServerHead401Protocol.handler = nil }

        ServerHead401Protocol.handler = { req in
            let url = req.url!
            if url.path.hasSuffix("/Users/Me") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"Id":"u1"}"#.utf8))
            }
            // Return 401 with non-zero Content-Length on HEAD to ensure status code is validated first
            return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: ["Content-Length": "4096"])!, Data())
        }
        let emby = EmbyJellyfinVFS(
            kind: .jellyfin,
            baseURL: URL(string: "http://jellyfin.example.local:8096")!,
            apiToken: "expired-tok",
            userId: "u1",
            session: session
        )
        do {
            _ = try await emby.openFile(at: "item:99")
            XCTFail("Expected permissionDenied on HEAD 401 even when Content-Length > 0")
        } catch VFSError.permissionDenied {}

        // VobSub pair filtering in OfflineDownloadEngine.companionSubtitleURLs
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-vobsub-filter-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = OfflineDownloadEngine(storageDirectory: dir)
        await engine.saveCompanionSubtitle(sourceKey: "src", relativePath: "Film.mkv", filename: "Film.idx", data: Data("idx".utf8))
        await engine.saveCompanionSubtitle(sourceKey: "src", relativePath: "Film.mkv", filename: "Film.sub", data: Data("sub".utf8))
        await engine.saveCompanionSubtitle(sourceKey: "src", relativePath: "Film.mkv", filename: "Orphan.idx", data: Data("idx".utf8))
        await engine.saveCompanionSubtitle(sourceKey: "src", relativePath: "Film.mkv", filename: "Film.srt", data: Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8))

        let companions = await engine.companionSubtitleURLs(sourceKey: "src", relativePath: "Film.mkv")
        let names = Set(companions.map(\.lastPathComponent))
        XCTAssertTrue(names.contains("Film.idx"), "Paired .idx should be returned")
        XCTAssertFalse(names.contains("Film.sub"), "Binary .sub paired with .idx must be hidden from subtitle list")
        XCTAssertFalse(names.contains("Orphan.idx"), "Orphan .idx without .sub must be hidden")
        XCTAssertTrue(names.contains("Film.srt"))
    }

    func testHTTPMediaVFSResolveURLPreservesQueryAndStreamsHeadersWithoutBufferingVideo() async throws {
        final class StreamStubProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "video/mp4", "Content-Length": "4294967296"]
                )!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data([0x00, 0x00, 0x00, 0x18]))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StreamStubProtocol.self]
        let session = URLSession(configuration: cfg)
        let baseWithQuery = URL(string: "https://media.example.local/stream/12345?token=abc")!
        let vfs = HTTPMediaVFS(baseURL: baseWithQuery, rootPath: "", session: session)

        let dirURL = try await vfs.resolveURL(for: "", isDirectory: true)
        XCTAssertEqual(dirURL.absoluteString, "https://media.example.local/stream/12345/?token=abc", "Query string must stay intact after trailing slash")

        let entries = try await vfs.listDirectory(at: "")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].size, 4_294_967_296, "Extensionless HTTP video must report Content-Length from headers without full-body RAM buffering")
    }

    func testSMBDialectAndSecurityOptionsRoundTripAndDefaults() throws {
        XCTAssertEqual(SMBDialectVersion.auto.libsmb2Value, 0)
        XCTAssertEqual(SMBDialectVersion.smb2.libsmb2Value, 2)
        XCTAssertEqual(SMBDialectVersion.smb3.libsmb2Value, 3)
        XCTAssertEqual(SMBDialectVersion.smb3_11.libsmb2Value, 0x0311)

        // 旧版配置缺省 smbDialectVersion / smbRequireEncryption / smbRequireSigning 必须平滑反序列化为安全默认值
        let legacyJSON = """
        {
          "id": "smb-legacy-1",
          "name": "NAS",
          "protocolKind": "smb",
          "host": "192.168.1.20",
          "useHTTPS": false,
          "shareName": "Media",
          "rootPath": "",
          "username": "",
          "isSyncedWithBackend": false,
          "createdAt": 0
        }
        """
        let legacy = try JSONDecoder().decode(NetworkMediaSourceConfig.self, from: Data(legacyJSON.utf8))
        let legacyEp = try legacy.resolvedSMBEndpoint()
        XCTAssertEqual(legacyEp.dialectVersion, .auto)
        XCTAssertFalse(legacyEp.requireEncryption)
        XCTAssertFalse(legacyEp.requireSigning)

        // 显式开启 SMB 3.1.1 + 强制加密 + 强制签名后应完整持久化往返
        let secured = NetworkMediaSourceConfig(
            id: "smb-sec-1",
            name: "Secure NAS",
            protocolKind: .smb,
            host: "192.168.1.20",
            shareName: "Media",
            smbDialectVersion: .smb3_11,
            smbRequireEncryption: true,
            smbRequireSigning: true
        )
        let data = try JSONEncoder().encode(secured)
        let decoded = try JSONDecoder().decode(NetworkMediaSourceConfig.self, from: data)
        let securedEp = try decoded.resolvedSMBEndpoint()
        XCTAssertEqual(securedEp.dialectVersion, .smb3_11)
        XCTAssertTrue(securedEp.requireEncryption)
        XCTAssertTrue(securedEp.requireSigning)
    }

    func testLocalHTTPStreamProxyAllowsConcurrentShortProbeWithoutAbortingMainStream() async throws {
        let payload = Data((0..<(256 * 1024)).map { UInt8($0 % 251) })
        let handle = SlowMemoryHandle(data: payload, delayNanoseconds: 25_000_000)
        let proxy = LocalHTTPStreamProxy(chunkSize: 32 * 1024, maxCacheBytesPerResource: 512 * 1024)
        defer { Task { await proxy.stop() } }

        // 并发 start() 必须安全复用同一监听端口而不泄漏
        async let p1 = proxy.start()
        async let p2 = proxy.start()
        let (port1, port2) = try await (p1, p2)
        XCTAssertEqual(port1, port2)

        let registration = try await proxy.register(handle: handle, filename: "movie.mp4")
        let session = URLSession(configuration: .ephemeral)
        var mainReq = URLRequest(url: registration.url)
        mainReq.setValue("bytes=0-\(payload.count - 1)", forHTTPHeaderField: "Range")
        var probeReq = URLRequest(url: registration.url)
        probeReq.setValue("bytes=0-1", forHTTPHeaderField: "Range")

        async let mainResp = session.data(for: mainReq)
        try await Task.sleep(for: .milliseconds(10))
        async let probeResp = session.data(for: probeReq)

        let ((mainData, mainHTTP), (probeData, probeHTTP)) = try await (mainResp, probeResp)
        XCTAssertEqual((mainHTTP as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((probeHTTP as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(probeData, payload.subdata(in: 0..<2))
        XCTAssertEqual(mainData, payload)
    }
}

private actor SlowMemoryHandle: VFSFileHandle {
    nonisolated let length: UInt64
    nonisolated let contentType: String
    private let data: Data
    private let delayNanoseconds: UInt64

    init(data: Data, delayNanoseconds: UInt64) {
        self.data = data
        self.length = UInt64(data.count)
        self.contentType = "video/mp4"
        self.delayNanoseconds = delayNanoseconds
    }

    func read(at offset: UInt64, length: Int) async throws -> Data {
        try await Task.sleep(nanoseconds: delayNanoseconds)
        let start = Int(min(offset, UInt64(data.count)))
        let end = min(data.count, start + max(0, length))
        return data.subdata(in: start..<end)
    }

    func cancel() async {}
    func close() async {}
}
