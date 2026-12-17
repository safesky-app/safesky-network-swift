// The shared link scenarios of sdk/README.md (S1 to S14), against a fake transport and a fake clock: no test
// sleeps for the backoff, none needs the network. API specification 4.8.

import Foundation
import Network
import XCTest
@testable import SafeSkyNetwork

/// What the fake transport does with the next send.
enum Behaviour {
    case reply, silent, refuse(Refusal), offline, deadSocket, other, holdSend
}

/// The fake link: makes the transports, scripts them, counts the opens and gives a new local port each time.
final class FakeLink: @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Behaviour] = [.reply]
    private(set) var transports: [FakeTransport] = []
    private(set) var sent: [Data] = []
    var openFails = false
    var openHangs = false

    var opens: Int { lock.lock(); defer { lock.unlock() }; return transports.count }
    var ports: [UInt16] { lock.lock(); defer { lock.unlock() }; return transports.map(\.port) }

    func set(_ behaviours: [Behaviour]) {
        lock.lock()
        script = behaviours
        lock.unlock()
    }

    /// The next behaviour; the last one repeats.
    func nextBehaviour() -> Behaviour {
        lock.lock()
        defer { lock.unlock() }
        return script.count > 1 ? script.removeFirst() : script[0]
    }

    func record(_ datagram: Data) {
        lock.lock()
        sent.append(datagram)
        lock.unlock()
    }

    var sentCount: Int { lock.lock(); defer { lock.unlock() }; return sent.count }

    func make(_ address: UDPAddress) -> FakeTransport {
        lock.lock()
        defer { lock.unlock() }
        let transport = FakeTransport(link: self, port: UInt16(40000 + transports.count + 1))
        transports.append(transport)
        return transport
    }
}

final class FakeTransport: UDPTransport, @unchecked Sendable {
    let link: FakeLink
    let port: UInt16
    private let lock = NSLock()
    private var mailbox: [Data] = []
    private var broken = false
    private(set) var cancels = 0

    init(link: FakeLink, port: UInt16) {
        self.link = link
        self.port = port
    }

    var isBroken: Bool { locked { broken } }

    func setPathHint(_ handler: @escaping @Sendable () -> Void) {}

    func start(timeout: Double) async throws {
        if link.openFails { throw UDPTransportFailure.offline("UDP: refused to open") }
        if link.openHangs {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
            throw UDPTransportFailure.offline("UDP: no network path to the API after \(timeout) s")
        }
    }

    func send(_ datagram: Data, timeout: Double) async throws {
        link.record(datagram)
        switch link.nextBehaviour() {
        case .reply:
            deliver(UDPCodec.encodeBinaryReply(index: 1, total: 1, items: [other]))
        case .silent:
            break
        case .refuse(let refusal):
            deliver(UDPCodec.encodeBinaryRefusal(refusal))
        case .offline:
            throw UDPTransportFailure.offline("UDP: Network is unreachable")
        case .deadSocket:
            locked { broken = true }
            throw UDPTransportFailure.deadSocket("UDP: Bad file descriptor")
        case .other:
            throw UDPTransportFailure.other("UDP: Permission denied (EACCES)")
        case .holdSend:
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
            throw UDPTransportFailure.offline("UDP: the send did not complete within \(timeout) s")
        }
    }

    func next(timeout: Double) async -> Data? {
        pop()
    }

    func drain() {
        locked { mailbox.removeAll() }
    }

    func cancel() {
        locked {
            broken = true
            cancels += 1
        }
    }

    private func deliver(_ data: Data) {
        locked { mailbox.append(data) }
    }

    private func pop() -> Data? {
        locked { mailbox.isEmpty ? nil : mailbox.removeFirst() }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// A monotonic clock the tests move by hand.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 1_000_000_000_000

    var now: UInt64 { lock.lock(); defer { lock.unlock() }; return nanoseconds }

    func advance(_ seconds: Double) {
        lock.lock()
        nanoseconds &+= UInt64(seconds * 1e9)
        lock.unlock()
    }
}

/// Records what the observer hears.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _states: [LinkState] = []
    private var _warnings: [String] = []

    var states: [LinkState] { lock.lock(); defer { lock.unlock() }; return _states }
    var warnings: [String] { lock.lock(); defer { lock.unlock() }; return _warnings }

    func add(_ state: LinkState) { lock.lock(); _states.append(state); lock.unlock() }
    func warn(_ message: String) { lock.lock(); _warnings.append(message); lock.unlock() }
}

final class LinkTests: XCTestCase {
    var link: FakeLink!
    var clock: FakeClock!
    var recorder: Recorder!
    var client: SafeSkyNetworkClient!
    private var tick = 0

    /// A position of the same aircraft with a fix one second newer than the previous one, so the cadence rule
    /// never skips it.
    func fix(_ id: String = "link-1") -> Position {
        tick += 1
        var p = position(id)
        p.lastUpdate = 1_763_200_000 + tick
        return p
    }

    func makeClient(sendTimeout: Double = 0.05) async throws -> SafeSkyNetworkClient {
        let client = try SafeSkyNetworkClient(
            apiKey: testKey, udpAddress: UDPAddress(host: "udp.test", port: 52100), minInterval: 0,
            linkSupervision: LinkSupervisionOptions(rebindTimeout: 0.05, sendTimeout: sendTimeout,
                                                    watchesNetworkPath: false))
        let link = self.link!, clock = self.clock!, recorder = self.recorder!
        await client.useTestHooks(clock: { clock.now }, transportFactory: { link.make($0) }, jitter: { _ in 0.5 })
        await client.setLinkObserver(LinkObserver(stateChanged: { recorder.add($0) },
                                                  warning: { recorder.warn($0) }))
        return client
    }

    override func setUp() async throws {
        link = FakeLink()
        clock = FakeClock()
        recorder = Recorder()
        tick = 0
        client = try await makeClient()
    }

    override func tearDown() async throws {
        await client.close()
    }

    /// A first reply: the link is connected on its first socket.
    private func connect() async throws {
        let first = try await client.sendPosition(fix())
        XCTAssertEqual(true, first.accepted)
        XCTAssertEqual(.connected, first.link?.state)
        XCTAssertEqual(1, link.opens)
    }

    /// Three unanswered sends 2 s apart: the first two under 5 s of silence (`degraded`), the third at 6 s (`lost`,
    /// one rebind).
    private func loseTheLink() async throws {
        for _ in 0..<3 {
            clock.advance(2)
            _ = try await client.sendPosition(fix())
        }
    }

    func test_link_s1_quiet_link() async throws {
        try await connect()
        link.set([.silent])
        // The sends are 2 s apart: the silence since the last reply is 2, 4, then 6 s.
        clock.advance(2)
        let r1 = try await client.sendPosition(fix())
        XCTAssertNil(r1.accepted)
        XCTAssertEqual(.degraded, r1.link?.state)
        XCTAssertEqual(1, r1.link?.unansweredSends)
        XCTAssertEqual(1, link.opens, "the first unanswered send, at 2 s of silence, does not rebind")
        clock.advance(2)
        let r2 = try await client.sendPosition(fix())
        XCTAssertEqual(.degraded, r2.link?.state)
        XCTAssertEqual(1, link.opens, "the second unanswered send, at 4 s of silence, does not rebind")
        clock.advance(2)
        let r3 = try await client.sendPosition(fix())
        XCTAssertEqual(.lost, r3.link?.state)
        XCTAssertEqual(3, r3.link?.unansweredSends)
        XCTAssertEqual(1, r3.link?.rebinds)
        XCTAssertEqual(2, link.opens, "the unanswered send at 6 s of silence rebinds: a new transport, so the host is resolved again")
        XCTAssertEqual(2, Set(link.ports).count, "the local port is new")
        XCTAssertEqual(1, link.transports[0].cancels, "the old socket is closed once")
    }

    func test_link_s2_backoff() async throws {
        try await connect()
        link.set([.silent])
        try await loseTheLink()
        XCTAssertEqual(2, link.opens)
        // The next rebinds happen no sooner than 5, 10, 20, 30, 30 s after the previous one, plus the jitter (0.5 s
        // here). Sends in between go on through the current socket.
        for (expected, interval) in [(3, 5.0), (4, 10.0), (5, 20.0), (6, 30.0), (7, 30.0)] {
            let before = link.sentCount
            clock.advance(interval + 0.4)
            _ = try await client.sendPosition(fix())
            XCTAssertEqual(expected - 1, link.opens, "no rebind \(interval + 0.4) s after the previous one")
            XCTAssertEqual(before + 1, link.sentCount, "the send went on through the current socket")
            clock.advance(0.1)
            _ = try await client.sendPosition(fix())
            XCTAssertEqual(expected, link.opens, "a rebind \(interval + 0.5) s after the previous one")
        }
    }

    func test_link_s3_reply_resets() async throws {
        try await connect()
        link.set([.silent])
        try await loseTheLink()
        clock.advance(5.5)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(3, link.opens)
        link.set([.reply])
        let back = try await client.sendPosition(fix())
        XCTAssertEqual(.connected, back.link?.state)
        XCTAssertEqual(0, back.link?.unansweredSends)
        XCTAssertEqual(0, back.link?.rebinds)
        XCTAssertEqual(0, back.link?.secondsSinceLastReply)
        // The next outage starts again at 5 s of silence and at the first interval.
        link.set([.silent])
        try await loseTheLink()
        XCTAssertEqual(4, link.opens)
        clock.advance(5.4)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(4, link.opens)
        clock.advance(0.1)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(5, link.opens)
    }

    func test_link_s4_refusal_is_life() async throws {
        try await connect()
        link.set([.silent, .silent, .refuse(Refusal(status: 422, reason: "units", field: "altitude", message: "m"))])
        clock.advance(2)
        _ = try await client.sendPosition(fix())
        clock.advance(2)
        _ = try await client.sendPosition(fix())
        clock.advance(2)
        do {
            _ = try await client.sendPosition(fix())
            XCTFail("no refusal")
        } catch let error as SafeSkyNetworkError {
            XCTAssertEqual("units", error.reason)
        }
        let status = await client.linkStatus
        XCTAssertEqual(.connected, status.state)
        XCTAssertEqual(0, status.unansweredSends)
        XCTAssertEqual(1, link.opens, "a refusal is a reply: no rebind")
    }

    func test_link_s5_platform_signal() async throws {
        try await connect()
        // Within the startup grace the signal changes nothing.
        clock.advance(2.9)
        await client.notifyNetworkChanged()
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(1, link.opens)
        // After the grace, during a backoff, it brings the rebind forward and restarts the backoff at 5 s.
        clock.advance(0.1)
        link.set([.silent])
        try await loseTheLink()
        XCTAssertEqual(2, link.opens)
        clock.advance(1)
        await client.notifyNetworkChanged()
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(3, link.opens, "the next send rebinds first")
        clock.advance(5.4)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(3, link.opens)
        clock.advance(0.1)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(4, link.opens)
    }

    func test_link_s6_rebind_fails() async throws {
        try await connect()
        link.set([.silent])
        link.openFails = true
        try await loseTheLink()
        XCTAssertEqual(1, link.transports[0].cancels, "the old socket is closed exactly once")
        XCTAssertEqual(2, link.opens)
        XCTAssertEqual(1, link.transports[1].cancels, "the transport that refused to open is not left half open")
        // The client stays usable: the send returns unanswered, and a rebind follows the backoff.
        link.openHangs = true
        link.openFails = false
        clock.advance(5.5)
        let held = try await client.sendPosition(fix())
        XCTAssertNil(held.accepted)
        XCTAssertEqual(.lost, held.link?.state)
        XCTAssertEqual(2, held.link?.rebinds)
        link.openHangs = false
        link.set([.reply])
        clock.advance(10.5)
        let back = try await client.sendPosition(fix())
        XCTAssertEqual(.connected, back.link?.state)
    }

    func test_link_s7_dead_socket() async throws {
        try await connect()
        link.set([.deadSocket, .reply])
        let dead = try await client.sendPosition(fix())
        XCTAssertNil(dead.accepted)
        XCTAssertEqual(.degraded, dead.link?.state)
        XCTAssertEqual(0, dead.link?.rebinds, "a dead socket is replaced outside the backoff")
        XCTAssertEqual(2, link.opens, "the socket is replaced at once")
        XCTAssertEqual(1, link.transports[0].cancels)
        let back = try await client.sendPosition(fix())
        XCTAssertEqual(.connected, back.link?.state)
        XCTAssertEqual(3, link.sentCount, "connect, the dead send, the next one: the dead send was not retried")
    }

    func test_link_s8_offline_errors_are_quiet() async throws {
        try await connect()
        link.set([.offline])
        for _ in 0..<5 {
            clock.advance(2)
            _ = try await client.sendPosition(fix())
        }
        let status = await client.linkStatus
        XCTAssertEqual(.lost, status.state)
        XCTAssertEqual(5, status.unansweredSends)
        XCTAssertEqual(1, recorder.warnings.count, "one warning in 30 s whatever the number of sends")
        clock.advance(30)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(2, recorder.warnings.count)
    }

    /// The background diagnostic (specification 4.8): one warning per stay in the background without the
    /// location background mode, none when the mode is declared, none in the foreground.
    func test_link_b1_background_without_location_mode_warns_once_per_stay() async throws {
        try await connect()
        XCTAssertEqual(0, recorder.warnings.count)
        await client.useBackgroundTestHooks(inBackground: true, declaresLocationBackgroundMode: false)
        _ = try await client.sendPosition(fix())
        _ = try await client.sendPosition(fix())
        XCTAssertEqual([SafeSkyNetworkClient.backgroundMessage], recorder.warnings, "once for the stay")
        await client.noteApplicationState(inBackground: false)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(1, recorder.warnings.count, "nothing in the foreground")
        await client.noteApplicationState(inBackground: true)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(2, recorder.warnings.count, "the next stay warns again")
    }

    func test_link_b2_background_with_location_mode_is_quiet() async throws {
        try await connect()
        await client.useBackgroundTestHooks(inBackground: true, declaresLocationBackgroundMode: true)
        _ = try await client.sendPosition(fix())
        XCTAssertEqual(0, recorder.warnings.count)
    }

    func test_link_s9_other_errors_surface() async throws {
        try await connect()
        link.set([.other])
        do {
            _ = try await client.sendPosition(fix())
            XCTFail("no error")
        } catch SafeSkyNetworkError.transport(let message) {
            XCTAssertTrue(message.contains("EACCES"), message)
        }
        let status = await client.linkStatus
        XCTAssertEqual(.connected, status.state)
        XCTAssertEqual(0, status.unansweredSends)
    }

    func test_link_s10_send_never_blocks() async throws {
        try await connect()
        link.set([.holdSend])
        let started = Date()
        let held = try await client.sendPosition(fix())
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertNil(held.accepted)
        XCTAssertEqual(.degraded, held.link?.state)
    }

    func test_link_s11_replace_never_queue() async throws {
        await client.close()
        client = try await makeClient(sendTimeout: 0.3)
        try await connect()
        link.set([.holdSend, .reply])
        let client = self.client!
        let a = fix(), b = fix(), c = fix()
        async let first = client.sendPosition(a)
        try await Task.sleep(nanoseconds: 50_000_000)
        async let second = client.sendPosition(b)
        try await Task.sleep(nanoseconds: 50_000_000)
        async let third = client.sendPosition(c)
        let (ra, rb, rc) = try await (first, second, third)
        XCTAssertNil(ra.accepted, "the held send returned unanswered")
        XCTAssertTrue(rb.skipped, "the older waiting position was replaced")
        XCTAssertEqual(true, rc.accepted, "the newest position went")
        XCTAssertEqual(3, link.sentCount, "connect, the held send, the newest: never the replaced one")
    }

    func test_link_s12_state_is_exposed() async throws {
        try await connect()
        link.set([.silent])
        try await loseTheLink()
        link.set([.reply])
        let back = try await client.sendPosition(fix())
        XCTAssertEqual(.connected, back.link?.state)
        XCTAssertEqual([.connected, .degraded, .lost, .connected], recorder.states)
    }

    func test_link_s13_clock_jumps_are_ignored() async throws {
        try await connect()
        clock.advance(3600)
        let later = try await client.sendPosition(fix())
        XCTAssertEqual(.connected, later.link?.state)
        XCTAssertEqual(1, link.opens, "time alone never rebinds: only unanswered sends do")
        // The fake clock is the monotonic clock: an hour of it is an hour of real silence, and the next unanswered
        // send finds the link lost.
        link.set([.silent])
        let first = try await client.sendPosition(fix())
        XCTAssertEqual(.degraded, first.link?.state)
        clock.advance(3600)
        XCTAssertEqual(1, link.opens, "the hour alone did not rebind")
        let quiet = try await client.sendPosition(fix())
        XCTAssertEqual(.lost, quiet.link?.state)
        XCTAssertEqual(1, quiet.link?.rebinds)
        XCTAssertEqual(2, link.opens)
    }

    func test_link_s14_key_revoked() async throws {
        try await connect()
        link.set([.refuse(Refusal(status: 403, reason: "key_revoked", field: nil, message: "This key is revoked."))])
        for _ in 0..<2 {
            do {
                _ = try await client.sendPosition(fix())
                XCTFail("no refusal")
            } catch let error as SafeSkyNetworkError {
                XCTAssertEqual("key_revoked", error.reason)
                XCTAssertEqual(403, error.status)
            }
        }
        let status = await client.linkStatus
        XCTAssertEqual(.keyRevoked, status.state)
        XCTAssertEqual(1, link.opens, "the link works, the key does not: no rebind")
        XCTAssertEqual([.connected, .keyRevoked], recorder.states)
        link.set([.reply])
        let back = try await client.sendPosition(fix())
        XCTAssertEqual(.connected, back.link?.state)
    }

    func testBeforeTheFirstReplyTheStateStaysConnectingThenLost() async throws {
        // Before any reply the silence counts from the first send: 0, 2.5, then 5 s here.
        link.set([.silent])
        let r1 = try await client.sendPosition(fix())
        XCTAssertEqual(.connecting, r1.link?.state)
        clock.advance(2.5)
        let r2 = try await client.sendPosition(fix())
        XCTAssertEqual(.connecting, r2.link?.state)
        XCTAssertEqual(1, link.opens)
        clock.advance(2.5)
        let r3 = try await client.sendPosition(fix())
        XCTAssertEqual(.lost, r3.link?.state)
        XCTAssertEqual(2, link.opens)
        XCTAssertEqual([.lost], recorder.states)
    }

    func testOneUnansweredSendAfterFiveSecondsOfSilenceIsLostAtOnce() async throws {
        try await connect()
        clock.advance(5)
        link.set([.silent])
        let quiet = try await client.sendPosition(fix())
        XCTAssertEqual(.lost, quiet.link?.state)
        XCTAssertEqual(1, quiet.link?.unansweredSends)
        XCTAssertEqual(1, quiet.link?.rebinds)
        XCTAssertEqual(2, link.opens, "a slow sender rebinds at its first unanswered send")
        XCTAssertEqual([.connected, .lost], recorder.states, "never degraded on the way")
    }

    func testTheNetworkFrameworkErrorsAreClassified() {
        XCTAssertEqual(UDPTransportFailure.offline("UDP: POSIXErrorCode(rawValue: 51): Network is unreachable"),
                       UDPChannel.classify(.posix(.ENETUNREACH)))
        for code in [POSIXErrorCode.ENETDOWN, .EHOSTUNREACH, .EHOSTDOWN, .EADDRNOTAVAIL, .ECONNREFUSED, .EPERM] {
            guard case .offline = UDPChannel.classify(.posix(code)) else { return XCTFail("\(code) is offline") }
        }
        for code in [POSIXErrorCode.EBADF, .ENOTCONN, .EPIPE, .ECANCELED] {
            guard case .deadSocket = UDPChannel.classify(.posix(code)) else { return XCTFail("\(code) is dead") }
        }
        guard case .other = UDPChannel.classify(.posix(.EACCES)) else { return XCTFail("EACCES is other") }
        guard case .offline = UDPChannel.classify(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))) else {
            return XCTFail("a DNS failure is offline")
        }
    }
}
