// Flies a demo circuit against the SafeSky Network API sandbox.
//
// A simulated aircraft takes off from a real airfield on the take off heading and climbs at 3 m/s to 400 m above
// the airfield, flies a local tour of four legs, joins a left hand circuit at 45 degrees (downwind, base, final),
// descends at 3 m/s, lands where it took off, sends its landing notice (GROUNDED for 10 seconds) and stops. Every
// turn is a rate one turn. Its positions follow the integration guide, publish only while you fly: nothing before
// take off, every position over UDP, nothing after the landing notice. Watch the track build up in the sandbox.
//
//     export SAFESKY_NETWORK_KEY=ssn_test_...
//     swift run DemoCircuit
//     swift run DemoCircuit --fault knots            # see the check catch a wrong unit
//
// The demo sends the call sign DEMO: the technical check of the Developer Portal scores its flights so you can read
// the check, and never lets them be used for a submission, which needs flights of your own integration (API
// specification 4.7 and 6.2). Every run takes real time: the API refuses old timestamps and more than one position
// a second per aircraft. The sandbox shows a copy of the traffic over Europe, so a flight in Europe sees other
// aircraft. The route is shared by the nine libraries (sdk/README.md) and by the portal's own synthetic flights.

import Foundation
import SafeSkyNetwork

let earthRadius = 6371000.0
let noticeSeconds = 10.0  // the landing notice: GROUNDED positions after the landing, then nothing
let climbRate = 3.0  // metres per second, up and down
let faults = ["knots", "feet", "fpm", "ellipsoid", "jump", "new-id"]
let callSign = "DEMO"  // marks a demo flight for the technical check: scored, never used for a submission

// The route in metres in the frame of the take off: f ahead along the take off heading, l to the left. Scaled as a
// whole to the time in the air; the turns between the legs are arcs. Shared by the nine libraries: change it
// everywhere or nowhere.
let route: [(f: Double, l: Double)] = [(0, 0), (2000, 0), (5500, -2500), (8000, 2500), (4500, 6000), (1500, 1500),
                                       (-1500, 1500), (-1500, 0), (0, 0)]
let turnRate = 3 * Double.pi / 180  // a rate one turn, radians per second

/// The point `distance` metres away from (lat, lng) on `bearing` degrees.
func destination(_ lat: Double, _ lng: Double, bearing: Double, distance: Double) -> (Double, Double) {
    let d = distance / earthRadius, b = bearing * .pi / 180, p1 = lat * .pi / 180, l1 = lng * .pi / 180
    let p2 = asin(sin(p1) * cos(d) + cos(p1) * sin(d) * cos(b))
    let l2 = l1 + atan2(sin(b) * sin(d) * cos(p1), cos(d) - sin(p1) * sin(p2))
    return (p2 * 180 / .pi, (l2 * 180 / .pi + 540).truncatingRemainder(dividingBy: 360) - 180)
}

/// Initial bearing from the first point to the second, degrees clockwise from true north.
func bearing(_ lat1: Double, _ lng1: Double, _ lat2: Double, _ lng2: Double) -> Double {
    let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180, dl = (lng2 - lng1) * .pi / 180
    let y = sin(dl) * cos(p2), x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
    return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
}

struct Options {
    var key = ProcessInfo.processInfo.environment["SAFESKY_NETWORK_KEY"]
    var lat = 50.56814
    var lng = 4.435219
    var elevation = 160.0
    var heading = 250.0
    var height = 400.0
    var speed = 30.0
    var minutes = 16.0
    var interval = 1.0
    var id = "demo-circuit-1"
    var type = "MOTORPLANE"
    var fault = ""
    var transport = "udp"
    var layout = "binary"
}

let usage = """
    usage: swift run DemoCircuit [--help] [--key KEY] [--lat LAT] [--lng LNG] [--elevation ELEVATION]
                                 [--heading HEADING] [--height HEIGHT] [--speed SPEED] [--minutes MINUTES]
                                 [--interval INTERVAL] [--id ID] [--type TYPE] [--fault FAULT]
                                 [--transport {udp,https}] [--layout {binary,text}]

    Fly a demo circuit against the SafeSky Network API sandbox: one complete flight from a real airfield,
    a local tour and a circuit. The technical check scores it as a demo flight, never used for a submission.

    options:
      --help                 show this help message and exit
      --key KEY              a sandbox key, ssn_test_... (default: SAFESKY_NETWORK_KEY)
      --lat LAT              airfield latitude, degrees (default: 50.56814, Baisy-Thy EBBY)
      --lng LNG              airfield longitude, degrees (default: 4.435219)
      --elevation ELEVATION  airfield elevation, metres AMSL (above mean sea level) (default: 160)
      --heading HEADING      take off and landing heading, degrees true (default: 250)
      --height HEIGHT        height of the tour above the airfield, metres (default: 400)
      --speed SPEED          ground speed in the air, metres per second (default: 30)
      --minutes MINUTES      time in the air, the route scaled to it (default: 16)
      --interval INTERVAL    seconds between two positions, 1 at least (default: 1)
      --id ID                your identifier for the aircraft (default: demo-circuit-1)
      --type TYPE            aircraft type, for example GLIDER or PARA_GLIDER (default: MOTORPLANE)
      --fault FAULT          reproduce one classic mistake: \(faults.joined(separator: ", "))
      --transport {udp,https}
                             udp, as an app on board sends; https for a desk test (default: udp)
      --layout {binary,text} UDP layout (default: binary)
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func parse(_ arguments: [String]) -> Options {
    var o = Options()
    var i = 0
    func value() -> String {
        i += 1
        guard i < arguments.count else { fail("\(arguments[i - 1]): a value is expected\n\n\(usage)") }
        return arguments[i]
    }
    func number() -> Double {
        let name = arguments[i]
        let text = value()
        guard let x = Double(text), x.isFinite else { fail("\(name): not a number: \(text)") }
        return x
    }
    while i < arguments.count {
        switch arguments[i] {
        case "-h", "--help":
            print(usage)
            exit(0)
        case "--key": o.key = value()
        case "--lat": o.lat = number()
        case "--lng": o.lng = number()
        case "--elevation": o.elevation = number()
        case "--heading": o.heading = number()
        case "--height": o.height = number()
        case "--speed": o.speed = number()
        case "--minutes": o.minutes = number()
        case "--interval": o.interval = number()
        case "--id": o.id = value()
        case "--type": o.type = value()
        case "--fault":
            o.fault = value()
            guard faults.contains(o.fault) else { fail("--fault: one of " + faults.joined(separator: ", ")) }
        case "--transport":
            o.transport = value()
            if o.transport == "auto" {
                fail("--transport auto is retired: an app on board publishes over UDP only (the default); "
                    + "https is for a desk test.")
            }
            guard ["udp", "https"].contains(o.transport) else { fail("--transport: udp or https") }
        case "--layout":
            o.layout = value()
            guard ["binary", "text"].contains(o.layout) else { fail("--layout: binary or text") }
        default:
            fail("unrecognised argument: \(arguments[i])\n\n\(usage)")
        }
        i += 1
    }
    return o
}

/// What the aircraft reports at one instant, before any fault.
struct Sample {
    var id: String
    var latitude: Double
    var longitude: Double
    var altitude: Double
    var groundSpeed: Double
    var course: Double
    var verticalRate: Double
    var status: FlightStatus
    var airborneSeconds: Double?
}

/// The route flown at `speed` for about `airborneSeconds`: its length and the point (f, l) at a distance along it.
struct Route {
    /// A straight segment from `from` along the unit vector `u`, or an arc of the turn radius around `centre`,
    /// from the angle `start`, turning left when `sign` is 1 and right when it is -1.
    enum Segment {
        case line(length: Double, from: (Double, Double), u: (Double, Double))
        case arc(length: Double, centre: (Double, Double), start: Double, sign: Double)

        var length: Double {
            switch self {
            case .line(let length, _, _), .arc(let length, _, _, _): return length
            }
        }
    }

    let segments: [Segment]
    let radius: Double
    let length: Double

    init(airborneSeconds: Double, speed: Double) {
        let legs = (1..<route.count).map { i -> (len: Double, u: (Double, Double)) in
            let df = route[i].f - route[i - 1].f, dl = route[i].l - route[i - 1].l, len = hypot(df, dl)
            return (len, (df / len, dl / len))
        }
        // The signed turn at each inner point, left positive.
        let turns = (1..<legs.count).map { i -> Double in
            let a = legs[i - 1].u, b = legs[i].u
            return atan2(a.0 * b.1 - a.1 * b.0, a.0 * b.0 + a.1 * b.1)
        }
        func half(_ i: Int) -> Double { i >= 0 && i < turns.count ? tan(abs(turns[i]) / 2) : 0 }
        let p = legs.reduce(0) { $0 + $1.len }
        let g = turns.reduce(0) { $0 + 2 * tan(abs($1) / 2) - abs($1) }
        let f = legs.indices.map { legs[$0].len / (half($0 - 1) + half($0)) }.min()!
        // Length at scale k with turns of radius R: k P - R G. A rate one turn when every leg holds its two turns,
        // otherwise the largest radius they hold.
        let want = airborneSeconds * speed, r0 = speed / turnRate
        var k = (want + r0 * g) / p, r = r0
        if r0 > k * f {
            k = want / (p - f * g)
            r = k * f
        }
        var segments: [Segment] = []
        var cursor = (0.0, 0.0)
        for (i, leg) in legs.enumerated() {
            let v = (route[i + 1].f * k, route[i + 1].l * k), a = leg.u, t = r * half(i)
            let t1 = (v.0 - a.0 * t, v.1 - a.1 * t)
            segments.append(.line(length: hypot(t1.0 - cursor.0, t1.1 - cursor.1), from: cursor, u: a))
            if i == turns.count { break }
            let d = turns[i], sign: Double = d > 0 ? 1 : d < 0 ? -1 : 0, b = legs[i + 1].u
            let c = (t1.0 - sign * a.1 * r, t1.1 + sign * a.0 * r)
            segments.append(.arc(length: r * abs(d), centre: c, start: atan2(t1.1 - c.1, t1.0 - c.0), sign: sign))
            cursor = (v.0 + b.0 * t, v.1 + b.1 * t)
        }
        self.segments = segments
        radius = r
        length = segments.reduce(0) { $0 + $1.length }
    }

    /// The point `distance` metres along the route.
    func at(_ distance: Double) -> (Double, Double) {
        var s = distance
        for (n, segment) in segments.enumerated() {
            if s <= segment.length || n == segments.count - 1 {
                switch segment {
                case .line(_, let from, let u):
                    return (from.0 + u.0 * s, from.1 + u.1 * s)
                case .arc(_, let c, let start, let sign):
                    let th = start + sign * s / radius
                    return (c.0 + radius * cos(th), c.1 + radius * sin(th))
                }
            }
            s -= segment.length
        }
        return (0, 0)
    }
}

/// The flight as a function of the time since the first position, in seconds. It takes off from the airfield, flies
/// the route and lands where it took off.
struct Circuit {
    let options: Options
    let route: Route
    let airborne: Double
    let climb: Double
    let total: Double

    init(_ o: Options) {
        options = o
        route = Route(airborneSeconds: o.minutes * 60, speed: o.speed)
        airborne = route.length / o.speed
        climb = o.height / climbRate
        // Nothing before take off: the first position is the first airborne one. After the landing, the landing notice.
        total = airborne + noticeSeconds
    }

    /// The point on the route `tau` seconds after take off.
    func at(_ tau: Double) -> (Double, Double) {
        let (f, l) = route.at(min(route.length, options.speed * tau))
        return destination(options.lat, options.lng, bearing: options.heading - atan2(l, f) * 180 / .pi,
                           distance: hypot(f, l))
    }

    func sample(_ t: Double) -> Sample {
        let o = options
        if t > airborne {
            return Sample(id: o.id, latitude: o.lat, longitude: o.lng, altitude: o.elevation, groundSpeed: 0,
                          course: 0, verticalRate: 0, status: .grounded, airborneSeconds: nil)
        }
        let tau = t
        let (lat, lng) = at(tau)
        // The course looks one second ahead, or one second back at the end of the route.
        let ((pLat, pLng), (nLat, nLng)) = tau + 1 <= airborne ? ((lat, lng), at(tau + 1)) : (at(tau - 1), (lat, lng))
        let altitude: Double, verticalRate: Double
        if tau < climb {
            altitude = o.elevation + climbRate * tau
            verticalRate = climbRate
        } else if tau > airborne - climb {
            altitude = o.elevation + climbRate * (airborne - tau)
            verticalRate = -climbRate
        } else {
            altitude = o.elevation + o.height
            verticalRate = 0
        }
        return Sample(id: o.id, latitude: lat, longitude: lng, altitude: altitude, groundSpeed: o.speed,
                      course: bearing(pLat, pLng, nLat, nLng), verticalRate: verticalRate, status: .airborne,
                      airborneSeconds: tau)
    }
}

/// One classic mistake, applied to what the aircraft reports (API specification 4.7).
func applyFault(_ fault: String, _ p: Sample, at t: Double, in circuit: Circuit) -> Sample {
    var out = p
    if fault == "knots" { out.groundSpeed *= 1.944 }
    if fault == "feet" { out.altitude *= 3.281 }
    if fault == "ellipsoid" { out.altitude += 45 }
    if fault == "fpm" { out.verticalRate *= 196.85 }
    if fault == "jump", let tau = p.airborneSeconds, tau > 0, Int(tau.rounded()) % 120 == 0 {
        (out.latitude, out.longitude) = destination(p.latitude, p.longitude, bearing: 90, distance: 2000)
    }
    // A device that regenerates its id halfway keeps the new one until it is switched off.
    if fault == "new-id", t > circuit.airborne / 2 { out.id = p.id + "-2" }
    return out
}

/// A number as Python's `:g` writes it for these values: 160, not 160.0.
func short(_ x: Double) -> String { x == x.rounded() && abs(x) < 1e15 ? String(Int(x)) : "\(x)" }

/// Rounded to one decimal.
func tenth(_ x: Double) -> Double { (x * 10).rounded() / 10 }

func clockTime() -> String {
    var now = time(nil)
    var t = tm()
    localtime_r(&now, &t)
    return String(format: "%02d:%02d:%02d", t.tm_hour, t.tm_min, t.tm_sec)
}

@main
struct DemoCircuit {
    static func main() async {
        let o = parse(Array(CommandLine.arguments.dropFirst()))
        guard let key = o.key, key.hasPrefix("ssn_test_") else {
            fail("Give a sandbox key (ssn_test_...) with --key or SAFESKY_NETWORK_KEY.")
        }
        guard o.speed > 0, o.minutes > 0 else { fail("--speed and --minutes: above 0.") }
        guard o.interval >= 1 else { fail("--interval: 1 second at least, the cadence the API accepts per aircraft.") }
        guard let type = AircraftType(rawValue: o.type) else {
            fail("--type: one of " + AircraftType.sendable.map(\.rawValue).joined(separator: ", "))
        }
        let transport: Transport = o.transport == "https" ? .https : .udp
        let layout: UDPLayout = o.layout == "text" ? .text : .binary

        let client: SafeSkyNetworkClient
        do {
            client = try SafeSkyNetworkClient(apiKey: key, transport: transport, udpLayout: layout)
        } catch {
            fail("\(error)")
        }
        let circuit = Circuit(o)
        let startedAt = Date().timeIntervalSince1970
        var sent = 0
        let over = o.transport.uppercased() + (o.transport != "https" ? " (\(o.layout))" : "")
        let withFault = o.fault.isEmpty ? "" : ", with the fault \"\(o.fault)\""
        print("Flying \(Int((circuit.airborne / 60).rounded())) minutes from \(short(o.lat)), \(short(o.lng)) "
            + "(\(short(o.elevation)) m) as \(o.id) over \(over)\(withFault).")
        var step = 0
        while true {
            let t = Double(step) * o.interval
            if t > circuit.total { break }
            let p = applyFault(o.fault, circuit.sample(t), at: t, in: circuit)
            let position = Position(id: p.id, latitude: p.latitude, longitude: p.longitude,
                                    altitude: p.altitude.rounded(), groundSpeed: tenth(p.groundSpeed),
                                    course: tenth(p.course), aircraftType: type, status: p.status,
                                    lastUpdate: Int(Date().timeIntervalSince1970),
                                    verticalRate: tenth(p.verticalRate), callSign: callSign)
            let result: SendResult
            do {
                result = try await client.sendPosition(position, transport: transport)
            } catch let error as SafeSkyNetworkError {
                if let refusal = error.refusal {
                    FileHandle.standardError.write(Data(
                        "Refused: \(refusal.reason) (\(refusal.field ?? "None")): \(refusal.message)\n".utf8))
                } else {
                    FileHandle.standardError.write(Data("\(error)\n".utf8))
                }
                await client.close()
                exit(1)
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                await client.close()
                exit(1)
            }
            sent += 1
            let nearest = result.traffic.filter { $0.distance != nil }.min { $0.distance! < $1.distance! }
            var state = result.accepted == nil
                ? "no answer (link \(result.link?.state.rawValue ?? "unknown"))"
                : "\(result.traffic.count) aircraft around"
            if let nearest, let distance = nearest.distance {
                state += ", nearest \(nearest.callSign ?? nearest.id) at "
                    + String(format: "%.1f km", Double(distance) / 1000)
            }
            let status = position.status.rawValue.lowercased().padding(toLength: 8, withPad: " ", startingAt: 0)
            print("\(clockTime()) \(status) \(String(format: "%.5f %.5f", position.latitude, position.longitude)) "
                + "\(Int(position.altitude)) m \(state)")
            // Stay on the planned clock, whatever a request took.
            let wait = startedAt + Double(step + 1) * o.interval - Date().timeIntervalSince1970
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            step += 1
        }
        await client.close()
        print("Landed after \(sent) positions, landing notice sent: "
            + "one complete flight, scored by the technical check as a demo flight.")
    }
}
