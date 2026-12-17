// gzip (RFC 1952) around the raw deflate stream of Foundation's zlib compression, which has no gzip framing.

import Foundation

enum Gzip {
    struct FormatError: Error {}

    static func isGzip(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
    }

    static func compress(_ data: Data) throws -> Data {
        // NSData's .zlib algorithm produces a raw deflate stream (RFC 1951), without zlib or gzip header.
        let deflated = try (data as NSData).compressed(using: .zlib) as Data
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF])
        out.append(deflated)
        appendLittleEndian(&out, crc32(data))
        appendLittleEndian(&out, UInt32(truncatingIfNeeded: data.count))
        return out
    }

    static func decompress(_ data: Data) throws -> Data {
        let b = [UInt8](data)
        guard b.count >= 18, b[0] == 0x1F, b[1] == 0x8B, b[2] == 0x08 else { throw FormatError() }
        let flags = b[3]
        var o = 10
        if flags & 0x04 != 0 {  // FEXTRA
            guard o + 2 <= b.count else { throw FormatError() }
            let extraLength = Int(b[o]) | (Int(b[o + 1]) << 8)
            o += 2 + extraLength
        }
        if flags & 0x08 != 0 { o = try skipZeroTerminated(b, o) }  // FNAME
        if flags & 0x10 != 0 { o = try skipZeroTerminated(b, o) }  // FCOMMENT
        if flags & 0x02 != 0 { o += 2 }  // FHCRC
        guard o <= b.count - 8 else { throw FormatError() }
        let inflated = try (Data(b[o..<(b.count - 8)]) as NSData).decompressed(using: .zlib) as Data
        let t = b.count - 8
        let crc = UInt32(b[t]) | UInt32(b[t + 1]) << 8 | UInt32(b[t + 2]) << 16 | UInt32(b[t + 3]) << 24
        guard crc == crc32(inflated) else { throw FormatError() }
        return inflated
    }

    private static func skipZeroTerminated(_ b: [UInt8], _ start: Int) throws -> Int {
        var o = start
        while o < b.count && b[o] != 0 { o += 1 }
        guard o < b.count else { throw FormatError() }
        return o + 1
    }

    private static func appendLittleEndian(_ out: inout Data, _ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }

    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}
