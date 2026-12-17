// Checks the library against the SafeSky Network API sandbox, one line per step.
//
//     swift run LiveCheck ssn_test_...
//     SAFESKY_NETWORK_KEY=ssn_test_... swift run LiveCheck
//
// Exits with a non zero status on anything unexpected.

import Foundation
import SafeSkyNetwork

let lang = "swift"
let callSign = "SDKTEST"

func pos(_ id: String, latitude: Double = 50.8798, altitude: Double = 450) -> Position {
    Position(id: id, latitude: latitude, longitude: 4.7005, altitude: altitude, groundSpeed: 42, course: 90,
             aircraftType: .motorplane, callSign: callSign)
}

final class Check {
    var failures = 0

    func line(_ ok: Bool, _ text: String) {
        print((ok ? "ok   " : "FAIL ") + text)
        if !ok { failures += 1 }
    }
}

func describe(_ error: Error) -> String {
    if let error = error as? SafeSkyNetworkError, let refusal = error.refusal {
        return "\(refusal.status) \(refusal.reason) (\(refusal.field ?? "no field")): \(refusal.message)"
    }
    return "\(error)"
}

@main
struct LiveCheck {
    static func main() async {
        let arguments = CommandLine.arguments.dropFirst()
        guard let key = arguments.first ?? ProcessInfo.processInfo.environment["SAFESKY_NETWORK_KEY"],
              key.hasPrefix("ssn_test_") else {
            FileHandle.standardError.write(Data(
                "Give a sandbox key (ssn_test_...) as the first argument or in SAFESKY_NETWORK_KEY.\n".utf8))
            exit(2)
        }
        let check = Check()
        let client: SafeSkyNetworkClient
        let text: SafeSkyNetworkClient
        do {
            client = try SafeSkyNetworkClient(apiKey: key)
            text = try SafeSkyNetworkClient(apiKey: key, udpLayout: .text)
        } catch {
            print("FAIL client: \(error)")
            exit(1)
        }

        do {
            let health = try await client.health()
            check.line(health["ok"]?.boolValue == true, "health: \(health)")
        } catch { check.line(false, "health: \(describe(error))") }

        do {
            let r = try await client.sendPosition(pos("\(lang)-udp-bin"))
            check.line(r.accepted == true, "udp binary: accepted \(String(describing: r.accepted)), "
                + "\(r.traffic.count) aircraft")
        } catch { check.line(false, "udp binary: \(describe(error))") }

        do {
            let r = try await text.sendPosition(pos("\(lang)-udp-txt", latitude: 50.8801))
            check.line(r.accepted == true, "udp text: accepted \(String(describing: r.accepted)), "
                + "\(r.traffic.count) aircraft")
        } catch { check.line(false, "udp text: \(describe(error))") }
        await text.close()

        do {
            let r = try await client.sendPosition(pos("\(lang)-https", latitude: 50.8805), transport: .https,
                                                  radius: 5000)
            let signs = r.traffic.prefix(5).map { $0.callSign ?? "-" }
            check.line(r.accepted == true, "https: accepted \(String(describing: r.accepted)), "
                + "\(r.traffic.count) aircraft; \(signs)")
        } catch { check.line(false, "https: \(describe(error))") }

        do {
            let fleet = [50.880, 50.881, 50.882].enumerated().map { pos("\(lang)-fleet-\($0.offset)", latitude: $0.element) }
            let b = try await client.sendPositions(fleet)
            check.line(b.acceptedCount == 3 && b.refused.isEmpty,
                       "batch: \(b.acceptedCount) accepted, \(b.refused.count) refused"
                       + (b.refused.isEmpty ? "" : " \(b.refused.map { "\($0.index) \($0.reason)" })"))
        } catch { check.line(false, "batch: \(describe(error))") }

        try? await Task.sleep(nanoseconds: 3_000_000_000)

        do {
            let t = try await client.traffic(around: Coordinate(latitude: 50.8798, longitude: 4.7005), radius: 3000)
            let ours = t.traffic.filter { $0.callSign == callSign }.count
            check.line(true, "traffic around: \(t.traffic.count) aircraft, \(callSign): \(ours), limits: \(t.limits)")
        } catch { check.line(false, "traffic around: \(describe(error))") }

        do {
            let box = try await client.traffic(inBox: BoundingBox(minLatitude: 50.5, minLongitude: 4.0,
                                                                  maxLatitude: 51.0, maxLongitude: 4.9))
            check.line(true, "box: \(box.traffic.count) aircraft")
        } catch { check.line(false, "box: \(describe(error))") }

        do {
            _ = try await client.sendPosition(pos("\(lang)-refused", altitude: 99999), transport: .https)
            check.line(false, "refusal over https: accepted, a refusal was expected")
        } catch let error as SafeSkyNetworkError where error.refusal != nil {
            check.line(error.reason == "units", "refusal over https: \(describe(error))")
        } catch { check.line(false, "refusal over https: \(describe(error))") }

        do {
            let r = try await client.sendPosition(pos("\(lang)-refused-udp", altitude: 20000))
            check.line(false, "refusal over udp: no refusal (accepted \(String(describing: r.accepted)))")
        } catch let error as SafeSkyNetworkError where error.refusal != nil {
            check.line(error.reason == "units", "refusal over udp: \(describe(error))")
        } catch { check.line(false, "refusal over udp: \(describe(error))") }

        await client.close()
        if check.failures > 0 {
            print("\(check.failures) unexpected result(s)")
            exit(1)
        }
        print("all checks passed")
    }
}
