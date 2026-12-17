// The client against local stand ins that verify signatures as the API does.

import Foundation
import XCTest
@testable import SafeSkyNetwork

private let api = FakeAPI()
private let udp = FakeUDP()

private let otherJSON = #"{"id":"SN0123456789","latitude":50.7,"longitude":4.4,"altitude":600,"last_update":1763200000,"ground_speed":30,"course":90,"aircraft_type":"GLIDER","status":"AIRBORNE","distance":1500}"#

private let areaJSON = #"{"type":"Polygon","coordinates":[[[4.35,50.84],[4.36,50.84],[4.36,50.85],[4.35,50.84]]]}"#

/// The same advisory as an HTTPS answer carries it, with its `advisory` object.
private let advisoryJSON = #"{"id":"SA7C1E2B9D40","latitude":50.843,"longitude":4.355,"altitude":120,"last_update":1763200000,"aircraft_type":"UAV","status":"AIRBORNE","call_sign":"Bridge survey","transponder_type":"ADVISORY","distance":3100,"advisory":{"radius":450,"remarks":"Inspection of the bridge, 2 drones","area":\#(areaJSON)}}"#

final class ClientTests: XCTestCase {
    var client: SafeSkyNetworkClient!

    override func setUp() async throws {
        api.reset([Answer(200, #"{"accepted":true,"traffic":[\#(otherJSON)]}"#)])
        udp.reset()
        client = try SafeSkyNetworkClient(apiKey: testKey, baseURL: api.baseURL, udpAddress: udp.address,
                                          udpReplyTimeout: 0.5, minInterval: 0.2)
    }

    override func tearDown() async throws {
        await client.close()
    }

    func testKeyPrefixPicksTheAddresses() throws {
        XCTAssertEqual("https://sandbox-api.safesky-network.com", try SafeSkyNetworkClient(apiKey: testKey).baseURL)
        XCTAssertEqual(UDPAddress(host: "sandbox-udp.safesky-network.com", port: 52100),
                       try SafeSkyNetworkClient(apiKey: testKey).udpAddress)
        XCTAssertEqual("https://api.safesky-network.com", try SafeSkyNetworkClient(apiKey: "ssn_live_x").baseURL)
        XCTAssertEqual(UDPAddress(host: "udp.safesky-network.com", port: 52100),
                       try SafeSkyNetworkClient(apiKey: "ssn_live_x").udpAddress)
        XCTAssertThrowsError(try SafeSkyNetworkClient(apiKey: "sk_live_enterprise")) { error in
            guard case SafeSkyNetworkError.invalidArgument = error else { return XCTFail("\(error)") }
        }
    }

    func testHTTPSPositionIsSignedAndReturnsTraffic() async throws {
        let result = try await client.sendPosition(position(), transport: .https, radius: 5000)
        XCTAssertEqual(true, result.accepted)
        XCTAssertEqual(.https, result.transport)
        XCTAssertEqual("SN0123456789", result.traffic.first?.id)
        XCTAssertEqual(1500, result.traffic.first?.distance)
        let seen = try XCTUnwrap(api.seen.first)
        XCTAssertTrue(seen.signatureOK)
        XCTAssertEqual("radius=5000", seen.query)
        XCTAssertEqual("MOTORPLANE", seen.json?["aircraft_type"]?.stringValue)
        XCTAssertNotNil(seen.json?["last_update"]?.intValue)
        XCTAssertEqual("safesky-network-swift/0.3.0", seen.headers["user-agent"])
        XCTAssertEqual("SS-HMAC-SHA256-V1", seen.headers["x-ss-alg"])
        XCTAssertFalse(seen.gzip)
    }

    func testHTTPSAdvisoriesComeApartWithTheirArea() async throws {
        api.reset([Answer(200, #"{"accepted":true,"traffic":[\#(otherJSON)],"advisories":[\#(advisoryJSON)]}"#)])
        let result = try await client.sendPosition(position(), transport: .https)
        XCTAssertEqual(true, result.accepted)
        XCTAssertEqual([other], result.traffic)
        XCTAssertNil(result.traffic.first?.advisory)
        XCTAssertEqual(1, result.advisories.count)
        let item = try XCTUnwrap(result.advisories.first)
        XCTAssertTrue(item.isAdvisory)
        XCTAssertEqual("SA7C1E2B9D40", item.id)
        XCTAssertEqual(.uav, item.aircraftType)
        XCTAssertEqual(3100, item.distance)
        XCTAssertEqual(450, item.advisory?.radius)
        XCTAssertEqual("Inspection of the bridge, 2 drones", item.advisory?.remarks)
        XCTAssertEqual("Polygon", item.advisory?.area?["type"]?.stringValue)
        let expectedArea = try JSONDecoder().decode(JSONValue.self, from: Data(areaJSON.utf8))
        XCTAssertEqual(expectedArea, item.advisory?.area)
        var asOverUDP = item  // the datagram carries the radius only, and a speed and course of 0 instead of none
        asOverUDP.advisory = Advisory(radius: item.advisory?.radius)
        asOverUDP.groundSpeed = 0
        asOverUDP.course = 0
        XCTAssertEqual(advisory, asOverUDP)

        api.reset([Answer(200, #"{"traffic":[\#(otherJSON)],"advisories":[\#(advisoryJSON)],"limits":{"radius":20000}}"#)])
        let around = try await client.traffic(around: Coordinate(latitude: 50.7, longitude: 4.4))
        XCTAssertEqual([other], around.traffic)
        XCTAssertEqual(["SA7C1E2B9D40"], around.advisories.map(\.id))
        XCTAssertEqual(450, around.advisories.first?.advisory?.radius)
        XCTAssertEqual(.number(20000), around.limits["radius"])
    }

    func testAnOlderServerMixesAdvisoriesIntoTheTrafficAndTheClientSplitsThem() async throws {
        let second = otherJSON.replacingOccurrences(of: "SN0123456789", with: "SECOND")
        api.reset([Answer(200, #"{"accepted":true,"traffic":[\#(otherJSON),\#(advisoryJSON),\#(second)]}"#)])
        let result = try await client.sendPosition(position(), transport: .https)
        XCTAssertEqual(["SN0123456789", "SECOND"], result.traffic.map(\.id))
        XCTAssertFalse(result.traffic.contains(where: \.isAdvisory))
        XCTAssertEqual(["SA7C1E2B9D40"], result.advisories.map(\.id))
        XCTAssertEqual(450, result.advisories.first?.advisory?.radius)

        api.reset([Answer(200, #"{"traffic":[\#(advisoryJSON),\#(otherJSON)],"limits":{}}"#)])
        let box = try await client.traffic(inBox: BoundingBox(minLatitude: 50.6, minLongitude: 4.3,
                                                              maxLatitude: 50.9, maxLongitude: 4.6))
        XCTAssertEqual([other], box.traffic)
        XCTAssertEqual(["SA7C1E2B9D40"], box.advisories.map(\.id))
    }

    func testARefusalThrowsWithItsReasonAndIsNotRetried() async throws {
        api.reset([Answer(422, #"{"reason":"units","field":"altitude","message":"metres AMSL"}"#)])
        do {
            _ = try await client.sendPosition(position(), transport: .https)
            XCTFail("no refusal")
        } catch let error as SafeSkyNetworkError {
            guard case .refused(let refusal) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(Refusal(status: 422, reason: "units", field: "altitude", message: "metres AMSL"), refusal)
            XCTAssertEqual("units", error.reason)
            XCTAssertEqual(422, error.status)
        }
        XCTAssertEqual(1, api.seen.count)
    }

    func test429WaitsAsAskedThenSucceedsWithANewNonce() async throws {
        api.reset([Answer(429, headers: ["Retry-After": "1"], #"{"reason":"rate","field":null,"message":"slow down"}"#),
                   Answer(200, #"{"traffic":[],"limits":{"max_radius":50000}}"#)])
        let started = Date()
        let result = try await client.traffic(around: Coordinate(latitude: 50.69, longitude: 4.39), radius: 3000)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 1.0)
        XCTAssertEqual(2, api.seen.count)
        XCTAssertTrue(api.seen.allSatisfy(\.signatureOK))  // the stand in refuses a nonce seen before
        XCTAssertNotEqual(api.seen[0].headers["x-ss-nonce"], api.seen[1].headers["x-ss-nonce"])
        XCTAssertEqual(50000, result.limits["max_radius"]?.intValue)
        XCTAssertEqual("lat=50.69&lng=4.39&radius=3000", api.seen[0].query)
    }

    func test429ThatPersistsThrowsRateLimited() async throws {
        api.reset([Answer(429, headers: ["Retry-After": "0"], #"{"reason":"rate","field":null,"message":"slow down"}"#)])
        do {
            _ = try await client.traffic(aroundLatitude: 50.69, longitude: 4.39)
            XCTFail("not rate limited")
        } catch let error as SafeSkyNetworkError {
            guard case .rateLimited(let refusal, let retryAfter) = error else { return XCTFail("\(error)") }
            XCTAssertEqual("rate", refusal.reason)
            XCTAssertEqual(0, retryAfter)
            XCTAssertEqual(429, error.status)  // a kind of refusal
        }
        XCTAssertEqual(client.maxRetries + 1, api.seen.count)
    }

    func test503IsRetriedThenAPersistent504IsATransportError() async throws {
        let quick = try SafeSkyNetworkClient(apiKey: testKey, baseURL: api.baseURL, maxRetries: 1)
        api.reset([Answer(503, "{}"), Answer(200, #"{"traffic":[],"limits":{}}"#)])
        _ = try await quick.traffic(aroundLatitude: 50.69, longitude: 4.39)
        XCTAssertEqual(2, api.seen.count)
        api.reset([Answer(504, "{}")])
        do {
            _ = try await quick.traffic(aroundLatitude: 50.69, longitude: 4.39)
            XCTFail("no error")
        } catch SafeSkyNetworkError.transport {
        }
        XCTAssertEqual(2, api.seen.count)
        await quick.close()
    }

    func testNoAnswerIsATransportError() async throws {
        let unreachable = try SafeSkyNetworkClient(apiKey: testKey, baseURL: "http://127.0.0.1:9", timeout: 2,
                                                   maxRetries: 0)
        do {
            _ = try await unreachable.health()
            XCTFail("no error")
        } catch SafeSkyNetworkError.transport {
        }
        await unreachable.close()
    }

    func testBoxQuery() async throws {
        api.reset([Answer(200, #"{"traffic":[],"limits":{}}"#)])
        _ = try await client.traffic(inBox: BoundingBox(minLatitude: 50.6, minLongitude: 4.3, maxLatitude: 50.9,
                                                        maxLongitude: 4.6))
        XCTAssertEqual("bbox=4.3,50.6,4.6,50.9", api.seen.first?.query)
        XCTAssertEqual("GET", api.seen.first?.method)
        XCTAssertEqual("/v1/traffic", api.seen.first?.path)
    }

    func testOwnIdsStayOutOfATrafficQuery() async throws {
        api.reset([Answer(200, #"{"traffic":[],"limits":{}}"#)])
        _ = try await client.traffic(around: Coordinate(latitude: 50.69, longitude: 4.39), radius: 3000,
                                     ids: ["OO-ABC"])
        XCTAssertEqual("lat=50.69&lng=4.39&radius=3000&id=OO-ABC", api.seen.first?.query)
        _ = try await client.traffic(inBox: BoundingBox(minLatitude: 50.6, minLongitude: 4.3, maxLatitude: 50.9,
                                                        maxLongitude: 4.6), ids: ["OO-ABC", "OO-DEF"])
        XCTAssertEqual("bbox=4.3,50.6,4.6,50.9&id=OO-ABC,OO-DEF", api.seen.last?.query)
        do {
            _ = try await client.traffic(aroundLatitude: 50.69, longitude: 4.39, ids: (0..<51).map { "A\($0)" })
            XCTFail("51 ids were sent")
        } catch SafeSkyNetworkError.invalidArgument {}
        do {
            _ = try await client.traffic(around: Coordinate(latitude: 50.69, longitude: 4.39), ids: ["has,comma"])
            XCTFail("an id with a comma was sent")
        } catch SafeSkyNetworkError.invalidArgument {}
        XCTAssertEqual(2, api.seen.count)
    }

    func testGzippedAnswerIsRead() async throws {
        api.reset([Answer(200, gzipBody: true, #"{"traffic":[\#(otherJSON)],"limits":{"radius":20000}}"#)])
        let result = try await client.traffic(aroundLatitude: 50.69, longitude: 4.39)
        XCTAssertEqual([other], result.traffic)
        XCTAssertEqual("gzip", api.seen.first?.headers["accept-encoding"]?.components(separatedBy: ",").first)
    }

    func testHealthNeedsNoSignature() async throws {
        api.reset([Answer(200, #"{"ok":true,"api":"SafeSky Network API","backend":"sandbox","udp_port":52100}"#)])
        let health = try await client.health()
        XCTAssertEqual(true, health["ok"]?.boolValue)
        XCTAssertEqual(52100, health["udp_port"]?.intValue)
        XCTAssertNil(api.seen.first?.headers["authorization"])
    }

    func testLargeBatchIsGzippedAndSplitBy500() async throws {
        api.reset([Answer(200) { request in
            let body = request.json?.arrayValue ?? []
            let first = body.first?["id"]?.stringValue ?? ""
            return #"{"accepted":true,"accepted_count":\#(body.count - 1),"refused":[{"index":0,"id":"\#(first)","reason":"cadence","field":null,"message":""}]}"#
        }])
        let positions = (0..<620).map { position("fleet-\($0)") }
        let result = try await client.sendPositions(positions)
        XCTAssertEqual([500, 120], api.seen.map { $0.json?.arrayValue?.count ?? 0 })
        XCTAssertTrue(api.seen.allSatisfy { $0.gzip && $0.signatureOK })  // signed over the gzipped bytes
        XCTAssertEqual(618, result.acceptedCount)
        XCTAssertEqual([0, 500], result.refused.map(\.index))
        XCTAssertEqual(["fleet-0", "fleet-500"], result.refused.map(\.id))
        XCTAssertEqual("cadence", result.refused.first?.reason)
    }

    func testUDPBinaryCollectsEveryReplyDatagram() async throws {
        let result = try await client.sendPosition(position())
        XCTAssertEqual(true, result.accepted)
        XCTAssertEqual(.udp, result.transport)
        XCTAssertEqual(2, result.traffic.count)
        XCTAssertEqual(Data("SSN2".utf8), udp.received.first?.prefix(4))
        XCTAssertEqual(1500, result.traffic.first?.distance)
        XCTAssertEqual(other, result.traffic.first)
    }

    func testUDPAdvisoriesAreSplitFromTheItemsOfTheReply() async throws {
        udp.mode = .advisory
        let result = try await client.sendPosition(position("adv-1"))
        XCTAssertEqual(true, result.accepted)
        XCTAssertEqual([other], result.traffic)
        XCTAssertEqual([advisory], result.advisories)
        // The datagram carries the radius only: no remarks, no area.
        XCTAssertEqual(Advisory(radius: 450), result.advisories.first?.advisory)
        XCTAssertEqual("ADVISORY", result.advisories.first?.transponderType)
        // A position sent too soon replays the last traffic and the last advisories.
        let again = try await client.sendPosition(position("adv-1"))
        XCTAssertTrue(again.skipped)
        XCTAssertEqual(result.traffic, again.traffic)
        XCTAssertEqual(result.advisories, again.advisories)

        let textClient = try SafeSkyNetworkClient(apiKey: testKey, udpLayout: .text, udpAddress: udp.address,
                                                  udpReplyTimeout: 0.5)
        let text = try await textClient.sendPosition(position("adv-2"))
        await textClient.close()
        XCTAssertEqual(["SN0123456789"], text.traffic.map(\.id))
        XCTAssertEqual(["SA7C1E2B9D40"], text.advisories.map(\.id))
        XCTAssertEqual(.uav, text.advisories.first?.aircraftType)
        XCTAssertEqual("Bridge survey", text.advisories.first?.callSign)
    }

    func testUDPTextLayout() async throws {
        let textClient = try SafeSkyNetworkClient(apiKey: testKey, udpLayout: .text, udpAddress: udp.address,
                                                  udpReplyTimeout: 0.5)
        let result = try await textClient.sendPosition(position("text-1"))
        await textClient.close()
        XCTAssertEqual(true, result.accepted)
        XCTAssertEqual(.glider, result.traffic.first?.aircraftType)
        XCTAssertEqual(1500, result.traffic.first?.distance)
        XCTAssertTrue(udp.received.first.map { $0.starts(with: Data("SSN1 ".utf8)) } ?? false)
    }

    func testUDPSilenceIsNotAnError() async throws {
        udp.mode = .silent
        let started = Date()
        let result = try await client.sendPosition(position("quiet-1"))
        XCTAssertNil(result.accepted)
        XCTAssertEqual([], result.traffic)
        XCTAssertFalse(result.skipped)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.45)
        XCTAssertEqual(1, udp.received.count)
    }

    func testUDPRefusalThrows() async throws {
        udp.mode = .refuse
        do {
            _ = try await client.sendPosition(position("refused-1"))
            XCTFail("no refusal")
        } catch let error as SafeSkyNetworkError {
            XCTAssertEqual("units", error.reason)
            XCTAssertEqual(422, error.status)
        }
    }

    func testUDPTextRefusalThrowsWithStatus400() async throws {
        udp.mode = .refuse
        let textClient = try SafeSkyNetworkClient(apiKey: testKey, udpLayout: .text, udpAddress: udp.address,
                                                  udpReplyTimeout: 0.5)
        do {
            _ = try await textClient.sendPosition(position("refused-2"))
            XCTFail("no refusal")
        } catch let error as SafeSkyNetworkError {
            XCTAssertEqual("units", error.reason)
            XCTAssertEqual(400, error.status)
        }
        await textClient.close()
    }

    func testConcurrentUDPSendsAreSerialised() async throws {
        let client = self.client!
        let results = try await withThrowingTaskGroup(of: SendResult.self) { group in
            for i in 0..<5 { group.addTask { try await client.sendPosition(position("many-\(i)")) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(5, results.count)
        XCTAssertTrue(results.allSatisfy { $0.accepted == true && $0.traffic.count == 2 })
        XCTAssertEqual(5, udp.received.count)
    }

    func testPositionsFasterThanTheCadenceAreNotSent() async throws {
        let first = try await client.sendPosition(position("fast-1"))
        let second = try await client.sendPosition(position("fast-1"))
        XCTAssertFalse(first.skipped)
        XCTAssertTrue(second.skipped)
        XCTAssertNil(second.accepted)
        XCTAssertEqual(first.traffic, second.traffic)
        XCTAssertEqual(1, udp.received.count)
        try await Task.sleep(nanoseconds: 1_050_000_000)  // last_update must move on by a second as well
        let third = try await client.sendPosition(position("fast-1"))
        XCTAssertFalse(third.skipped)
        XCTAssertEqual(2, udp.received.count)
    }

    func testAFixThatIsNotNewerIsNotSent() async throws {
        var p = position("stale-1")
        p.lastUpdate = Int(Date().timeIntervalSince1970)
        _ = try await client.sendPosition(p)
        try await Task.sleep(nanoseconds: 300_000_000)  // past minInterval, same last_update
        let again = try await client.sendPosition(p)
        XCTAssertTrue(again.skipped)
        XCTAssertEqual(1, udp.received.count)
    }

    func testTypesTheAPIRefusesAreCaughtBeforeSending() async throws {
        XCTAssertNoThrow(try position("drone-1", type: .uav).validate())  // a drone sends its position like any other aircraft
        for type in [AircraftType.military, .staticObject, .slackline] {
            do {
                _ = try await client.sendPosition(position(type: type))
                XCTFail("\(type) was sent")
            } catch SafeSkyNetworkError.invalidArgument {
            }
        }
        XCTAssertEqual([], udp.received)
    }

    func testValidation() {
        XCTAssertThrowsError(try position("").validate())
        XCTAssertThrowsError(try position("with space").validate())
        XCTAssertThrowsError(try position("abcdefghijklmnopqrstu").validate())  // 21 characters
        XCTAssertThrowsError(try position("été").validate())
        var p = position()
        p.latitude = 91
        XCTAssertThrowsError(try p.validate())
        p = position()
        p.rfIDs = ["A", "B", "C", "D"]
        XCTAssertThrowsError(try p.validate())
        p = position()
        p.callSign = "CAFÉ"
        XCTAssertThrowsError(try p.validate())
        XCTAssertNoThrow(try position("abcdefghijklmnopqrst").validate())  // 20 characters
    }

    func testAClosedClientRefusesToSend() async throws {
        await client.close()
        do {
            _ = try await client.sendPosition(position("closed-1"))
            XCTFail("sent")
        } catch SafeSkyNetworkError.invalidArgument {
        }
        XCTAssertEqual([], udp.received)
    }

    func testAnAltitudeTheBinaryLayoutCannotCarryIsCaughtBeforeSending() async throws {
        do {
            _ = try await client.sendPosition(position("high-1", altitude: 99999))
            XCTFail("sent")
        } catch SafeSkyNetworkError.invalidArgument {
        }
        XCTAssertEqual([], udp.received)
    }
}
