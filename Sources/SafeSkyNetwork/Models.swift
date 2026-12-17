// The messages of the SafeSky Network API (API specification 4.2, 4.4 and 4.6).

import Foundation

/// The aircraft types of the SafeSky Network API, in the order of their frozen UDP codes (specification 5.2).
/// A code never changes meaning. ``isSendable`` tells the 16 types a client may send.
public enum AircraftType: String, CaseIterable, Codable, Sendable {
    case unknown = "UNKNOWN"
    case glider = "GLIDER"
    case paraGlider = "PARA_GLIDER"
    case handGlider = "HAND_GLIDER"
    case helicopter = "HELICOPTER"
    case uav = "UAV"
    case parachute = "PARACHUTE"
    case motorplane = "MOTORPLANE"
    case jet = "JET"
    case airship = "AIRSHIP"
    case balloon = "BALLOON"
    case gyrocopter = "GYROCOPTER"
    case flexWingTrikes = "FLEX_WING_TRIKES"
    case paraMotor = "PARA_MOTOR"
    case threeAxesLightPlane = "THREE_AXES_LIGHT_PLANE"
    case pav = "PAV"
    case military = "MILITARY"
    case staticObject = "STATIC_OBJECT"
    case slackline = "SLACKLINE"

    /// The frozen code of the UDP layouts: 0 for `UNKNOWN` to 18 for `SLACKLINE`.
    public var code: Int { AircraftType.allCases.firstIndex(of: self)! }

    /// The type with this UDP code, `UNKNOWN` for a code this version does not know.
    public init(code: Int) {
        self = (0..<AircraftType.allCases.count).contains(code) ? AircraftType.allCases[code] : .unknown
    }

    /// Whether a client may send this type. `MILITARY`, `STATIC_OBJECT` and `SLACKLINE` are refused; a drone sends
    /// its position with `UAV` like any other aircraft.
    public var isSendable: Bool { AircraftType.sendable.contains(self) }

    /// The types a client may send (specification 4.4).
    public static let sendable: [AircraftType] = [
        .unknown, .glider, .paraGlider, .handGlider, .helicopter, .uav, .parachute, .motorplane, .jet, .airship,
        .balloon, .gyrocopter, .flexWingTrikes, .paraMotor, .threeAxesLightPlane, .pav,
    ]
}

/// Whether the aircraft is in the air or on the ground.
public enum FlightStatus: String, Codable, Sendable {
    case airborne = "AIRBORNE"
    case grounded = "GROUNDED"
}

/// The transport of one message.
public enum Transport: String, Codable, Sendable {
    /// For devices in the air, on mobile networks. The default.
    case udp
    /// For servers.
    case https
}

/// The layout of a UDP datagram.
public enum UDPLayout: String, Codable, Sendable {
    /// `SSN2`, the smallest datagram. The default.
    case binary
    /// `SSN1`, readable, for debugging.
    case text
}

/// A point, in decimal degrees (WGS 84).
public struct Coordinate: Hashable, Codable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// A box, in decimal degrees, of any size.
public struct BoundingBox: Hashable, Codable, Sendable {
    public var minLatitude: Double
    public var minLongitude: Double
    public var maxLatitude: Double
    public var maxLongitude: Double

    public init(minLatitude: Double, minLongitude: Double, maxLatitude: Double, maxLongitude: Double) {
        self.minLatitude = minLatitude
        self.minLongitude = minLongitude
        self.maxLatitude = maxLatitude
        self.maxLongitude = maxLongitude
    }
}

/// One position of one aircraft.
///
/// Units: degrees for `latitude`, `longitude` and `course` (true), metres above mean sea level for `altitude`,
/// metres per second for `groundSpeed` and `verticalRate`, metres for the accuracies. `lastUpdate` is the time of
/// the fix in seconds since the epoch (UTC); left empty, it is set when the position is sent. `id` is your own
/// stable identifier for the aircraft, at most 20 characters, never personal data. `rfIDs` lists at most 3
/// identifiers the aircraft also transmits (ICAO address, FLARM ID, Remote ID).
public struct Position: Hashable, Codable, Sendable {
    public var id: String
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var groundSpeed: Double
    public var course: Double
    public var aircraftType: AircraftType
    public var status: FlightStatus
    public var lastUpdate: Int?
    public var verticalRate: Double?
    public var callSign: String?
    public var rfIDs: [String]?
    public var accuracy: Double?
    public var altitudeAccuracy: Double?

    public init(id: String, latitude: Double, longitude: Double, altitude: Double, groundSpeed: Double,
                course: Double, aircraftType: AircraftType, status: FlightStatus = .airborne, lastUpdate: Int? = nil,
                verticalRate: Double? = nil, callSign: String? = nil, rfIDs: [String]? = nil,
                accuracy: Double? = nil, altitudeAccuracy: Double? = nil) {
        self.id = id
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.groundSpeed = groundSpeed
        self.course = course
        self.aircraftType = aircraftType
        self.status = status
        self.lastUpdate = lastUpdate
        self.verticalRate = verticalRate
        self.callSign = callSign
        self.rfIDs = rfIDs
        self.accuracy = accuracy
        self.altitudeAccuracy = altitudeAccuracy
    }

    enum CodingKeys: String, CodingKey {
        case id, latitude, longitude, altitude, course, status, accuracy
        case groundSpeed = "ground_speed"
        case aircraftType = "aircraft_type"
        case lastUpdate = "last_update"
        case verticalRate = "vertical_rate"
        case callSign = "call_sign"
        case rfIDs = "rf_ids"
        case altitudeAccuracy = "altitude_accuracy"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  latitude: try c.decode(Double.self, forKey: .latitude),
                  longitude: try c.decode(Double.self, forKey: .longitude),
                  altitude: try c.decode(Double.self, forKey: .altitude),
                  groundSpeed: try c.decode(Double.self, forKey: .groundSpeed),
                  course: try c.decode(Double.self, forKey: .course),
                  aircraftType: try c.decode(AircraftType.self, forKey: .aircraftType),
                  status: try c.decodeIfPresent(FlightStatus.self, forKey: .status) ?? .airborne,
                  lastUpdate: try c.decodeIfPresent(Int.self, forKey: .lastUpdate),
                  verticalRate: try c.decodeIfPresent(Double.self, forKey: .verticalRate),
                  callSign: try c.decodeIfPresent(String.self, forKey: .callSign),
                  rfIDs: try c.decodeIfPresent([String].self, forKey: .rfIDs),
                  accuracy: try c.decodeIfPresent(Double.self, forKey: .accuracy),
                  altitudeAccuracy: try c.decodeIfPresent(Double.self, forKey: .altitudeAccuracy))
    }

    /// This position with `lastUpdate` set to now (whole seconds) when it was left empty.
    public func stamped() -> Position {
        if lastUpdate != nil { return self }
        var copy = self
        copy.lastUpdate = Int(Date().timeIntervalSince1970)
        return copy
    }

    /// Checks what the library can check before sending. The API checks everything again.
    /// - Throws: ``SafeSkyNetworkError/invalidArgument(_:)``.
    public func validate() throws {
        let idBytes = Array(id.utf8)
        if idBytes.isEmpty || idBytes.count > 20 || idBytes.contains(where: { $0 < 0x21 || $0 > 0x7E }) {
            throw SafeSkyNetworkError.invalidArgument("id: 1 to 20 printable ASCII characters without spaces")
        }
        if !(-90...90).contains(latitude) || !(-180...180).contains(longitude) {
            throw SafeSkyNetworkError.invalidArgument("latitude or longitude out of range")
        }
        if !aircraftType.isSendable {
            throw SafeSkyNetworkError.invalidArgument(
                "aircraftType: one of " + AircraftType.sendable.map(\.rawValue).joined(separator: ", "))
        }
        if let rfIDs, rfIDs.count > 3 {
            throw SafeSkyNetworkError.invalidArgument("rfIDs: at most 3")
        }
        if let callSign, callSign.utf8.contains(where: { $0 > 0x7F }) {
            throw SafeSkyNetworkError.invalidArgument("callSign: ASCII characters only")
        }
    }

    /// The JSON object sent over HTTPS, compact, keys in the documented order, optional fields left out.
    func jsonText() -> String {
        var fields: [(String, String)] = [
            ("id", JSONText.string(id)), ("latitude", JSONText.number(latitude)),
            ("longitude", JSONText.number(longitude)), ("altitude", JSONText.number(altitude)),
            ("last_update", lastUpdate.map(String.init) ?? "null"), ("ground_speed", JSONText.number(groundSpeed)),
            ("course", JSONText.number(course)), ("aircraft_type", JSONText.string(aircraftType.rawValue)),
            ("status", JSONText.string(status.rawValue)),
        ]
        if let verticalRate { fields.append(("vertical_rate", JSONText.number(verticalRate))) }
        if let callSign { fields.append(("call_sign", JSONText.string(callSign))) }
        if let rfIDs { fields.append(("rf_ids", JSONText.array(rfIDs.map(JSONText.string)))) }
        if let accuracy { fields.append(("accuracy", JSONText.number(accuracy))) }
        if let altitudeAccuracy { fields.append(("altitude_accuracy", JSONText.number(altitudeAccuracy))) }
        return JSONText.object(fields)
    }
}

/// What an advisory announces (specification 4.9): an activity in an area, most often a drone operation, rather
/// than an aircraft in flight. `radius` is in metres from the centre and always holds the whole area, so it is the
/// safe side when you draw a circle only. `remarks` is free text from the operator, for display. `area` is the
/// outline as the API wrote it, a GeoJSON geometry object (`type` and `coordinates`, a `Polygon` or a
/// `MultiPolygon`) kept as a ``JSONValue``, `nil` for an area around a point. Over HTTPS an advisory carries all
/// three; over UDP, the radius only, when the reply carries it (never the remarks or the area).
public struct Advisory: Hashable, Codable, Sendable {
    public var radius: Int?
    public var remarks: String?
    public var area: JSONValue?

    public init(radius: Int? = nil, remarks: String? = nil, area: JSONValue? = nil) {
        self.radius = radius
        self.remarks = remarks
        self.area = area
    }

    enum CodingKeys: String, CodingKey { case radius, remarks, area }

    /// Reads the `advisory` object leniently: the radius may come as an integer or a decimal.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let radius = try c.decodeIfPresent(Double.self, forKey: .radius)
        let area = try c.decodeIfPresent(JSONValue.self, forKey: .area)
        self.init(radius: radius.flatMap { $0.isFinite ? Int(exactly: $0.rounded()) : nil },
                  remarks: try c.decodeIfPresent(String.self, forKey: .remarks),
                  area: area?.isNull == true ? nil : area)
    }
}

/// One item of the traffic around you: an aircraft, or an advisory (an activity announced in an area, told apart
/// by a `transponderType` of `ADVISORY` and carrying its `advisory`; the client keeps them in a list of their
/// own). `id` is the identifier the Network shows, never the sender's own `id`. `distance` is in metres from the
/// point you asked about (absent for an area query). `advisory` is `nil` for an aircraft. For an advisory that came
/// over UDP it holds the radius only, when the reply carries it, and is `nil` otherwise.
public struct TrafficItem: Hashable, Codable, Sendable {
    public var id: String
    public var latitude: Double
    public var longitude: Double
    public var altitude: Int?
    public var lastUpdate: Int
    public var groundSpeed: Double?
    public var course: Double?
    public var aircraftType: AircraftType
    public var status: FlightStatus
    public var verticalRate: Double?
    public var callSign: String?
    public var transponderType: String?
    public var distance: Int?
    public var advisory: Advisory?

    /// Whether this item is an advisory rather than an aircraft: `transponderType` is `ADVISORY`.
    public var isAdvisory: Bool { transponderType?.uppercased() == "ADVISORY" }

    public init(id: String, latitude: Double, longitude: Double, altitude: Int?, lastUpdate: Int,
                groundSpeed: Double?, course: Double?, aircraftType: AircraftType, status: FlightStatus,
                verticalRate: Double? = nil, callSign: String? = nil, transponderType: String? = nil,
                distance: Int? = nil, advisory: Advisory? = nil) {
        self.id = id
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.lastUpdate = lastUpdate
        self.groundSpeed = groundSpeed
        self.course = course
        self.aircraftType = aircraftType
        self.status = status
        self.verticalRate = verticalRate
        self.callSign = callSign
        self.transponderType = transponderType
        self.distance = distance
        self.advisory = advisory
    }

    enum CodingKeys: String, CodingKey {
        case id, latitude, longitude, altitude, course, status, distance, advisory
        case lastUpdate = "last_update"
        case groundSpeed = "ground_speed"
        case aircraftType = "aircraft_type"
        case verticalRate = "vertical_rate"
        case callSign = "call_sign"
        case transponderType = "transponder_type"
    }

    /// Reads an item leniently: an unknown type is `UNKNOWN`, an unknown status `AIRBORNE`, and whole numbers may
    /// come as integers or decimals.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func integer(_ key: CodingKeys) throws -> Int? {
            guard let value = try c.decodeIfPresent(Double.self, forKey: key), value.isFinite else { return nil }
            return Int(exactly: value.rounded())
        }
        let type = try c.decodeIfPresent(String.self, forKey: .aircraftType).flatMap(AircraftType.init(rawValue:))
        let status = try c.decodeIfPresent(String.self, forKey: .status).flatMap(FlightStatus.init(rawValue:))
        self.init(id: try c.decode(String.self, forKey: .id),
                  latitude: try c.decode(Double.self, forKey: .latitude),
                  longitude: try c.decode(Double.self, forKey: .longitude),
                  altitude: try integer(.altitude),
                  lastUpdate: try integer(.lastUpdate) ?? 0,
                  groundSpeed: try c.decodeIfPresent(Double.self, forKey: .groundSpeed),
                  course: try c.decodeIfPresent(Double.self, forKey: .course),
                  aircraftType: type ?? .unknown,
                  status: status ?? .airborne,
                  verticalRate: try c.decodeIfPresent(Double.self, forKey: .verticalRate),
                  callSign: try c.decodeIfPresent(String.self, forKey: .callSign),
                  transponderType: try c.decodeIfPresent(String.self, forKey: .transponderType),
                  distance: try integer(.distance),
                  advisory: try c.decodeIfPresent(Advisory.self, forKey: .advisory))
    }

    /// Advisories apart (specification 12.4): every item of `traffic` whose transponder type is `ADVISORY` joins
    /// `advisories`, so an answer in the old shape (advisories among the aircraft) and a UDP reply give the same
    /// two lists as the current HTTPS answer.
    static func apart(_ traffic: [TrafficItem], _ advisories: [TrafficItem] = [])
        -> (traffic: [TrafficItem], advisories: [TrafficItem]) {
        var aircraft: [TrafficItem] = []
        var found = advisories
        for item in traffic {
            if item.isAdvisory { found.append(item) } else { aircraft.append(item) }
        }
        return (aircraft, found)
    }
}

/// Why the API refused a message: `reason` is a stable key (specification 4.6), `field` names the offending field
/// when there is one, `message` explains it in plain words.
public struct Refusal: Hashable, Codable, Sendable {
    public var status: Int
    public var reason: String
    public var field: String?
    public var message: String

    public init(status: Int, reason: String, field: String?, message: String) {
        self.status = status
        self.reason = reason
        self.field = field
        self.message = message
    }
}

/// One position of a batch that the API refused, with its `index` in the list you sent.
public struct RefusedPosition: Hashable, Codable, Sendable {
    public var index: Int
    public var id: String?
    public var reason: String
    public var field: String?
    public var message: String

    public init(index: Int, id: String?, reason: String, field: String?, message: String) {
        self.index = index
        self.id = id
        self.reason = reason
        self.field = field
        self.message = message
    }

    enum CodingKeys: String, CodingKey { case index, id, reason, field, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(index: try c.decodeIfPresent(Int.self, forKey: .index) ?? 0,
                  id: try c.decodeIfPresent(String.self, forKey: .id),
                  reason: try c.decodeIfPresent(String.self, forKey: .reason) ?? "",
                  field: try c.decodeIfPresent(String.self, forKey: .field),
                  message: try c.decodeIfPresent(String.self, forKey: .message) ?? "")
    }
}

/// The outcome of ``SafeSkyNetworkClient/sendPosition(_:transport:radius:altitudeDelta:)``.
///
/// `accepted` is `true` when the API took the position, `nil` when no answer came back over UDP (the datagram or
/// its reply was lost, or the API dropped a position sent too fast). `skipped` is `true` when the library did not
/// send at all because the same aircraft was sent less than `minInterval` ago, or a newer position of the same
/// aircraft replaced this one while it waited; `traffic` and `advisories` then repeat the last ones received for
/// it. `link` is the UDP link as the client sees it after this send (`nil` over HTTPS).
///
/// `traffic` holds aircraft only, nearest first. `advisories` holds the advisories around the position (activities
/// announced in an area, most often drone operations, specification 4.9), nearest first, empty when there is none:
/// over HTTPS with their ``TrafficItem/advisory``, over UDP with its radius only when the reply carries it, whichever
/// way the answer came.
public struct SendResult: Hashable, Sendable {
    public var accepted: Bool?
    public var traffic: [TrafficItem]
    public var transport: Transport
    public var skipped: Bool
    public var link: LinkStatus?
    public var advisories: [TrafficItem]

    public init(accepted: Bool?, traffic: [TrafficItem] = [], transport: Transport = .udp, skipped: Bool = false,
                link: LinkStatus? = nil, advisories: [TrafficItem] = []) {
        self.accepted = accepted
        self.traffic = traffic
        self.transport = transport
        self.skipped = skipped
        self.link = link
        self.advisories = advisories
    }
}

/// The outcome of ``SafeSkyNetworkClient/sendPositions(_:)``: how many positions were kept, and the refused ones
/// with their index in the list you sent.
public struct BatchResult: Hashable, Sendable {
    public var acceptedCount: Int
    public var refused: [RefusedPosition]

    public init(acceptedCount: Int, refused: [RefusedPosition] = []) {
        self.acceptedCount = acceptedCount
        self.refused = refused
    }
}

/// The outcome of a traffic query: the aircraft (`traffic`), the advisories around the point or in the box
/// (`advisories`, activities announced in an area, with their ``TrafficItem/advisory``; empty when there is none),
/// and the limits the API applied.
public struct TrafficResult: Hashable, Sendable {
    public var traffic: [TrafficItem]
    public var limits: [String: JSONValue]
    public var advisories: [TrafficItem]

    public init(traffic: [TrafficItem], limits: [String: JSONValue] = [:], advisories: [TrafficItem] = []) {
        self.traffic = traffic
        self.limits = limits
        self.advisories = advisories
    }
}

/// Where a UDP datagram goes.
public struct UDPAddress: Hashable, Sendable {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

/// The addresses of one SafeSky Network (specification 8.2 and 8.3). The prefix of the key picks one.
public struct NetworkAddresses: Hashable, Sendable {
    public var baseURL: String
    public var udp: UDPAddress

    public init(baseURL: String, udp: UDPAddress) {
        self.baseURL = baseURL
        self.udp = udp
    }

    /// For keys that start with `ssn_test_`.
    public static let sandbox = NetworkAddresses(
        baseURL: "https://sandbox-api.safesky-network.com",
        udp: UDPAddress(host: "sandbox-udp.safesky-network.com", port: 52100))

    /// For keys that start with `ssn_live_`.
    public static let production = NetworkAddresses(
        baseURL: "https://api.safesky-network.com",
        udp: UDPAddress(host: "udp.safesky-network.com", port: 52100))
}
