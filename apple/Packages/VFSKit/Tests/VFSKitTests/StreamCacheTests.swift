import Foundation
import XCTest
@testable import VFSKit

private actor ShortReadFile: VFSFileHandle {
    let length: UInt64 = 65536
    let contentType = "video/mp4"
    var offsets: [UInt64] = []
    func read(at offset: UInt64, length: Int) async throws -> Data {
        offsets.append(offset)
        try await Task.sleep(for: .milliseconds(5))
        return Data(repeating: UInt8(offset / 8192), count: min(length, 8192))
    }
    func close() async {}
    func cancel() async {}
}

final class StreamCacheTests: XCTestCase {
    func testSequentialReadsSharePrefetchAndFillShortBlocks() async throws {
        let file = ShortReadFile()
        let proxy = LocalHTTPStreamProxy(chunkSize: 16384)
        let stream = try await proxy.register(handle: file)
        var request = URLRequest(url: stream.url)
        request.setValue("bytes=0-32767", forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(bytes, (0..<4).reduce(into: Data()) { $0.append(Data(repeating: UInt8($1), count: 8192)) })
        let offsets = await file.offsets
        XCTAssertEqual(offsets, [0, 8192, 16384, 24576])
        await proxy.stop()
    }
}
