import Foundation

/// The bundled Matroska reader understands S_HDMV/PGS but has no raw SUP demuxer.
/// Keep display sets intact, including palette changes, object fragments and clears.
enum PGSSubtitle {
    static func wrap(_ source: Data) throws -> Data {
        let invalid = PlayerError.loadFailed("PGS 字幕不完整或时间戳无效")
        func bytes(_ value: Int, count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        func element(_ id: [UInt8], _ data: Data) -> Data {
            var n = 1
            while data.count >= (1 << (7 * n)) - 1 { n += 1 }
            return Data(id) + bytes((1 << (7 * n)) | data.count, count: n) + data
        }
        var result = element([0x1a,0x45,0xdf,0xa3], element([0x42,0x82], Data("matroska".utf8))
            + element([0x42,0x87], Data([4])) + element([0x42,0x85], Data([2])))
        result += Data([0x18,0x53,0x80,0x67,0xff])
        let app = Data("Orbiray".utf8)
        result += element([0x15,0x49,0xa9,0x66], element([0x2a,0xd7,0xb1], bytes(1_000_000, count: 3))
            + element([0x4d,0x80], app) + element([0x57,0x41], app))
        let track = Data([0xd7,0x81,1, 0x73,0xc5,0x81,1, 0x83,0x81,0x11])
            + element([0x86], Data("S_HDMV/PGS".utf8))
        result += element([0x16,0x54,0xae,0x6b], element([0xae], track))
        var offset = source.startIndex
        var packet = Data()
        var stamp: Int?
        var last = 0
        while offset < source.endIndex {
            guard source.endIndex - offset >= 13, source[offset] == 0x50, source[offset+1] == 0x47 else { throw invalid }
            let type = source[offset+10]
            let length = Int(source[offset+11]) * 256 + Int(source[offset+12])
            let next = offset + 13 + length
            guard next <= source.endIndex else { throw invalid }
            if type == 0x16 {
                stamp = source[(offset+2)..<(offset+6)].reduce(0) { $0 * 256 + Int($1) } / 90
            }
            packet.append(source[(offset+10)..<next])
            if type == 0x80 {
                guard let time = stamp, time >= last else { throw invalid }
                let block = element([0xa3], Data([0x81,0,0,0x80]) + packet)
                result += element([0x1f,0x43,0xb6,0x75], element([0xe7], bytes(time, count: 4)) + block)
                packet.removeAll(keepingCapacity: true)
                last = time
                stamp = nil
            }
            offset = next
        }
        guard !source.isEmpty, packet.isEmpty else { throw invalid }
        return result
    }
}
