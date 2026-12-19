#if os(macOS)
import XCTest
@testable import CorePlayer

final class ASSFontFallbackTests: XCTestCase {
    func testBilingualStylesAndOverrides() {
        let header = "[V4+ Styles]\r\nStyle: 中文,Arial,50\r\nStyle: SC,Hiragino Sans GB,42\r\n[Events]\r\n"
        let row = "Dialogue: 0,0:00:00.00,0:00:03.00,中文,,0,0,0,,"
        let body = #"简中\N{\fnArial\b1}你好,English{\rSC}测试{\p1}m 0 0 l 5 5{\p0}"#
        let expected = #"{\fnHiragino Sans GB}简中{\fn}\N{\fnArial\b1}{\fnHiragino Sans GB}你好{\fnArial},English{\rSC}测试{\p1}m 0 0 l 5 5{\p0}"#
        XCTAssertEqual(ASSFontFallback.applying(to: header + row + body, family: "Hiragino Sans GB"), header + row + expected)
    }

    @MainActor
    func testExternalASSInMultipleEncodingsPreservesSource() throws {
        let text = "[Events]\nDialogue: 0,0:00:00.00,0:00:03.00,Default,,0,0,0,,简体中文\\NEnglish"
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let driver = DynamicLibMPVDriver(headlessMode: true)
        var copies: [URL] = []
        for encoding in [String.Encoding.utf8, gb, .utf16, .utf16LittleEndian, .utf16BigEndian] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ASS")
            let bytes = try XCTUnwrap(text.data(using: encoding))
            try bytes.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let prepared = driver.prepareUTF8SubtitleIfNeeded(file)
            copies.append(prepared)
            XCTAssertNotEqual(prepared, file)
            let result = try String(contentsOf: prepared, encoding: .utf8)
            XCTAssertTrue(result.contains(#"}简体中文{\fn}\NEnglish"#))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        driver.stop()
        XCTAssertTrue(copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }
}
#endif
