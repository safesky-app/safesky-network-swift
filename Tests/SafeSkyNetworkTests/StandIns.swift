// Local stand ins for the API: an HTTP server and a UDP server that verify signatures as the API does.

import CryptoKit
import Darwin
import Foundation
@testable import SafeSkyNetwork

let testKey = "ssn_test_unittest0000000000000000000000000000000000"
let other = TrafficItem(id: "SN0123456789", latitude: 50.7, longitude: 4.4, altitude: 600, lastUpdate: 1763200000,
                        groundSpeed: 30, course: 90, aircraftType: .glider, status: .airborne, distance: 1500)

/// An advisory as a UDP datagram carries it: among the items, told apart by its type, with its radius only (no
/// remarks, no area).
let advisory = TrafficItem(id: "SA7C1E2B9D40", latitude: 50.843, longitude: 4.355, altitude: 120,
                           lastUpdate: 1763200000, groundSpeed: 0, course: 0, aircraftType: .uav, status: .airborne,
                           callSign: "Bridge survey", transponderType: "ADVISORY", distance: 3100,
                           advisory: Advisory(radius: 450))

func position(_ id: String = "unit-1", altitude: Double = 450, type: AircraftType = .motorplane) -> Position {
    Position(id: id, latitude: 50.6943, longitude: 4.3907, altitude: altitude, groundSpeed: 42, course: 270,
             aircraftType: type)
}

/// A bound IPv4 socket on 127.0.0.1 with a port chosen by the system.
private func boundSocket(_ type: Int32) -> (Int32, UInt16) {
    let fd = socket(AF_INET, type, 0)
    precondition(fd >= 0)
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(bound == 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return (fd, UInt16(bigEndian: address.sin_port))
}

/// One request the HTTP stand in received.
struct SeenRequest: Sendable {
    var method: String
    var path: String
    var query: String
    var headers: [String: String]
    var gzip: Bool
    var body: Data  // decompressed
    var signatureOK: Bool

    var json: JSONValue? { body.isEmpty ? nil : try? JSONDecoder().decode(JSONValue.self, from: body) }
}

/// What the HTTP stand in answers: status, headers, and a body built from the request.
struct Answer: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body: @Sendable (SeenRequest) -> String
    var gzipBody = false

    init(_ status: Int, headers: [String: String] = [:], gzipBody: Bool = false, _ body: String) {
        self.status = status
        self.headers = headers
        self.gzipBody = gzipBody
        self.body = { _ in body }
    }

    init(_ status: Int, body: @escaping @Sendable (SeenRequest) -> String) {
        self.status = status
        self.body = body
    }
}

/// Verifies SS-HMAC like the server, then answers from the scenario of the test (answered in turn, the last one
/// repeats).
final class FakeAPI: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var _seen: [SeenRequest] = []
    private var nonces: Set<String> = []
    private var _scenario: [Answer] = []

    var baseURL: String { "http://127.0.0.1:\(port)" }
    var seen: [SeenRequest] { lock.lock(); defer { lock.unlock() }; return _seen }
    var scenario: [Answer] {
        get { lock.lock(); defer { lock.unlock() }; return _scenario }
        set { lock.lock(); _scenario = newValue; lock.unlock() }
    }

    init() {
        (fd, port) = boundSocket(SOCK_STREAM)
        precondition(listen(fd, 16) == 0)
        let thread = Thread { [self] in self.serve() }
        thread.start()
    }

    /// Forgets the requests seen and sets a new scenario.
    func reset(_ scenario: [Answer]) {
        lock.lock()
        _seen = []
        _scenario = scenario
        lock.unlock()
    }

    private func serve() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            handle(client)
            close(client)
        }
    }

    private func readAll(_ client: Int32) -> (String, [String: String], Data)? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let n = recv(client, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            headerEnd = buffer.range(of: separator)
        }
        let head = String(decoding: buffer[..<headerEnd!.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(buffer[headerEnd!.upperBound...])
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            let n = recv(client, &chunk, chunk.count, 0)
            if n <= 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        return (requestLine, headers, body)
    }

    private func handle(_ client: Int32) {
        guard let (requestLine, headers, body) = readAll(client) else { return }
        let parts = requestLine.split(separator: " ")
        let method = String(parts[0])
        let target = String(parts[1])
        let path = String(target.split(separator: "?", maxSplits: 1)[0])
        let query = target.contains("?") ? String(target.split(separator: "?", maxSplits: 1)[1]) : ""
        let canonical = SSHMAC.canonicalRequest(method: method, path: path, query: query, host: headers["host"] ?? "",
                                                date: headers["x-ss-date"] ?? "", nonce: headers["x-ss-nonce"] ?? "",
                                                body: body)
        let expected = SSHMAC.signHTTP(key: SSHMAC.deriveKey(testKey, info: SSHMAC.infoHTTP), canonical: canonical)
        let authorization = headers["authorization"] ?? ""
        let nonce = headers["x-ss-nonce"] ?? ""
        let gzip = headers["content-encoding"] == "gzip"
        let decoded = gzip ? ((try? Gzip.decompress(body)) ?? Data()) : body

        lock.lock()
        let signed = path == "/v1/network/health"
            || (authorization.contains("Signature=\(expected)")
                && authorization.contains("Credential=\(SSHMAC.kid(testKey))/v1")
                && headers["x-ss-alg"] == "SS-HMAC-SHA256-V1"
                && !nonces.contains(nonce))
        nonces.insert(nonce)
        let request = SeenRequest(method: method, path: path, query: query, headers: headers, gzip: gzip,
                                  body: decoded, signatureOK: signed)
        _seen.append(request)
        let answer: Answer = signed
            ? _scenario[min(_seen.count - 1, _scenario.count - 1)]
            : Answer(401, #"{"reason":"signature","field":null,"message":"bad signature"}"#)
        lock.unlock()

        var data = Data(answer.body(request).utf8)
        var extra = answer.headers
        if answer.gzipBody {
            data = try! Gzip.compress(data)
            extra["Content-Encoding"] = "gzip"
        }
        var head = "HTTP/1.1 \(answer.status) \(HTTPURLResponse.localizedString(forStatusCode: answer.status))\r\n"
        for (name, value) in extra { head += "\(name): \(value)\r\n" }
        head += "Content-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        let out = Data(head.utf8) + data
        out.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(client, raw.baseAddress! + sent, raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

/// Verifies the UDP signature and replies with two datagrams, as the API cuts long replies.
final class FakeUDP: @unchecked Sendable {
    enum Mode { case reply, silent, refuse, advisory }

    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var _received: [Data] = []
    private var _mode: Mode = .reply

    var received: [Data] { lock.lock(); defer { lock.unlock() }; return _received }
    var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return _mode }
        set { lock.lock(); _mode = newValue; lock.unlock() }
    }
    var address: UDPAddress { UDPAddress(host: "127.0.0.1", port: port) }

    init() {
        (fd, port) = boundSocket(SOCK_DGRAM)
        let thread = Thread { [self] in self.serve() }
        thread.start()
    }

    func reset() {
        lock.lock()
        _received = []
        _mode = .reply
        lock.unlock()
    }

    private func serve() {
        let udpKey = SSHMAC.deriveKey(testKey, info: SSHMAC.infoUDP)
        var buffer = [UInt8](repeating: 0, count: 65535)
        while true {
            var from = sockaddr_storage()
            var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }
            if n <= 0 { return }
            let data = Data(buffer[0..<n])
            lock.lock()
            _received.append(data)
            let mode = _mode
            lock.unlock()
            if mode == .silent { continue }
            func reply(_ out: Data) {
                _ = out.withUnsafeBytes { raw in
                    withUnsafePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, raw.baseAddress, raw.count, 0, $0, fromLength)
                        }
                    }
                }
            }
            if data.prefix(4) == Data("SSN2".utf8) {
                let signature = data.subdata(in: 20..<36), payload = data.subdata(in: 36..<data.count)
                guard SSHMAC.signUDP(key: udpKey, payload: payload) == signature else { continue }
                if mode == .refuse {
                    reply(UDPCodec.encodeBinaryRefusal(Refusal(status: 422, reason: "units", field: "altitude",
                                                               message: "metres")))
                    continue
                }
                if mode == .advisory {
                    // An advisory among the aircraft, as the datagrams carry it (with its radius, flag 0x10).
                    reply(UDPCodec.encodeBinaryReply(index: 1, total: 1, items: [other, advisory]))
                    continue
                }
                for i in 1...2 { reply(UDPCodec.encodeBinaryReply(index: i, total: 2, items: [other])) }
            } else {
                guard let newline = data.firstIndex(of: 0x0A) else { continue }
                let head = String(decoding: data[..<newline], as: UTF8.self).split(separator: " ")
                let payload = data.subdata(in: (newline + 1)..<data.count)
                guard head.count == 3,
                      SSHMAC.base64url(SSHMAC.signUDP(key: udpKey, payload: payload)) == head[2] else { continue }
                if mode == .refuse {
                    reply(Data(#"SSN1 ERR\#n{"reason":"units","field":"altitude","message":"metres"}"#.utf8))
                    continue
                }
                let aircraft = #"["SN0123456789",50.7,4.4,600,1763200000,30,90,1,"A",null,null,null,1500]"#
                let announced = #"["SA7C1E2B9D40",50.843,4.355,120,1763200000,null,null,5,"A",null,"Bridge survey","ADVISORY",3100,450]"#
                let row = mode == .advisory ? "[\(aircraft),\(announced)]" : "[\(aircraft)]"
                reply(Data("SSN1 OK 1/1\n\(row)".utf8))
            }
        }
    }
}
