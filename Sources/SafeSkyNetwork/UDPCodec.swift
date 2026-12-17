// The two UDP layouts (API specification 5.2).
//
// Text, `SSN1`: one ASCII header line `SSN1 <kid> <signature>`, then the position as a positional JSON array.
// Binary, `SSN2`: `"SSN2" | kid (16 bytes) | signature (16 bytes) | payload`, big endian, one byte lengths.
// The reference implementation is `BinaryUdpCodec` and `TextUdpCodec` in the `safesky-network-api` module; the
// shared test vectors (`sdk/test-vectors`) keep the two in agreement.

import CryptoKit
import Foundation

/// One reply datagram: part `index` of `total` with its aircraft, or a refusal.
struct UDPReply: Equatable, Sendable {
    var index: Int = 1
    var total: Int = 1
    var items: [TrafficItem] = []
    var refusal: Refusal?
}

enum UDPCodec {
    static let textPrefix = Data("SSN1".utf8)
    static let binaryPrefix = Data("SSN2".utf8)
    static let replyTraffic: UInt8 = 0x01
    static let replyRefusal: UInt8 = 0x02

    static let flagCallSign: UInt8 = 0x01
    static let flagVerticalRate: UInt8 = 0x02
    static let flagAccuracy: UInt8 = 0x04
    static let flagAltitudeAccuracy: UInt8 = 0x08
    static let replyFlagDistance: UInt8 = 0x04
    static let replyFlagTransponder: UInt8 = 0x08
    static let replyFlagAdvisoryRadius: UInt8 = 0x10
    static let rfIDsShift: UInt8 = 4

    struct DecodeError: Error {}

    /// Rounds half up, as Java's Math.round does: floor(x + 0.5).
    static func round(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

    // MARK: positions

    static func textPayload(_ p: Position) -> Data {
        var row: [String] = [
            JSONText.string(p.id), JSONText.number(p.latitude), JSONText.number(p.longitude),
            JSONText.number(p.altitude), p.lastUpdate.map(String.init) ?? "null", JSONText.number(p.groundSpeed),
            JSONText.number(p.course), String(p.aircraftType.code), p.status == .grounded ? "\"G\"" : "\"A\"",
            p.verticalRate.map(JSONText.number) ?? "null", p.callSign.map(JSONText.string) ?? "null",
            p.rfIDs.map { JSONText.array($0.map(JSONText.string)) } ?? "null",
        ]
        // Trailing optional elements may be left out (elements 9 to 11).
        while row.count > 9 && row.last == "null" { row.removeLast() }
        return Data(JSONText.array(row).utf8)
    }

    static func binaryPayload(_ p: Position) throws -> Data {
        let ident = try ascii(p.id, "id")
        let callSign = try p.callSign.map { try ascii($0, "callSign") }
        let rfIDs = try (p.rfIDs ?? []).prefix(3).map { try ascii($0, "rfIDs") }
        var flags: UInt8 = UInt8(rfIDs.count) << rfIDsShift
        if callSign != nil { flags |= flagCallSign }
        if p.verticalRate != nil { flags |= flagVerticalRate }
        if p.accuracy != nil { flags |= flagAccuracy }
        if p.altitudeAccuracy != nil { flags |= flagAltitudeAccuracy }
        var out = Data([flags])
        appendString(&out, ident)
        append(&out, try scaled(Int32.self, p.latitude * 1e7, "latitude"))
        append(&out, try scaled(Int32.self, p.longitude * 1e7, "longitude"))
        append(&out, try scaled(Int16.self, p.altitude, "altitude"))
        append(&out, UInt32(truncatingIfNeeded: p.lastUpdate ?? 0))
        append(&out, try scaled(UInt16.self, p.groundSpeed * 10, "groundSpeed"))
        append(&out, try scaled(UInt16.self, p.course * 10, "course"))
        out.append(UInt8(p.aircraftType.code))
        out.append(p.status == .grounded ? 0 : 1)
        if let v = p.verticalRate { append(&out, try scaled(Int16.self, v * 10, "verticalRate")) }
        if let v = p.accuracy { append(&out, try scaled(UInt16.self, v, "accuracy")) }
        if let v = p.altitudeAccuracy { append(&out, try scaled(UInt16.self, v, "altitudeAccuracy")) }
        if let callSign { appendString(&out, callSign) }
        for rf in rfIDs { appendString(&out, rf) }
        return out
    }

    static func textDatagram(apiKey: String, udpKey: SymmetricKey, _ p: Position) -> Data {
        let payload = textPayload(p)
        let signature = SSHMAC.signUDP(key: udpKey, payload: payload)
        let header = "SSN1 \(SSHMAC.kid(apiKey)) \(SSHMAC.base64url(signature))\n"
        return Data(header.utf8) + payload
    }

    static func binaryDatagram(apiKey: String, udpKey: SymmetricKey, _ p: Position) throws -> Data {
        let payload = try binaryPayload(p)
        let signature = SSHMAC.signUDP(key: udpKey, payload: payload)
        return binaryPrefix + SSHMAC.kidBytes(apiKey) + signature + payload
    }

    // MARK: replies

    static func decodeReply(_ data: Data) throws -> UDPReply {
        let head = data.prefix(4)
        if head == binaryPrefix { return try decodeBinaryReply(data) }
        if head == textPrefix { return try decodeTextReply(data) }
        throw DecodeError()
    }

    static func decodeTextReply(_ data: Data) throws -> UDPReply {
        let bytes = [UInt8](data)
        let newline = bytes.firstIndex(of: 0x0A) ?? bytes.count
        let head = String(decoding: bytes[..<newline], as: UTF8.self)
        let body = newline < bytes.count ? Data(bytes[(newline + 1)...]) : Data()
        let parts = head.split(separator: " ").map(String.init)
        if parts.count >= 2 && parts[1] == "ERR" {
            let d = try JSONDecoder().decode([String: JSONValue].self, from: body)
            return UDPReply(refusal: Refusal(status: d["status"]?.intValue ?? 400, reason: d["reason"]?.stringValue ?? "",
                                             field: d["field"]?.stringValue, message: d["message"]?.stringValue ?? ""))
        }
        guard parts.count >= 3, parts[1] == "OK" else { throw DecodeError() }
        let numbers = parts[2].split(separator: "/").compactMap { Int($0) }
        guard numbers.count == 2 else { throw DecodeError() }
        let isBlank = body.allSatisfy { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
        let rows = isBlank ? [] : try JSONDecoder().decode([[JSONValue]].self, from: body)
        return UDPReply(index: numbers[0], total: numbers[1], items: try rows.map(itemFromRow))
    }

    static func itemFromRow(_ row: [JSONValue]) throws -> TrafficItem {
        func at(_ i: Int) -> JSONValue? {
            guard i < row.count, row[i] != .null else { return nil }
            return row[i]
        }
        guard let id = at(0)?.stringValue, let lat = at(1)?.doubleValue, let lng = at(2)?.doubleValue else {
            throw DecodeError()
        }
        // A fourteenth element is an advisory's radius in metres (specification 4.9, 5.2).
        let radius = at(13)?.intValue
        return TrafficItem(id: id, latitude: lat, longitude: lng, altitude: at(3)?.intValue,
                           lastUpdate: at(4)?.intValue ?? 0, groundSpeed: at(5)?.doubleValue,
                           course: at(6)?.doubleValue, aircraftType: AircraftType(code: at(7)?.intValue ?? 0),
                           status: at(8)?.stringValue == "G" ? .grounded : .airborne,
                           verticalRate: at(9)?.doubleValue, callSign: at(10)?.stringValue,
                           transponderType: at(11)?.stringValue, distance: at(12)?.intValue,
                           advisory: radius.map { Advisory(radius: $0) })
    }

    static func decodeBinaryReply(_ data: Data) throws -> UDPReply {
        var r = Reader(data)
        guard try r.bytes(4) == [UInt8](binaryPrefix) else { throw DecodeError() }
        let kind = try r.u8()
        if kind == replyRefusal {
            let status = Int(try r.u16())
            let reason = try r.string()
            let field = try r.string()
            let length = Int(try r.u16())
            let message = String(decoding: try r.bytes(min(length, r.remaining)), as: UTF8.self)
            return UDPReply(refusal: Refusal(status: status, reason: reason, field: field.isEmpty ? nil : field,
                                             message: message))
        }
        guard kind == replyTraffic else { throw DecodeError() }
        let index = Int(try r.u8()), total = Int(try r.u8()), count = Int(try r.u8())
        var items: [TrafficItem] = []
        for _ in 0..<count {
            let ident = try r.string()
            let lat = Int32(bitPattern: try r.u32()), lng = Int32(bitPattern: try r.u32())
            let alt = Int16(bitPattern: try r.u16())
            let ts = try r.u32()
            let gs = try r.u16(), course = try r.u16()
            let code = try r.u8(), status = try r.u8(), flags = try r.u8()
            var item = TrafficItem(id: ident, latitude: Double(lat) / 1e7, longitude: Double(lng) / 1e7,
                                   altitude: Int(alt), lastUpdate: Int(ts), groundSpeed: Double(gs) / 10,
                                   course: Double(course) / 10, aircraftType: AircraftType(code: Int(code)),
                                   status: status == 0 ? .grounded : .airborne)
            if flags & flagVerticalRate != 0 { item.verticalRate = Double(Int16(bitPattern: try r.u16())) / 10 }
            if flags & replyFlagDistance != 0 { item.distance = Int(try r.u32()) }
            if flags & flagCallSign != 0 { item.callSign = try r.string() }
            if flags & replyFlagTransponder != 0 { item.transponderType = try r.string() }
            if flags & replyFlagAdvisoryRadius != 0 {
                // An advisory's radius in metres (specification 4.9, 5.2): a reader that skipped it would misread
                // every item after the advisory.
                item.advisory = Advisory(radius: Int(try r.u16()))
            }
            items.append(item)
        }
        return UDPReply(index: index, total: total, items: items)
    }

    // MARK: reply encoding, for tests and stand ins

    /// Mirrors `BinaryUdpCodec.encodeReply` (the server): integer speeds, course and vertical rate, and the radius
    /// of an advisory that has one (flag 0x10, capped at 65535 metres).
    static func encodeBinaryReply(index: Int, total: Int, items: [TrafficItem]) -> Data {
        var out = binaryPrefix + Data([replyTraffic, UInt8(index), UInt8(total), UInt8(items.count)])
        for t in items {
            let ident = Data(t.id.utf8.prefix(20))
            let callSign = t.callSign.map { Data($0.utf8.prefix(16)) }
            let transponder = t.transponderType.map { Data($0.utf8.prefix(12)) }
            let radius = t.isAdvisory ? t.advisory?.radius : nil
            var flags: UInt8 = 0
            if callSign != nil { flags |= flagCallSign }
            if t.verticalRate != nil { flags |= flagVerticalRate }
            if t.distance != nil { flags |= replyFlagDistance }
            if transponder != nil { flags |= replyFlagTransponder }
            if radius != nil { flags |= replyFlagAdvisoryRadius }
            appendString(&out, ident)
            append(&out, Int32(round(t.latitude * 1e7)))
            append(&out, Int32(round(t.longitude * 1e7)))
            append(&out, Int16(t.altitude ?? 0))
            append(&out, UInt32(truncatingIfNeeded: t.lastUpdate))
            append(&out, UInt16(Int(t.groundSpeed ?? 0) * 10))
            append(&out, UInt16(Int(t.course ?? 0) * 10))
            out.append(UInt8(t.aircraftType.code))
            out.append(t.status == .grounded ? 0 : 1)
            out.append(flags)
            if let v = t.verticalRate { append(&out, Int16(Int(v) * 10)) }
            if let d = t.distance { append(&out, UInt32(d)) }
            if let callSign { appendString(&out, callSign) }
            if let transponder { appendString(&out, transponder) }
            if let radius { append(&out, UInt16(clamping: radius)) }
        }
        return out
    }

    static func encodeBinaryRefusal(_ r: Refusal) -> Data {
        var out = binaryPrefix + Data([replyRefusal])
        append(&out, UInt16(r.status))
        appendString(&out, Data(r.reason.utf8))
        appendString(&out, Data((r.field ?? "").utf8))
        let message = Data(r.message.utf8.prefix(300))
        append(&out, UInt16(message.count))
        return out + message
    }

    // MARK: helpers

    private static func ascii(_ s: String, _ name: String) throws -> Data {
        let bytes = Data(s.utf8)
        guard bytes.count <= 255, !bytes.contains(where: { $0 > 0x7F }) else {
            throw SafeSkyNetworkError.invalidArgument("\(name): at most 255 ASCII characters")
        }
        return bytes
    }

    private static func scaled<T: FixedWidthInteger>(_ type: T.Type, _ x: Double, _ name: String) throws -> T {
        let value = round(x)
        guard value.isFinite, let result = T(exactly: value) else {
            throw SafeSkyNetworkError.invalidArgument("\(name): out of the range of the binary layout")
        }
        return result
    }

    private static func append<T: FixedWidthInteger>(_ out: inout Data, _ value: T) {
        withUnsafeBytes(of: value.bigEndian) { out.append(contentsOf: $0) }
    }

    private static func appendString(_ out: inout Data, _ bytes: Data) {
        out.append(UInt8(bytes.count))
        out.append(bytes)
    }

    /// A bounds checked big endian reader: a short or malformed datagram throws instead of crashing.
    struct Reader {
        private let bytes: [UInt8]
        private var offset = 0

        init(_ data: Data) { bytes = [UInt8](data) }

        var remaining: Int { bytes.count - offset }

        mutating func bytes(_ n: Int) throws -> [UInt8] {
            guard n >= 0, n <= remaining else { throw DecodeError() }
            defer { offset += n }
            return Array(bytes[offset..<offset + n])
        }

        mutating func u8() throws -> UInt8 { try bytes(1)[0] }
        mutating func u16() throws -> UInt16 { try bytes(2).reduce(0) { $0 << 8 | UInt16($1) } }
        mutating func u32() throws -> UInt32 { try bytes(4).reduce(0) { $0 << 8 | UInt32($1) } }
        mutating func string() throws -> String {
            let n = Int(try u8())
            return String(decoding: try bytes(n), as: UTF8.self)
        }
    }
}
