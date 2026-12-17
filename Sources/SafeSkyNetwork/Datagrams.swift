// The datagram layer on its own, for an app that keeps its own UDP socket (API specification 5.2).

import CryptoKit
import Foundation

/// Signs and encodes positions, and reads replies, for an app that keeps its own UDP socket.
///
/// ``encode(_:)`` turns a position into the signed datagram the API expects, in the binary (`SSN2`) or text (`SSN1`)
/// layout; ``decode(_:)`` reads one reply datagram. The signing keys are derived once, here, from the API key, which
/// never travels. Send each datagram to `addresses.udp` and read the replies on the same socket.
///
/// What ``SafeSkyNetworkClient`` adds on top, and what an app that keeps its own socket then does itself: one position
/// per second at most per aircraft, the replies gathered when the traffic comes in several datagrams, and the link
/// supervision of the specification 4.8 (rebind the socket after five seconds without a reply, follow the network
/// changes, never switch to HTTPS in the air). Prefer the client unless the app already has that layer.
///
/// ```swift
/// let datagrams = try Datagrams(apiKey: apiKey)
/// connection.send(content: try datagrams.encode(position), completion: .contentProcessed { _ in })
/// let reply = try datagrams.decode(received)   // reply.traffic, reply.refusal
/// ```
public struct Datagrams: Sendable {
    /// The layout of the datagrams ``encode(_:)`` builds.
    public let layout: UDPLayout

    /// The key identifier carried in every datagram: never the key itself.
    public let kid: String

    /// The sandbox for a `ssn_test_` key, the production Network for a `ssn_live_` key.
    public let addresses: NetworkAddresses

    private let apiKey: String
    private let udpKey: SymmetricKey

    /// - Throws: ``SafeSkyNetworkError/invalidArgument(_:)`` for a key that is not a SafeSky Network API key.
    public init(apiKey: String, layout: UDPLayout = .binary) throws {
        guard apiKey.hasPrefix("ssn_test_") || apiKey.hasPrefix("ssn_live_") else {
            throw SafeSkyNetworkError.invalidArgument(
                "apiKey: a SafeSky Network API key starts with ssn_test_ or ssn_live_")
        }
        self.apiKey = apiKey
        self.layout = layout
        self.kid = SSHMAC.kid(apiKey)
        self.addresses = apiKey.hasPrefix("ssn_test_") ? .sandbox : .production
        self.udpKey = SSHMAC.deriveKey(apiKey, info: SSHMAC.infoUDP)
    }

    /// The signed datagram for `position`, in ``layout``. A position without `lastUpdate` is stamped with the current
    /// second.
    /// - Throws: ``SafeSkyNetworkError/invalidArgument(_:)`` for a position the library can tell is wrong (the API
    ///   checks everything again and answers with a refusal).
    public func encode(_ position: Position) throws -> Data {
        let p = position.stamped()
        try p.validate()
        return layout == .binary
            ? try UDPCodec.binaryDatagram(apiKey: apiKey, udpKey: udpKey, p)
            : UDPCodec.textDatagram(apiKey: apiKey, udpKey: udpKey, p)
    }

    /// One reply datagram, in either layout.
    /// - Throws: ``SafeSkyNetworkError/invalidArgument(_:)`` for a datagram that is not a reply of the API: ignore it
    ///   and keep reading.
    public func decode(_ datagram: Data) throws -> DatagramReply {
        guard let r = try? UDPCodec.decodeReply(datagram) else {
            throw SafeSkyNetworkError.invalidArgument("not a SafeSky Network API reply")
        }
        return DatagramReply(index: r.index, total: r.total, traffic: r.items, refusal: r.refusal)
    }
}

/// One reply datagram. The traffic around the position can take several datagrams: this one is part `index` of
/// `total` (both from 1), and the full picture is all `total` parts of the same reply. A `refusal` says why the API did
/// not take the position (`reason` is a stable key you can test in code); `traffic` is then empty. `traffic` keeps the
/// advisories among the aircraft (``TrafficItem/isAdvisory``), each with its radius in ``TrafficItem/advisory`` when
/// the reply carries it.
public struct DatagramReply: Hashable, Sendable {
    public var index: Int
    public var total: Int
    public var traffic: [TrafficItem]
    public var refusal: Refusal?

    public init(index: Int, total: Int, traffic: [TrafficItem], refusal: Refusal?) {
        self.index = index
        self.total = total
        self.traffic = traffic
        self.refusal = refusal
    }
}
