// The public datagram layer against the shared test vectors. A plain import: only what an app can call.

import Foundation
import SafeSkyNetwork
import XCTest

final class DatagramsTests: XCTestCase {
    func testEncodeGivesTheVectorDatagramsInBothLayouts() throws {
        let v = try Vectors.load()
        let binary = try Datagrams(apiKey: v.key)
        let text = try Datagrams(apiKey: v.key, layout: .text)
        XCTAssertEqual(.binary, binary.layout)
        XCTAssertEqual(v.kid, binary.kid)
        for d in v.udp_datagrams {
            XCTAssertEqual(d.binary_datagram_hex, hex(try binary.encode(d.position)), d.name)
            XCTAssertEqual(d.text_datagram, String(decoding: try text.encode(d.position), as: UTF8.self), d.name)
        }
    }

    func testDecodeReadsTheVectorReplies() throws {
        let v = try Vectors.load()
        let datagrams = try Datagrams(apiKey: v.key)
        let binary = try datagrams.decode(fromHex(v.binary_reply.hex))
        XCTAssertEqual(DatagramReply(index: 1, total: 2, traffic: v.binary_reply.items, refusal: nil), binary)
        let text = try datagrams.decode(Data(v.text_reply.datagram.utf8))
        XCTAssertEqual(v.text_reply.items, text.traffic)
        let refusal = try XCTUnwrap(datagrams.decode(fromHex(v.binary_refusal.hex)).refusal)
        XCTAssertEqual("units", refusal.reason)
        XCTAssertEqual(422, refusal.status)
        XCTAssertEqual("altitude", try datagrams.decode(Data(v.text_refusal.datagram.utf8)).refusal?.field)
    }

    func testTheKeyPicksTheNetwork() throws {
        XCTAssertEqual(.sandbox, try Datagrams(apiKey: "ssn_test_abc").addresses)
        XCTAssertEqual(.production, try Datagrams(apiKey: "ssn_live_abc").addresses)
        XCTAssertThrowsError(try Datagrams(apiKey: "abc"))
    }

    func testAPositionWithoutTimeIsStampedAndAWrongOneThrows() throws {
        let datagrams = try Datagrams(apiKey: "ssn_test_abc")
        let p = Position(id: "OO-ABC", latitude: 50.69, longitude: 4.39, altitude: 450, groundSpeed: 42, course: 270,
                         aircraftType: .motorplane)
        XCTAssertEqual(4 + 16 + 16 + 1 + 1 + 6 + 4 + 4 + 2 + 4 + 2 + 2 + 1 + 1, try datagrams.encode(p).count)
        var wrong = p
        wrong.latitude = 91
        XCTAssertThrowsError(try datagrams.encode(wrong))
    }

    func testAnythingElseIsNotAReply() throws {
        let datagrams = try Datagrams(apiKey: "ssn_test_abc")
        XCTAssertThrowsError(try datagrams.decode(Data("HELLO".utf8)))
        XCTAssertThrowsError(try datagrams.decode(Data()))
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
