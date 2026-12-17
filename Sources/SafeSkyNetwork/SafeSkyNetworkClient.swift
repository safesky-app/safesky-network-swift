// The SafeSky Network API client (API specification 4.7 and 4.8).
//
// Two calls cover most integrations:
//
// * `sendPosition` sends the position of one aircraft and returns the traffic around it, over UDP (binary by
//   default) or HTTPS;
// * `traffic(around:)` returns the traffic around a point, over HTTPS.
//
// Signing, retries, waiting when the API asks for it, splitting of UDP replies, the one second cadence per
// aircraft and the supervision of the UDP link in flight are handled here, so an integration built on this client
// behaves as the technical check expects and keeps working on an unstable cellular link.

import CryptoKit
import Foundation
import Network
#if os(iOS)
import UIKit
#endif

/// The version of this library.
public let safeSkyNetworkVersion = "0.3.0"

/// A client for one API key.
///
/// ```swift
/// let client = try SafeSkyNetworkClient(apiKey: "ssn_test_...")
/// let result = try await client.sendPosition(Position(id: "my-aircraft-1", latitude: 50.69, longitude: 4.39,
///     altitude: 450, groundSpeed: 42, course: 270, aircraftType: .motorplane))
/// ```
public actor SafeSkyNetworkClient {
    static let maxBatch = 500
    /// The ids one traffic query may leave out (API: `GET /v1/traffic`, `id`).
    public static let maxTrafficIds = 50
    static let gzipAboveBytes = 1024
    static let userAgent = "safesky-network-swift/\(safeSkyNetworkVersion)"

    /// The key identifier derived from the key. The key itself never travels.
    public nonisolated let kid: String
    /// The HTTPS address, without a trailing slash.
    public nonisolated let baseURL: String
    /// The UDP address.
    public nonisolated let udpAddress: UDPAddress
    /// The transport ``sendPosition(_:transport:radius:altitudeDelta:)`` uses unless a call says otherwise.
    public nonisolated let transport: Transport
    /// The UDP layout.
    public nonisolated let udpLayout: UDPLayout
    /// Seconds to wait for an HTTPS answer.
    public nonisolated let timeout: Double
    /// Seconds to wait for the UDP replies.
    public nonisolated let udpReplyTimeout: Double
    /// Retries of an HTTPS call after a 429, a 502, 503 or 504, or a network error.
    public nonisolated let maxRetries: Int
    /// Seconds between two positions of the same aircraft. Faster positions are not sent.
    public nonisolated let minInterval: Double
    /// The parameters of link supervision (specification 4.8).
    public nonisolated let linkOptions: LinkSupervisionOptions

    private let apiKey: String
    private let httpKey: SymmetricKey
    private let udpKey: SymmetricKey
    private let host: String
    private let session: URLSession

    private var lastSent: [String: (sentAt: UInt64, lastUpdate: Int, traffic: [TrafficItem],
                                    advisories: [TrafficItem])] = [:]
    private var channel: (any UDPTransport)?
    private var udpBusy = false
    private var udpWaiters: [(id: String, continuation: CheckedContinuation<Bool, Never>)] = []
    private var closed = false

    private var link: LinkSupervisor
    private var observer = LinkObserver()
    private var pathMonitor: NWPathMonitor?
    private var pathSignature: String?

    // The background diagnostic (specification 4.8): the app's state from UIKit's notifications, the location
    // background mode from Info.plist, one warning per stay in the background.
    private var inBackground = false
    private var backgroundWarned = false
    private var declaresLocationBackgroundMode = SafeSkyNetworkClient.bundleDeclaresLocationBackgroundMode()
    private var applicationObservers: NotificationObservers?

    // Seams for the shared link scenarios: the monotonic clock, the transport and the backoff jitter.
    private var clock: @Sendable () -> UInt64 = { SafeSkyNetworkClient.monotonicNow() }
    private var transportFactory: @Sendable (UDPAddress) -> any UDPTransport = { UDPChannel(address: $0) }
    private var jitter: @Sendable (Double) -> Double = { upTo in upTo > 0 ? Double.random(in: 0..<upTo) : 0 }

    /// - Parameters:
    ///   - apiKey: the key from the SafeSky Network Developer Portal, `ssn_test_` (sandbox) or `ssn_live_` (production).
    ///     The prefix picks the addresses.
    ///   - transport: `.udp` (default, for devices in the air) or `.https` (for servers), used by `sendPosition`
    ///     unless a call says otherwise.
    ///   - udpLayout: `.binary` (default, the smallest datagram) or `.text` (readable, for debugging).
    ///   - baseURL: overrides the HTTPS address, for example `http://localhost:8090` for a local API.
    ///   - udpAddress: overrides the UDP address.
    ///   - timeout: seconds to wait for an HTTPS answer.
    ///   - udpReplyTimeout: seconds to wait for the UDP replies.
    ///   - maxRetries: retries of an HTTPS call after a 429, a 502, 503 or 504, or a network error.
    ///   - minInterval: seconds between two positions of the same aircraft. Faster positions are not sent.
    ///   - linkSupervision: the parameters of link supervision; the defaults are those of the specification.
    /// - Throws: ``SafeSkyNetworkError/invalidArgument(_:)`` for a key that is not a SafeSky Network API key.
    public init(apiKey: String, transport: Transport = .udp, udpLayout: UDPLayout = .binary, baseURL: String? = nil,
                udpAddress: UDPAddress? = nil, timeout: Double = 10, udpReplyTimeout: Double = 1.5,
                maxRetries: Int = 3, minInterval: Double = 1,
                linkSupervision: LinkSupervisionOptions = .default) throws {
        guard apiKey.hasPrefix("ssn_test_") || apiKey.hasPrefix("ssn_live_") else {
            throw SafeSkyNetworkError.invalidArgument(
                "apiKey: a SafeSky Network API key starts with ssn_test_ or ssn_live_")
        }
        let addresses: NetworkAddresses = apiKey.hasPrefix("ssn_test_") ? .sandbox : .production
        let (base, host) = try Self.normalise(baseURL ?? addresses.baseURL)
        self.apiKey = apiKey
        self.kid = SSHMAC.kid(apiKey)
        self.httpKey = SSHMAC.deriveKey(apiKey, info: SSHMAC.infoHTTP)
        self.udpKey = SSHMAC.deriveKey(apiKey, info: SSHMAC.infoUDP)
        self.baseURL = base
        self.host = host
        self.udpAddress = udpAddress ?? addresses.udp
        self.transport = transport
        self.udpLayout = udpLayout
        self.timeout = timeout
        self.udpReplyTimeout = udpReplyTimeout
        self.maxRetries = max(0, maxRetries)
        self.minInterval = minInterval
        self.linkOptions = linkSupervision
        self.link = LinkSupervisor(options: linkSupervision)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        self.session = URLSession(configuration: configuration)
    }

    deinit {
        session.invalidateAndCancel()
        channel?.cancel()
        pathMonitor?.cancel()
        // The application observers go with their box (NotificationObservers.deinit).
    }

    /// Closes the UDP flow and the HTTPS session. The client cannot be used afterwards.
    public func close() {
        closed = true
        channel?.cancel()
        channel = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        applicationObservers = nil
        for waiter in udpWaiters { waiter.continuation.resume(returning: false) }
        udpWaiters.removeAll()
        session.invalidateAndCancel()
    }

    // MARK: the link

    /// The UDP link as the client sees it from the replies of the API (specification 4.8).
    public var linkStatus: LinkStatus { link.status(at: clock()) }

    /// Registers what the app wants to hear: every change of ``LinkState``, and the rate limited offline
    /// warnings. Replaces the previous observer.
    public func setLinkObserver(_ observer: LinkObserver) {
        self.observer = observer
    }

    /// Tells the client that the network changed (a new cell, Wi-Fi to cellular, airplane mode off). The next
    /// send rebinds the socket first, whatever the backoff. Ignored during the startup grace. The client calls it
    /// itself from the Network framework's path monitor when ``LinkSupervisionOptions/watchesNetworkPath`` is on.
    public func notifyNetworkChanged() {
        _ = link.noteNetworkChanged(at: clock())
    }

    /// The shared link scenarios inject the clock, the transport and the jitter here.
    func useTestHooks(clock: @escaping @Sendable () -> UInt64,
                      transportFactory: @escaping @Sendable (UDPAddress) -> any UDPTransport,
                      jitter: @escaping @Sendable (Double) -> Double) {
        self.clock = clock
        self.transportFactory = transportFactory
        self.jitter = jitter
    }

    // MARK: public calls

    /// Sends one position and returns the traffic around it.
    ///
    /// Over UDP, no answer is not an error: `accepted` is then `nil`, `link` says how the link is doing, and the
    /// next position simply follows. A refusal throws ``SafeSkyNetworkError/refused(_:)`` on both transports.
    /// `radius` and `altitudeDelta` (metres) tune the traffic returned over HTTPS.
    @discardableResult
    public func sendPosition(_ position: Position, transport: Transport? = nil, radius: Int? = nil,
                             altitudeDelta: Int? = nil) async throws -> SendResult {
        let position = position.stamped()
        try position.validate()
        try ensureOpen()
        watchApplicationStateIfNeeded()
        if let message = backgroundWarning() { observer.warning?(message) }
        let transport = transport ?? self.transport
        if let last = skip(position) {
            return SendResult(accepted: nil, traffic: last.traffic, transport: transport, skipped: true,
                              link: transport == .udp ? linkStatus : nil, advisories: last.advisories)
        }
        let result: SendResult
        switch transport {
        case .udp:
            result = try await sendUDP(position)
        case .https:
            let body = Data(position.jsonText().utf8)
            let data = try await request("POST", "/v1/positions",
                                         query(["radius": radius.map(String.init),
                                                "altitude_delta": altitudeDelta.map(String.init)],
                                               order: ["radius", "altitude_delta"]), body)
            let answer = try decode(PositionAnswer.self, data)
            let apart = TrafficItem.apart(answer.traffic ?? [], answer.advisories ?? [])
            result = SendResult(accepted: answer.accepted ?? false, traffic: apart.traffic, transport: .https,
                                advisories: apart.advisories)
        }
        if !result.skipped {
            lastSent[position.id] = (clock(), position.lastUpdate ?? 0, result.traffic, result.advisories)
        }
        return result
    }

    /// Sends the positions of several aircraft your app tracks, over HTTPS, in batches of at most 500.
    /// One refused position never fails the others: it is listed in `refused` with its index.
    @discardableResult
    public func sendPositions(_ positions: [Position]) async throws -> BatchResult {
        let stamped = positions.map { $0.stamped() }
        for p in stamped { try p.validate() }
        watchApplicationStateIfNeeded()
        if let message = backgroundWarning() { observer.warning?(message) }
        var accepted = 0
        var refused: [RefusedPosition] = []
        for start in stride(from: 0, to: stamped.count, by: Self.maxBatch) {
            let chunk = stamped[start..<min(start + Self.maxBatch, stamped.count)]
            let body = Data(JSONText.array(chunk.map { $0.jsonText() }).utf8)
            let answer = try decode(BatchAnswer.self, try await request("POST", "/v1/positions", "", body))
            accepted += answer.acceptedCount ?? 0
            for var r in answer.refused ?? [] {
                r.index += start
                refused.append(r)
            }
        }
        return BatchResult(acceptedCount: accepted, refused: refused)
    }

    /// The traffic around a point, `radius` in metres (the API applies its default and maximum).
    ///
    /// `ids` are the ids you publish your own aircraft under (one for an app, several for a batch, 50 at most):
    /// they stay out of the answer, as in the reply to a position.
    public func traffic(around point: Coordinate, radius: Int? = nil, altitudeMin: Int? = nil,
                        altitudeMax: Int? = nil, ids: [String]? = nil) async throws -> TrafficResult {
        try await traffic(query(["lat": Self.decimal(point.latitude), "lng": Self.decimal(point.longitude),
                                 "radius": radius.map(String.init), "altitude_min": altitudeMin.map(String.init),
                                 "altitude_max": altitudeMax.map(String.init), "id": try Self.idsValue(ids)],
                                order: ["lat", "lng", "radius", "altitude_min", "altitude_max", "id"]))
    }

    /// The traffic around a point, `radius` in metres (the API applies its default and maximum); `ids` as in
    /// ``traffic(around:radius:altitudeMin:altitudeMax:ids:)``.
    public func traffic(aroundLatitude latitude: Double, longitude: Double, radius: Int? = nil,
                        altitudeMin: Int? = nil, altitudeMax: Int? = nil,
                        ids: [String]? = nil) async throws -> TrafficResult {
        try await traffic(around: Coordinate(latitude: latitude, longitude: longitude), radius: radius,
                          altitudeMin: altitudeMin, altitudeMax: altitudeMax, ids: ids)
    }

    /// The traffic in a bounding box (of any size); `ids` as in
    /// ``traffic(around:radius:altitudeMin:altitudeMax:ids:)``.
    public func traffic(inBox box: BoundingBox, altitudeMin: Int? = nil, altitudeMax: Int? = nil,
                        ids: [String]? = nil) async throws -> TrafficResult {
        let bbox = [box.minLongitude, box.minLatitude, box.maxLongitude, box.maxLatitude].map(Self.decimal)
            .joined(separator: ",")
        return try await traffic(query(["bbox": bbox, "altitude_min": altitudeMin.map(String.init),
                                        "altitude_max": altitudeMax.map(String.init), "id": try Self.idsValue(ids)],
                                       order: ["bbox", "altitude_min", "altitude_max", "id"]))
    }

    /// The `id` query value: your own aircraft's ids joined with commas, or `nil` when there are none.
    static func idsValue(_ ids: [String]?) throws -> String? {
        guard let ids, !ids.isEmpty else { return nil }
        if ids.count > maxTrafficIds {
            throw SafeSkyNetworkError.invalidArgument("ids: at most \(maxTrafficIds) ids in one traffic query")
        }
        for id in ids {
            let bytes = Array(id.utf8)
            guard !bytes.isEmpty, bytes.count <= 20,
                  bytes.allSatisfy({ (0x21...0x7E).contains($0) && $0 != UInt8(ascii: ",") }) else {
                throw SafeSkyNetworkError.invalidArgument(
                    "ids: each id is 1 to 20 printable ASCII characters without spaces or commas")
            }
        }
        return ids.joined(separator: ",")
    }

    /// The API's public health answer. Needs no signature.
    public func health() async throws -> [String: JSONValue] {
        try ensureOpen()
        guard let url = URL(string: baseURL + "/v1/network/health") else {
            throw SafeSkyNetworkError.invalidArgument("baseURL: not a valid address")
        }
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let error as URLError {
            throw Self.transportError("GET /v1/network/health", error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw SafeSkyNetworkError.transport("GET /v1/network/health: HTTP \(status)")
        }
        return try decode([String: JSONValue].self, try Self.inflate(data))
    }

    private func ensureOpen() throws {
        if closed { throw SafeSkyNetworkError.invalidArgument("the client was closed: create a new one") }
    }

    // MARK: cadence

    /// The last send (its traffic and advisories) when this position must not be sent: same aircraft less than
    /// `minInterval` ago, or a fix that is not newer than the last one sent (the API would drop both).
    private func skip(_ position: Position) -> (traffic: [TrafficItem], advisories: [TrafficItem])? {
        guard let last = lastSent[position.id] else { return nil }
        let elapsed = Double(clock() &- last.sentAt) / 1e9
        if elapsed < minInterval || (position.lastUpdate ?? 0) <= last.lastUpdate {
            return (last.traffic, last.advisories)
        }
        return nil
    }

    static func monotonicNow() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

    // MARK: HTTPS

    private struct PositionAnswer: Decodable {
        var accepted: Bool?
        var traffic: [TrafficItem]?
        var advisories: [TrafficItem]?
    }

    private struct BatchAnswer: Decodable {
        var acceptedCount: Int?
        var refused: [RefusedPosition]?
        enum CodingKeys: String, CodingKey {
            case acceptedCount = "accepted_count"
            case refused
        }
    }

    private struct TrafficAnswer: Decodable {
        var traffic: [TrafficItem]?
        var advisories: [TrafficItem]?
        var limits: [String: JSONValue]?
    }

    private func traffic(_ query: String) async throws -> TrafficResult {
        let answer = try decode(TrafficAnswer.self, try await request("GET", "/v1/traffic", query, nil))
        let apart = TrafficItem.apart(answer.traffic ?? [], answer.advisories ?? [])
        return TrafficResult(traffic: apart.traffic, limits: answer.limits ?? [:], advisories: apart.advisories)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data.isEmpty ? Data("{}".utf8) : data)
        } catch {
            throw SafeSkyNetworkError.transport("the answer of the API could not be read: \(error)")
        }
    }

    /// One signed HTTPS call, with the retries. Returns the body of a 2xx answer, decompressed.
    private func request(_ method: String, _ path: String, _ query: String, _ body: Data?) async throws -> Data {
        try ensureOpen()
        var raw = body ?? Data()
        let gzipped = raw.count > Self.gzipAboveBytes
        if gzipped { raw = try Gzip.compress(raw) }
        guard let url = URL(string: baseURL + path + (query.isEmpty ? "" : "?" + query)) else {
            throw SafeSkyNetworkError.invalidArgument("baseURL: not a valid address")
        }
        var attempt = 0
        while true {
            // A new date and nonce for every attempt: a nonce is accepted once.
            let date = Self.isoNow(), nonce = UUID().uuidString.lowercased()
            let canonical = SSHMAC.canonicalRequest(method: method, path: path, query: query, host: host, date: date,
                                                    nonce: nonce, body: raw)
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.httpMethod = method
            req.setValue(SSHMAC.authorizationHeader(kid: kid, signature: SSHMAC.signHTTP(key: httpKey,
                                                                                         canonical: canonical)),
                         forHTTPHeaderField: "Authorization")
            req.setValue(date, forHTTPHeaderField: "X-SS-Date")
            req.setValue(nonce, forHTTPHeaderField: "X-SS-Nonce")
            req.setValue(SSHMAC.algorithm, forHTTPHeaderField: "X-SS-Alg")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            if body != nil {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = raw
            }
            if gzipped { req.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }

            let data: Data
            let response: HTTPURLResponse
            do {
                let (d, r) = try await session.data(for: req)
                guard let http = r as? HTTPURLResponse else {
                    throw SafeSkyNetworkError.transport("\(method) \(path): not an HTTP answer")
                }
                data = d
                response = http
            } catch let error as URLError {
                if Task.isCancelled { throw CancellationError() }
                if Self.isPermanent(error) || attempt >= maxRetries {
                    throw Self.transportError("\(method) \(path)", error)
                }
                try await Self.sleep(Self.backoff(attempt))
                attempt += 1
                continue
            }

            let status = response.statusCode
            if (200..<300).contains(status) { return try Self.inflate(data) }
            let answer = (try? JSONDecoder().decode([String: JSONValue].self, from: Self.inflate(data))) ?? [:]
            let refusal = Refusal(status: status, reason: answer["reason"]?.stringValue ?? "http_\(status)",
                                  field: answer["field"]?.stringValue,
                                  message: answer["message"]?.stringValue
                                      ?? HTTPURLResponse.localizedString(forStatusCode: status))
            if status == 429 {
                let retryAfter = Self.retryAfter(response.value(forHTTPHeaderField: "Retry-After"))
                if attempt >= maxRetries { throw SafeSkyNetworkError.rateLimited(refusal, retryAfter: retryAfter) }
                try await Self.sleep(retryAfter ?? Self.backoff(attempt))
            } else if [502, 503, 504].contains(status) {
                if attempt >= maxRetries {
                    throw SafeSkyNetworkError.transport(
                        "\(method) \(path): \(status) \(refusal.reason) after \(maxRetries + 1) attempts")
                }
                try await Self.sleep(Self.backoff(attempt))
            } else {
                // Other refusals are final: retrying the same message would be refused again.
                throw SafeSkyNetworkError.refused(refusal)
            }
            attempt += 1
        }
    }

    static func inflate(_ data: Data) throws -> Data {
        // URLSession may already have decompressed the body while keeping the Content-Encoding header, so the
        // gzip magic bytes decide.
        guard Gzip.isGzip(data) else { return data }
        do {
            return try Gzip.decompress(data)
        } catch {
            throw SafeSkyNetworkError.transport("the gzipped answer of the API could not be read")
        }
    }

    static func retryAfter(_ value: String?) -> Double? {
        guard let value, let seconds = Double(value.trimmingCharacters(in: .whitespaces)), seconds.isFinite else {
            return nil
        }
        return min(max(seconds, 0), 300)
    }

    /// 1, 2, 4 seconds and so on, with jitter so that many devices do not retry together.
    static func backoff(_ attempt: Int) -> Double {
        Double(min(1 << min(attempt, 5), 30)) * (0.5 + Double.random(in: 0..<1) / 2)
    }

    static func sleep(_ seconds: Double) async throws {
        if seconds > 0 { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    }

    /// Errors that retrying will not fix.
    static func isPermanent(_ error: URLError) -> Bool {
        isCertificateError(error) || [.appTransportSecurityRequiresSecureConnection, .unsupportedURL, .badURL,
                                      .cancelled].contains(error.code)
    }

    static func isCertificateError(_ error: URLError) -> Bool {
        [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
         .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
         .secureConnectionFailed].contains(error.code)
    }

    static func transportError(_ what: String, _ error: URLError) -> SafeSkyNetworkError {
        if isCertificateError(error) {
            return .transport("\(what): the certificate of the API could not be verified "
                + "(\(error.localizedDescription)). Check that the date and time of the device are right, and "
                + "that no proxy or network filter intercepts HTTPS on this network.")
        }
        if error.code == .appTransportSecurityRequiresSecureConnection {
            return .transport("\(what): App Transport Security blocks plain HTTP. Use the https address of the "
                + "API, or allow the local address in the app's Info.plist for local tests only.")
        }
        return .transport("\(what): \(error.localizedDescription)")
    }

    /// The X-SS-Date format: ISO 8601 UTC with milliseconds, for example 2026-11-15T12:00:00.000Z.
    static func isoNow() -> String {
        var spec = timespec()
        clock_gettime(CLOCK_REALTIME, &spec)
        var seconds = spec.tv_sec
        var t = tm()
        gmtime_r(&seconds, &t)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", Int(t.tm_year) + 1900, Int(t.tm_mon) + 1,
                      Int(t.tm_mday), Int(t.tm_hour), Int(t.tm_min), Int(t.tm_sec), Int(spec.tv_nsec / 1_000_000))
    }

    /// A decimal for a query: the shortest form that reads back the same, with a decimal part ("4.0").
    static func decimal(_ x: Double) -> String { "\(x)" }

    /// The query string, parameters in the given order, empty values left out, values percent encoded except
    /// `,`, `.`, `-`, `_` and `~` (as the Python library writes them).
    private func query(_ params: [String: String?], order: [String]) -> String {
        order.compactMap { name -> String? in
            guard let value = params[name] ?? nil else { return nil }
            return name + "=" + Self.percentEncode(value)
        }.joined(separator: "&")
    }

    static func percentEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: ","), UInt8(ascii: "."), UInt8(ascii: "-"),
                 UInt8(ascii: "_"), UInt8(ascii: "~"):
                out.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// The base URL without a trailing slash and without a default port, and the host as signed (with a port
    /// only when it is not the default one, as the Host header is sent).
    static func normalise(_ address: String) throws -> (String, String) {
        var trimmed = address
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard var components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = components.host, !host.isEmpty else {
            throw SafeSkyNetworkError.invalidArgument("baseURL: an http or https address, for example "
                + "https://sandbox-api.safesky-network.com")
        }
        if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80) {
            components.port = nil
        }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let netloc = shownHost + (components.port.map { ":\($0)" } ?? "")
        var base = components.string ?? trimmed
        while base.hasSuffix("/") { base.removeLast() }
        return (base, netloc)
    }

    // MARK: UDP

    /// One send at a time on the flow. At most one position of an aircraft waits: a newer one for the same
    /// aircraft replaces it (the older returns `skipped`), so positions never pile up behind a slow link.
    /// Returns `false` when this send was replaced or the client was closed meanwhile.
    private func acquireUDP(for id: String) async -> Bool {
        if !udpBusy {
            udpBusy = true
            return true
        }
        if let older = udpWaiters.firstIndex(where: { $0.id == id }) {
            udpWaiters.remove(at: older).continuation.resume(returning: false)
        }
        return await withCheckedContinuation { udpWaiters.append((id, $0)) }
    }

    private func releaseUDP() {
        if udpWaiters.isEmpty {
            udpBusy = false
        } else {
            udpWaiters.removeFirst().continuation.resume(returning: true)  // the next send keeps the flow
        }
    }

    private func sendUDP(_ position: Position) async throws -> SendResult {
        let datagram = udpLayout == .binary
            ? try UDPCodec.binaryDatagram(apiKey: apiKey, udpKey: udpKey, position)
            : UDPCodec.textDatagram(apiKey: apiKey, udpKey: udpKey, position)
        guard await acquireUDP(for: position.id) else {
            return SendResult(accepted: nil, traffic: lastSent[position.id]?.traffic ?? [], transport: .udp,
                              skipped: true, link: linkStatus, advisories: lastSent[position.id]?.advisories ?? [])
        }
        defer { releaseUDP() }
        try ensureOpen()
        link.noteSend(at: clock())
        startPathMonitorIfNeeded()
        // A rebind the backoff now allows, or one a platform signal asked for, happens before the send.
        if link.rebindDue(at: clock()) {
            guard await rebind() else { return await unanswered() }
        }
        guard let channel = await openChannelIfNeeded() else { return await unanswered() }
        channel.drain()
        do {
            try await channel.send(datagram, timeout: linkOptions.sendTimeout)
        } catch let failure as UDPTransportFailure {
            switch failure {
            case .offline(let message):
                warn(message)
                return await unanswered()
            case .deadSocket(let message):
                // The socket itself is gone (iOS closed it in the background): a fresh one at once, outside the
                // backoff. This send counts as unanswered; the next one goes out on the new socket.
                warn(message)
                _ = await replaceChannel()
                return await unanswered(recover: false)
            case .other(let message):
                throw SafeSkyNetworkError.transport("UDP \(udpAddress.host):\(udpAddress.port): \(message)")
            }
        }
        var replies: [Int: UDPReply] = [:]
        var total: Int?
        let deadline = clock() &+ UInt64(max(udpReplyTimeout, 0) * 1e9)
        while total == nil || replies.count < total! {
            let now = clock()
            guard now < deadline else { break }
            guard let data = await channel.next(timeout: Double(deadline - now) / 1e9) else { break }
            guard let reply = try? UDPCodec.decodeReply(data) else { continue }  // not a reply: ignored
            if let refusal = reply.refusal {
                // A refusal is a reply: the link works. A revoked key is told apart for the app.
                changed(link.noteReply(at: clock(), keyRevoked: refusal.reason == "key_revoked"))
                throw SafeSkyNetworkError.refused(refusal)
            }
            replies[reply.index] = reply
            total = reply.total
        }
        if replies.isEmpty { return await unanswered() }
        changed(link.noteReply(at: clock()))
        // The datagrams keep an advisory among the items, told apart by its type: apart here, as over HTTPS.
        let apart = TrafficItem.apart(replies.keys.sorted().flatMap { replies[$0]!.items })
        return SendResult(accepted: true, traffic: apart.traffic, transport: .udp, link: linkStatus,
                          advisories: apart.advisories)
    }

    /// The outcome of a send that got no reply: counted, never an error. When this unanswered send is the one
    /// that makes the link lost (or the backoff has elapsed meanwhile), the socket is rebound right away, so the
    /// next position goes out on a fresh one without waiting for another send.
    private func unanswered(recover: Bool = true) async -> SendResult {
        changed(link.noteUnanswered(at: clock()))
        if recover, link.rebindDue(at: clock()) { _ = await rebind() }
        return SendResult(accepted: nil, traffic: [], transport: .udp, link: linkStatus)
    }

    /// A rebind decided by the supervisor: counted for the backoff, then the flow is replaced.
    private func rebind() async -> Bool {
        link.noteRebind(at: clock(), jitter: jitter(linkOptions.rebindJitter))
        return await replaceChannel()
    }

    /// Closes the flow (exactly once) and opens a new one: the host is resolved again, the local port is new.
    private func replaceChannel() async -> Bool {
        channel?.cancel()
        channel = nil
        return await openChannelIfNeeded() != nil
    }

    /// The current flow, or a new one when there is none or it broke. An open that fails or overruns the rebind
    /// limit leaves no flow: the send counts as unanswered and the next attempt follows the backoff.
    private func openChannelIfNeeded() async -> (any UDPTransport)? {
        if let channel, !channel.isBroken { return channel }
        channel?.cancel()
        channel = nil
        let fresh = transportFactory(udpAddress)
        fresh.setPathHint { [weak self] in
            Task { await self?.notifyNetworkChanged() }
        }
        do {
            try await fresh.start(timeout: linkOptions.rebindTimeout)
        } catch {
            fresh.cancel()
            warn((error as? UDPTransportFailure)?.message ?? "UDP: \(error)")
            return nil
        }
        channel = fresh
        return fresh
    }

    private func changed(_ state: LinkState?) {
        if let state { observer.stateChanged?(state) }
    }

    private func warn(_ message: String) {
        if link.shouldWarn(at: clock()) { observer.warning?(message) }
    }

    // MARK: the background diagnostic

    /// The warning of the background diagnostic: the app is in the background, nothing keeps it alive.
    public static let backgroundMessage = "The app is in the background without the location background mode: " +
        "iOS suspends it and the positions stop. Add location to UIBackgroundModes and keep a location session " +
        "running from take off to landing (README, What stays yours)."

    /// Whether the app's Info.plist declares the location background mode (`UIBackgroundModes` holding `location`).
    nonisolated static func bundleDeclaresLocationBackgroundMode() -> Bool {
        ((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]) ?? []).contains("location")
    }

    /// On iOS, follows the app into and out of the background through UIKit's notifications, once per client.
    private func watchApplicationStateIfNeeded() {
        #if os(iOS)
        guard linkOptions.warnsInBackground, applicationObservers == nil, !closed else { return }
        let center = NotificationCenter.default
        applicationObservers = NotificationObservers([
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                Task { await self.noteApplicationState(inBackground: true) }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                Task { await self.noteApplicationState(inBackground: false) }
            },
        ])
        #endif
    }

    /// Records the app's state; a return to the foreground arms the warning for the next stay in the background.
    func noteApplicationState(inBackground: Bool) {
        self.inBackground = inBackground
        if !inBackground { backgroundWarned = false }
    }

    /// One message per stay in the background without the location background mode, for the next position.
    private func backgroundWarning() -> String? {
        guard linkOptions.warnsInBackground, inBackground, !declaresLocationBackgroundMode, !backgroundWarned else { return nil }
        backgroundWarned = true
        return Self.backgroundMessage
    }

    /// The background scenarios of the tests script the state and the Info.plist here.
    func useBackgroundTestHooks(inBackground: Bool, declaresLocationBackgroundMode: Bool) {
        self.inBackground = inBackground
        self.declaresLocationBackgroundMode = declaresLocationBackgroundMode
        if !inBackground { backgroundWarned = false }
    }

    /// Watches the network path (Wi-Fi to cellular, a new cell, airplane mode off) and turns a change into
    /// ``notifyNetworkChanged()``. The first report only records the path; identical reports are ignored.
    private func startPathMonitorIfNeeded() {
        guard linkOptions.watchesNetworkPath, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status):"
                + path.availableInterfaces.map { "\($0.type)" }.joined(separator: ",")
            let satisfied = path.status == .satisfied
            Task { await self?.pathChanged(signature: signature, satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "com.safesky.network.path"))
        pathMonitor = monitor
    }

    private func pathChanged(signature: String, satisfied: Bool) {
        let previous = pathSignature
        pathSignature = signature
        guard let previous, previous != signature, satisfied else { return }
        notifyNetworkChanged()
    }
}

/// The tokens of block based notification observers, removed when the box goes: the client's deinit has no
/// isolated access to them, releasing the box is enough.
final class NotificationObservers: @unchecked Sendable {
    private let tokens: [NSObjectProtocol]
    init(_ tokens: [NSObjectProtocol]) { self.tokens = tokens }
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}
