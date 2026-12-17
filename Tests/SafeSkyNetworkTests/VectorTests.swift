// The shared test vectors (API specification 4.7): every library and the server pass the same file.

import CryptoKit
import Foundation
import XCTest
@testable import SafeSkyNetwork

/// The shared vectors, read in place: `test-vectors/` beside the package in its own repository, or one folder
/// up in the repository that holds every library (`sdk/test-vectors`).
let vectorsURL: URL = {
    let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // SafeSkyNetworkTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // the package
    let beside = package.appendingPathComponent("test-vectors/network-api-vectors.json")
    if FileManager.default.fileExists(atPath: beside.path) { return beside }
    return package.deletingLastPathComponent().appendingPathComponent("test-vectors/network-api-vectors.json")
}()

struct Vectors: Decodable {
    struct Datagram: Decodable {
        var name: String
        var position: Position
        var text_payload: String
        var text_signature: String
        var text_datagram: String
        var binary_payload_hex: String
        var binary_signature_hex: String
        var binary_datagram_hex: String
    }

    struct BinaryReply: Decodable {
        var index: Int
        var total: Int
        var items: [TrafficItem]
        var hex: String
    }

    struct BinaryRefusal: Decodable {
        var status: Int
        var reason: String
        var field: String?
        var message: String
        var hex: String
    }

    struct TextReply: Decodable {
        var datagram: String
        var items: [TrafficItem]
    }

    struct TextRefusal: Decodable {
        var datagram: String
    }

    var key: String
    var kid: String
    var http_key_hex: String
    var udp_key_hex: String
    var body: String
    var host: String
    var date: String
    var nonce: String
    var method: String
    var path: String
    var query: String
    var canonical_request: String
    var http_signature: String
    var udp_signature: String
    var udp_datagrams: [Datagram]
    var binary_reply: BinaryReply
    var binary_refusal: BinaryRefusal
    var text_reply: TextReply
    var text_refusal: TextRefusal
    var binary_advisory_reply: BinaryReply
    var text_advisory_reply: TextReply

    static func load() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: vectorsURL))
    }
}

func fromHex(_ hex: String) -> Data {
    var out = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        out.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return out
}

final class SigningVectorTests: XCTestCase {
    func testKidAndKeys() throws {
        let v = try Vectors.load()
        XCTAssertEqual(v.kid, SSHMAC.kid(v.key))
        XCTAssertEqual(v.http_key_hex, SSHMAC.hex(SSHMAC.deriveKey(v.key, info: SSHMAC.infoHTTP).bytes))
        XCTAssertEqual(v.udp_key_hex, SSHMAC.hex(SSHMAC.deriveKey(v.key, info: SSHMAC.infoUDP).bytes))
    }

    func testCanonicalRequestAndHTTPSignature() throws {
        let v = try Vectors.load()
        let canonical = SSHMAC.canonicalRequest(method: v.method, path: v.path, query: v.query, host: v.host,
                                                date: v.date, nonce: v.nonce, body: Data(v.body.utf8))
        XCTAssertEqual(v.canonical_request, canonical)
        XCTAssertEqual(v.http_signature,
                       SSHMAC.signHTTP(key: SSHMAC.deriveKey(v.key, info: SSHMAC.infoHTTP), canonical: canonical))
    }

    func testUDPSignature() throws {
        let v = try Vectors.load()
        let signature = SSHMAC.signUDP(key: SSHMAC.deriveKey(v.key, info: SSHMAC.infoUDP), payload: Data(v.body.utf8))
        XCTAssertEqual(v.udp_signature, SSHMAC.base64url(signature))
    }

    func testQueryIsSortedAsRawStrings() {
        XCTAssertEqual("a=2&b=1&lat=50", SSHMAC.canonicalQuery("lat=50&b=1&a=2"))
        XCTAssertEqual("", SSHMAC.canonicalQuery(""))
        XCTAssertEqual("", SSHMAC.canonicalQuery(nil))
    }

    func testTheBodyOfTheVectorIsWhatThisLibrarySends() throws {
        // The signing vector's body is a position written by the reference implementation: the HTTPS body this
        // library writes for the same position is byte for byte the same.
        let v = try Vectors.load()
        let p = Position(id: "OO-ABC", latitude: 50.6943, longitude: 4.3907, altitude: 450, groundSpeed: 42,
                         course: 270, aircraftType: .motorplane, lastUpdate: 1763200000)
        XCTAssertEqual(v.body, p.jsonText())
    }
}

final class DatagramVectorTests: XCTestCase {
    func testTextAndBinaryDatagrams() throws {
        let v = try Vectors.load()
        let udpKey = SSHMAC.deriveKey(v.key, info: SSHMAC.infoUDP)
        XCTAssertEqual(2, v.udp_datagrams.count)
        for d in v.udp_datagrams {
            let p = d.position
            let text = UDPCodec.textPayload(p)
            XCTAssertEqual(d.text_payload, String(decoding: text, as: UTF8.self), d.name)
            XCTAssertEqual(d.text_signature, SSHMAC.base64url(SSHMAC.signUDP(key: udpKey, payload: text)), d.name)
            XCTAssertEqual(d.text_datagram,
                           String(decoding: UDPCodec.textDatagram(apiKey: v.key, udpKey: udpKey, p), as: UTF8.self),
                           d.name)
            let binary = try UDPCodec.binaryPayload(p)
            XCTAssertEqual(d.binary_payload_hex, SSHMAC.hex(binary), d.name)
            XCTAssertEqual(d.binary_signature_hex, SSHMAC.hex(SSHMAC.signUDP(key: udpKey, payload: binary)), d.name)
            XCTAssertEqual(d.binary_datagram_hex,
                           SSHMAC.hex(try UDPCodec.binaryDatagram(apiKey: v.key, udpKey: udpKey, p)), d.name)
        }
    }

    func testBinaryReplyDecodes() throws {
        let r = try Vectors.load().binary_reply
        let reply = try UDPCodec.decodeReply(fromHex(r.hex))
        XCTAssertEqual(r.index, reply.index)
        XCTAssertEqual(r.total, reply.total)
        XCTAssertEqual(r.items, reply.items)
        XCTAssertNil(reply.refusal)
    }

    func testBinaryReplyEncodesAsTheServer() throws {
        let r = try Vectors.load().binary_reply
        XCTAssertEqual(r.hex, SSHMAC.hex(UDPCodec.encodeBinaryReply(index: r.index, total: r.total, items: r.items)))
    }

    func testBinaryRefusalDecodes() throws {
        let r = try Vectors.load().binary_refusal
        let refusal = try XCTUnwrap(try UDPCodec.decodeReply(fromHex(r.hex)).refusal)
        XCTAssertEqual(Refusal(status: r.status, reason: r.reason, field: r.field, message: r.message), refusal)
        XCTAssertEqual(r.hex, SSHMAC.hex(UDPCodec.encodeBinaryRefusal(refusal)))
    }

    func testTextReplyAndRefusalDecode() throws {
        let v = try Vectors.load()
        let reply = try UDPCodec.decodeReply(Data(v.text_reply.datagram.utf8))
        XCTAssertEqual(1, reply.index)
        XCTAssertEqual(2, reply.total)
        XCTAssertEqual(v.text_reply.items, reply.items)
        let refusal = try XCTUnwrap(try UDPCodec.decodeReply(Data(v.text_refusal.datagram.utf8)).refusal)
        XCTAssertEqual("units", refusal.reason)
        XCTAssertEqual("altitude", refusal.field)
        XCTAssertEqual(400, refusal.status)  // the text layout's ERR carries no status code
    }

    func testAdvisoryRadiusDecodesInBothLayouts() throws {
        // An advisory between two aircraft carries its radius (flag 0x10 in SSN2, a fourteenth element in SSN1):
        // the advisory gets it, and the aircraft after it is read whole.
        let v = try Vectors.load()
        let binary = try UDPCodec.decodeReply(fromHex(v.binary_advisory_reply.hex))
        XCTAssertEqual(v.binary_advisory_reply.index, binary.index)
        XCTAssertEqual(v.binary_advisory_reply.total, binary.total)
        let text = try UDPCodec.decodeReply(Data(v.text_advisory_reply.datagram.utf8))
        for (name, expected, reply) in [("binary", v.binary_advisory_reply.items, binary),
                                         ("text", v.text_advisory_reply.items, text)] {
            XCTAssertNil(reply.refusal, name)
            XCTAssertEqual(3, reply.items.count, name)
            XCTAssertEqual(expected, reply.items, name)
            XCTAssertEqual(Advisory(radius: 450), reply.items[1].advisory, name)
            XCTAssertTrue(reply.items[1].isAdvisory, name)
            XCTAssertNil(reply.items[0].advisory, name)
            XCTAssertNil(reply.items[2].advisory, name)
            XCTAssertEqual("OO-XYZ", reply.items[2].callSign, name)
        }
        // Your own socket reads it the same way.
        let datagrams = try Datagrams(apiKey: v.key)
        XCTAssertEqual(v.binary_advisory_reply.items, try datagrams.decode(fromHex(v.binary_advisory_reply.hex)).traffic)
        XCTAssertEqual(v.text_advisory_reply.items,
                       try datagrams.decode(Data(v.text_advisory_reply.datagram.utf8)).traffic)
    }

    func testBinaryAdvisoryReplyEncodesAsTheServer() throws {
        let r = try Vectors.load().binary_advisory_reply
        XCTAssertEqual(r.hex, SSHMAC.hex(UDPCodec.encodeBinaryReply(index: r.index, total: r.total, items: r.items)))
    }

    func testMalformedRepliesThrowInsteadOfCrashing() throws {
        let full = fromHex(try Vectors.load().binary_reply.hex)
        for length in 0..<full.count {
            XCTAssertThrowsError(try UDPCodec.decodeReply(full.prefix(length)), "length \(length)")
        }
        XCTAssertThrowsError(try UDPCodec.decodeReply(Data("SSN1 OK\n[]".utf8)))
        XCTAssertThrowsError(try UDPCodec.decodeReply(Data("HELLO".utf8)))
    }
}

final class TypeCodeTests: XCTestCase {
    func testCodesAreFrozen() {
        XCTAssertEqual(19, AircraftType.allCases.count)
        XCTAssertEqual(0, AircraftType.unknown.code)
        XCTAssertEqual(5, AircraftType.uav.code)
        XCTAssertEqual(7, AircraftType.motorplane.code)
        XCTAssertEqual(14, AircraftType.threeAxesLightPlane.code)
        XCTAssertEqual(18, AircraftType.slackline.code)
        XCTAssertEqual(.unknown, AircraftType(code: 200))
        XCTAssertEqual(16, AircraftType.sendable.count)
        XCTAssertEqual([.military, .staticObject, .slackline], AircraftType.allCases.filter { !$0.isSendable })
    }
}

final class InternalsTests: XCTestCase {
    func testGzipRoundTrip() throws {
        let text = Data(String(repeating: "{\"id\":\"fleet-1\",\"latitude\":50.6943}", count: 100).utf8)
        let compressed = try Gzip.compress(text)
        XCTAssertTrue(Gzip.isGzip(compressed))
        XCTAssertLessThan(compressed.count, text.count)
        XCTAssertEqual(text, try Gzip.decompress(compressed))
        XCTAssertEqual(0xCBF4_3926, Gzip.crc32(Data("123456789".utf8)))
    }

    func testRoundingIsHalfUpAsJava() {
        XCTAssertEqual(3, UDPCodec.round(2.5))
        XCTAssertEqual(-2, UDPCodec.round(-2.5))
        XCTAssertEqual(-124, UDPCodec.round(-12.4 * 10))
    }

    func testNumbersAreWrittenAsPython() {
        XCTAssertEqual("450", JSONText.number(450))
        XCTAssertEqual("-1.5", JSONText.number(-1.5))
        XCTAssertEqual("50.6943", JSONText.number(50.6943))
        XCTAssertEqual("\"caf\\u00e9\\n\"", JSONText.string("café\n"))
    }

    func testDateFormat() {
        let date = SafeSkyNetworkClient.isoNow()
        XCTAssertNotNil(date.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#, options: .regularExpression))
    }

    func testBaseURLNormalisation() throws {
        XCTAssertEqual("localhost:8090", try SafeSkyNetworkClient.normalise("http://localhost:8090/").1)
        XCTAssertEqual("api.safesky-network.com", try SafeSkyNetworkClient.normalise("https://api.safesky-network.com:443").1)
        XCTAssertEqual("https://api.safesky-network.com",
                       try SafeSkyNetworkClient.normalise("https://api.safesky-network.com:443/").0)
        XCTAssertThrowsError(try SafeSkyNetworkClient.normalise("ftp://example"))
    }

    func testBackoffAndRetryAfter() {
        for attempt in 0..<8 {
            let wait = SafeSkyNetworkClient.backoff(attempt)
            let base = Double(min(1 << attempt, 30))
            XCTAssertGreaterThanOrEqual(wait, base * 0.5)
            XCTAssertLessThanOrEqual(wait, base)
        }
        XCTAssertEqual(300, SafeSkyNetworkClient.retryAfter("9999"))
        XCTAssertEqual(0, SafeSkyNetworkClient.retryAfter("-3"))
        XCTAssertEqual(1.5, SafeSkyNetworkClient.retryAfter("1.5"))
        XCTAssertNil(SafeSkyNetworkClient.retryAfter("Wed, 21 Oct 2026 07:28:00 GMT"))
        XCTAssertNil(SafeSkyNetworkClient.retryAfter(nil))
    }
}
