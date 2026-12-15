import Foundation
import XCTest
@testable import VFSKit

private actor MockLibSMB2Client: LibSMB2ClientProtocol {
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
}
