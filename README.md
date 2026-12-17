# SafeSky Network API for Swift

Connect what you build to the SafeSky Network: send the position of an aircraft and receive the traffic around it.

The library is a full client. It signs every message, waits when the API asks it to, retries what is worth retrying, sends at most one position per second per aircraft and puts together replies cut into several datagrams. An integration built on it behaves the way the technical check of the SafeSky Network Developer Portal expects.

It is a Swift package for iOS 15, macOS 12, watchOS 8 and tvOS 15 or later, built with Swift 5.9 or later. It uses Apple's frameworks only (Foundation, CryptoKit and Network) and nothing else, and it is clean under strict concurrency checking.

## Install

In Xcode, choose File, then Add Package Dependencies, and enter `https://github.com/safesky-app/safesky-network-swift`. In a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/safesky-app/safesky-network-swift.git", from: "0.3.1"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "SafeSkyNetwork", package: "safesky-network-swift"),
    ]),
]
```

## Your first position

Create an app and a sandbox key in the SafeSky Network Developer Portal, then:

```swift
import SafeSkyNetwork

let client = try SafeSkyNetworkClient(apiKey: "ssn_test_...")
let result = try await client.sendPosition(Position(
    id: "my-aircraft-1",        // your own identifier for this aircraft, never a name or an email
    latitude: 50.6943,
    longitude: 4.3907,
    altitude: 450,              // metres AMSL (above mean sea level)
    groundSpeed: 42,            // metres per second
    course: 270,                // degrees, true
    aircraftType: .motorplane
))
for aircraft in result.traffic {
    print(aircraft.id, aircraft.aircraftType, aircraft.distance ?? 0, "m")
}
await client.close()
```

A key that starts with `ssn_test_` reaches the sandbox, which shows a copy of the live traffic over Europe. A key that starts with `ssn_live_` reaches the live SafeSky Network. The library picks the address from the key.

`SafeSkyNetworkClient` is an actor: create one per key, share it across your app, and call it from any task.

## Fly a demo circuit

```
export SAFESKY_NETWORK_KEY=ssn_test_...
swift run DemoCircuit
```

A simulated aircraft takes off from a real airfield (Baisy-Thy, Belgium), climbs at 3 m/s to 400 m, flies a local tour, joins the circuit, lands where it took off and sends its landing notice: 16 minutes in the air, and you see its track build up in the sandbox. It publishes as an app on board does, only while it flies: nothing before take off, `AIRBORNE` positions over UDP every second, then 10 seconds of `GROUNDED` positions after the landing, then nothing. A run takes real time: the API refuses old timestamps and more than one position a second per aircraft.

The demo sends the call sign `DEMO`. The technical check scores its flight so you can read the check, and lists it as a demo flight: a submission needs flights of your own integration.

Add `--fault knots` (or `feet`, `fpm`, `ellipsoid`, `jump`, `new-id`) to reproduce one classic mistake and watch the check name it. Other options: `--lat`, `--lng`, `--elevation` (another airfield), `--heading` (take off and landing), `--height`, `--speed`, `--minutes`, `--interval`, `--id`, `--type`, `--transport udp|https` (`https` for a desk test), `--layout binary|text` (`swift run DemoCircuit --help` lists them all).

## Two transports

| | UDP (default) | HTTPS |
| --- | --- | --- |
| For | An app or a device on board, from take off to its landing notice, on mobile networks | Servers that track aircraft, and reading traffic: a map, a display, an app on the ground |
| Calls | `sendPosition` | `sendPosition`, `sendPositions`, `traffic(around:)`, `traffic(inBox:)` |
| Message size | About 80 bytes (binary layout) | A few hundred bytes plus headers |
| No answer | Not an error: `accepted` is `nil` and the next position follows | Retried, then `SafeSkyNetworkError.transport` |

```swift
let client = try SafeSkyNetworkClient(apiKey: key)                       // UDP, binary layout
let client = try SafeSkyNetworkClient(apiKey: key, udpLayout: .text)     // UDP, readable layout, for debugging
let client = try SafeSkyNetworkClient(apiKey: key, transport: .https)    // HTTPS for every sendPosition
try await client.sendPosition(position, transport: .https, radius: 10000)  // one call over HTTPS
```

## In the air

In flight the link is cellular and unstable, and it rarely fails cleanly: the phone stays "connected" while datagrams are lost, the operator drops the port mapping, iOS closes a socket in the background. The client keeps the UDP link alive on its own, the way the SafeSky app does, so your code only sends positions and reads a state.

* **A reply is the only proof the link works.** Five seconds without a reply rebind the socket: it is closed, the host is resolved again, a new local port is bound. The next rebinds are spaced 5, 10, 20, then 30 seconds apart (plus up to one second of jitter), until a reply comes back. A socket iOS has closed is replaced at once.
* **No answer is never an error.** `sendPosition` returns within the send and reply limits with `accepted == nil`, and the next position follows. Offline errors (no route, no network) are counted, not thrown. Only a refusal by the API, or an error that is not a network condition, throws.
* **The network path is watched.** When the path changes (Wi-Fi to cellular, a new cell, airplane mode off) or the flow becomes viable again, the next send rebinds first. You can also tell the client yourself with `notifyNetworkChanged()` when you have a better signal than the system's.
* **Positions never pile up.** One send at a time; a newer position of the same aircraft replaces one still waiting (the older returns `skipped`).
* **No fallback to HTTPS.** In the air HTTPS carries too much overhead and times out most of the time. HTTPS stays for the ground, servers, batches and area queries.

Read the state from the result of each send, or from the client, and show it to the pilot:

```swift
let result = try await client.sendPosition(position)
switch result.link?.state {
case .connected: showSafeSky(online: true)
case .degraded, .lost, .connecting: showSafeSky(online: false)   // the client is recovering
case .keyRevoked: askToReplaceTheKey()                            // the link works, the key does not
case .none: break                                                 // an HTTPS send
}

await client.setLinkObserver(LinkObserver(
    stateChanged: { state in Task { @MainActor in badge.update(state) } },
    warning: { message in logger.warning(message) }))             // at most one per 30 s
```

`LinkState` is `connecting` (no reply yet), `connected`, `degraded` (unanswered sends, under five seconds of silence), `lost` (five seconds without a reply, recovering) or `keyRevoked`. `LinkStatus` adds `unansweredSends`, `rebinds` since the last reply and `secondsSinceLastReply`. The parameters are those of the API specification (section 4.8) and can be changed with `linkSupervision:` at creation; keep the defaults unless you have a reason.

Errors of the Network framework are classified as the specification asks: offline (ENETUNREACH, ENETDOWN, EHOSTUNREACH, EHOSTDOWN, EADDRNOTAVAIL, ECONNREFUSED, ECONNRESET, EPERM, ETIMEDOUT, EAGAIN and DNS failures) is quiet and counted; dead socket (EBADF, ENOTCONN, EPIPE, ECANCELED, ENOTSOCK, a cancelled flow) is replaced at once; anything else throws `SafeSkyNetworkError.transport`.

## On iOS

* **Altitude.** The API wants metres AMSL (above mean sea level), and `CLLocation.altitude` already is: send it as it is. `CLLocation.ellipsoidalAltitude` is above the WGS 84 ellipsoid, not mean sea level: do not send it as `altitude`. `speed` (metres per second), `course` (degrees, true), `horizontalAccuracy` and `verticalAccuracy` map to `groundSpeed`, `course`, `accuracy` and `altitudeAccuracy`. Core Location gives a negative `speed` or `course` when it does not know them, and the API needs 0 or more: never send a negative value.
* **UDP needs no entitlement.** The Network framework sends UDP to the SafeSky Network without any special entitlement or permission prompt. A sandboxed macOS app needs the outgoing connections entitlement (`com.apple.security.network.client`), as for any network access. On watchOS, Apple allows UDP only in a few situations: use `transport: .https` there.
* **The key.** Keep the key out of the app bundle where possible: anyone can unpack an app and read what it carries. Deliver the key from your own server after the user signs in and keep it in the Keychain, or send positions from your server over HTTPS. If a key leaks, replace it in the portal: rotate the sandbox key, or revoke a production key and create another one.
* **A receiver's Wi-Fi.** When the iPhone is joined to the Wi-Fi of a traffic receiver (an ADS-B or FLARM receiver, an Aero-Tracker) that has no internet, iOS routes the datagrams over cellular on its own, and the path monitor follows. Nothing to do, unlike Android.

### What stays yours

The client keeps the UDP link alive the way the SafeSky app does, and on iOS it watches the network itself. These things no library can do for an app, and the SafeSky app does them itself:

1. **Keep the app alive in flight.** An app that sends positions while it is in the background needs the location background mode (`UIBackgroundModes` with `location`) and a running location session, as any app that follows a flight. Without it iOS suspends the app within seconds, and no socket logic can get around that. When iOS closes the socket of a backgrounded app anyway, the client replaces it at the next send. The client tells you when the mode is missing: one warning per stay in the background, through the link observer (`LinkSupervisionOptions.warnsInBackground` to turn it off).
2. **Keep sending.** The client recovers at the pace of your sends: it rebinds when a send goes unanswered, never from a timer. Send a position at every fix while airborne, about once a second (the client enforces at most one per second per aircraft), and recovery follows.
3. **Show the state to the pilot.** Read `LinkState` from each result or from a `LinkObserver` and show a small badge: connected, lost, or key refused. A pilot who knows the link is lost looks out more; one who believes it works trusts an empty map.
4. **Call the client from a task, not the main actor's critical path.** Every call awaits the network; the observer's closures arrive off the main actor, so hop to it (`Task { @MainActor in ... }`) to touch the UI. One client for the whole app, closed when the flight ends.

Tips: test the recovery once during a sandbox flight by switching airplane mode on and off, and watch the state go lost, then connected within a few seconds of the network coming back; the client logs its offline warnings at most once per 30 seconds, through the `warning` closure of your observer.

#### The location background mode, in short

What point 1 asks for: the two Info.plist entries, then a location manager that keeps updating in the background. The blue indicator tells the pilot that your app follows the flight in the background; keep the session running until landing, since iOS suspends the app as soon as it stops.

```xml
<key>UIBackgroundModes</key>
<array><string>location</string></array>
<key>NSLocationWhenInUseUsageDescription</key>
<string>Your position is shared with the SafeSky Network while you fly.</string>
```

```swift
let manager = CLLocationManager()
manager.requestWhenInUseAuthorization()
manager.allowsBackgroundLocationUpdates = true
manager.pausesLocationUpdatesAutomatically = false
manager.showsBackgroundLocationIndicator = true
manager.startUpdatingLocation()        // at take off; stopUpdatingLocation() at landing
```

## Your own socket

If your app already keeps its own UDP connection, or you would rather write the socket handling yourself, use `Datagrams`: it builds the signed datagram of a position and reads the replies, exactly as the client does, so you never write the SS-HMAC signing or the layouts yourself. It is tested against the shared test vectors in both layouts.

```swift
let datagrams = try Datagrams(apiKey: apiKey)              // .binary by default, .text to read them
let address = datagrams.addresses.udp                      // the sandbox for ssn_test_, production for ssn_live_
let connection = NWConnection(host: NWEndpoint.Host(address.host),
                              port: NWEndpoint.Port(rawValue: address.port)!, using: .udp)
connection.start(queue: queue)

connection.send(content: try datagrams.encode(position),  // stamps lastUpdate when empty, checks the position
                completion: .contentProcessed { _ in })

connection.receiveMessage { data, _, _, _ in               // on the same connection the position left from
    guard let data, let reply = try? datagrams.decode(data) else { return }
    if let refusal = reply.refusal { log("refused: \(refusal.reason) \(refusal.field ?? "")") }
    show(reply.traffic)                                    // part reply.index of reply.total
}
```

`encode(_:)` throws `SafeSkyNetworkError.invalidArgument` for a position the library can tell is wrong; `decode(_:)` throws it for a datagram that is not a reply of the API, which you ignore. The traffic around a position can come in several datagrams: `index` and `total` (both from 1) say which part each one is. `traffic` keeps the advisories among the aircraft (`isAdvisory`), each with its `radius` in `advisory` when the reply carries it.

What you then do yourself, and what `SafeSkyNetworkClient` does for you, after the SafeSky app:

* **One position per second at most per aircraft**, and never a queue: a newer position replaces one not yet sent.
* **Read the replies on the connection you sent from.** A reply is the only proof the link works.
* **Rebind after five seconds without a reply**: cancel the connection, resolve the host again, open a new one on a new local port. Space the next rebinds 5, 10, 20, then 30 seconds apart until a reply comes back, and rebind at once when the path changes, a better path appears or the connection fails.
* **No fallback to HTTPS in the air.**

The rules are in the API specification (section 4.8) and on the documentation pages UDP and Authentication. Prefer the client unless your app already has that layer.

## Reference

### `SafeSkyNetworkClient(apiKey:...)`

| Option | Default | Meaning |
| --- | --- | --- |
| `transport` | `.udp` | `.udp` or `.https`, used by `sendPosition` |
| `udpLayout` | `.binary` | `.binary` (smallest) or `.text` (readable) |
| `baseURL` | from the key | HTTPS address, for example `http://localhost:8090` for a local API |
| `udpAddress` | from the key | UDP address, a `UDPAddress(host:port:)` |
| `timeout` | `10` | Seconds to wait for an HTTPS answer |
| `udpReplyTimeout` | `1.5` | Seconds to wait for the UDP replies |
| `maxRetries` | `3` | Retries after a 429, a 502, 503 or 504, or a network error |
| `minInterval` | `1` | Seconds between two positions of the same aircraft |
| `linkSupervision` | `.default` | A `LinkSupervisionOptions`: silence before a rebind (5 s), rebind intervals (5 to 30 s plus 1 s of jitter), rebind limit (10 s), send limit (1 s), startup grace (3 s), offline warning interval (30 s), `watchesNetworkPath` (true) |

The initialiser throws `SafeSkyNetworkError.invalidArgument` for a key that does not start with `ssn_test_` or `ssn_live_`.

### Calls

Every call is `async throws`.

* `sendPosition(_:transport:radius:altitudeDelta:)` returns a `SendResult`: `accepted` (`true`, or `nil` when no UDP answer came back), `traffic` (the aircraft around the position, nearest first), `advisories` (the advisories around it, nearest first, empty when there is none), `transport`, `skipped` when the library did not send because the same aircraft was sent less than `minInterval` ago or a newer position replaced this one (`traffic` and `advisories` then repeat the last ones received), and `link`, the `LinkStatus` after a UDP send (`nil` over HTTPS). An advisory announces an activity in an area (most often a drone operation) rather than an aircraft in flight: a traffic item whose `transponderType` is `ADVISORY`, with its centre as position and its maximum altitude as altitude. Over HTTPS it also carries an `Advisory` (`advisory`): `radius` in metres from the centre (a circle of this radius always holds the whole area), `remarks` and `area`, the outline as a GeoJSON geometry object (`type` and `coordinates`, as a `JSONValue`), absent for an area around a point. Over UDP its `advisory` holds the `radius` only, when the reply carries it (never `remarks` or `area`), and is `nil` otherwise. Whichever way the answer came, `traffic` never holds an advisory.
* `linkStatus` is the current `LinkStatus`; `setLinkObserver(_:)` registers a `LinkObserver` (state changes and offline warnings); `notifyNetworkChanged()` tells the client the network changed, so the next send rebinds first.
* `sendPositions(_:)` sends the aircraft your app tracks over HTTPS, in batches of at most 500, and returns a `BatchResult`: `acceptedCount` and `refused`, each refused position with its `index`, `id`, `reason`, `field` and `message`. One refused position never fails the others.
* `traffic(around:radius:altitudeMin:altitudeMax:ids:)` with a `Coordinate(latitude:longitude:)` (or `traffic(aroundLatitude:longitude:...)`) and `traffic(inBox:altitudeMin:altitudeMax:ids:)` with a `BoundingBox(minLatitude:minLongitude:maxLatitude:maxLongitude:)` return a `TrafficResult`: `traffic` (aircraft only), `advisories` (the advisories around the point or in the box, with their `advisory`) and the `limits` the API applied. `ids` are the ids you publish your own aircraft under (one for an app, several for a batch, 50 at most): they stay out of the answer, as in the reply to a position, even while you are not publishing.
* `health()` returns the public health answer of the API.
* `close()` closes the UDP flow and the HTTPS session.

### `Position`

| Field | Required | Unit |
| --- | --- | --- |
| `id` | Yes | Your own stable identifier, at most 20 characters, never personal data |
| `latitude`, `longitude` | Yes | Decimal degrees |
| `altitude` | Yes | Metres above mean sea level (AMSL) |
| `groundSpeed` | Yes | Metres per second |
| `course` | Yes | Degrees, true |
| `aircraftType` | Yes | `.unknown`, `.glider`, `.paraGlider`, `.handGlider`, `.helicopter`, `.parachute`, `.motorplane`, `.jet`, `.airship`, `.balloon`, `.gyrocopter`, `.flexWingTrikes`, `.paraMotor`, `.threeAxesLightPlane`, `.pav` |
| `status` | No, `.airborne` | `.airborne` or `.grounded` |
| `lastUpdate` | No, now | Time of the fix, seconds since the epoch, UTC |
| `verticalRate` | No | Metres per second |
| `callSign` | No | Text shown to others |
| `rfIDs` | No | At most 3 identifiers the aircraft also transmits (ICAO address, FLARM ID, Remote ID) |
| `accuracy`, `altitudeAccuracy` | No | Metres |

`Position` and `TrafficItem` are `Codable` with the field names of the API (`ground_speed`, `last_update` and so on).

Altitude is the trap: the API wants metres AMSL (above mean sea level), corrected as close to it as you can. Most phones and GNSS chips give a height above the WGS 84 ellipsoid, tens of metres away from it in Europe. The SafeSky Network API expects the altitude corrected to come as close as possible to AMSL. On iOS, `CLLocation.altitude` is already above mean sea level: send it as it is. On Android, the height above the WGS 84 ellipsoid has always been available (`Location.getAltitude()`), while the altitude above mean sea level only came natively with Android 14 (API level 34, 2023): on Android 14 and later, send `Location.getMslAltitudeMeters()` when `hasMslAltitude()` is true; before, compute it yourself from the ellipsoid height and a geoid model. On iOS, `CLLocation.altitude` is already converted (see On iOS above).

### Errors

Every error is a `SafeSkyNetworkError`:

* `.refused(Refusal)`: the API refused the message. `reason` is a stable key you can test in code (`units`, `missing_field`, `aircraft_type`, `cadence`, `signature`, `key_revoked` and others), `refusal.field` names the field, `refusal.message` explains it.
* `.rateLimited(Refusal, retryAfter:)`: still limited after waiting as asked. `retryAfter` is in seconds. It is a refusal too: `error.refusal`, `error.reason` and `error.status` work for both.
* `.transport(String)`: the API could not be reached after the retries (HTTPS), or the UDP socket failed for a reason that is not a network condition. Being offline over UDP is not an error: see "In the air".
* `.invalidArgument(String)`: the library caught a mistake before sending, for example an aircraft type a client may not send.

A `key_revoked` refusal over UDP also sets the link state to `keyRevoked`, so an app can tell a revoked key from a lost link.

```swift
do {
    try await client.sendPosition(position)
} catch let error as SafeSkyNetworkError where error.reason == "units" {
    print("Check the units:", error.refusal?.message ?? "")
}
```

If the certificate of the API cannot be verified, the error says so: check that the date and time of the device are right, and that no proxy or network filter intercepts HTTPS on that network.

## Tests

```
swift test
```

The tests include the shared test vectors of the SafeSky Network API (`test-vectors/`), which the API and every library pass, so they never disagree on a signature or a datagram. The client is tested against local stand ins for HTTPS and UDP that check signatures as the API does. The link scenarios S1 to S14, the contract every library proves (described in the README of https://github.com/safesky-app/safesky-network-sdk), run in `LinkTests` against a fake transport and a fake clock (`test_link_s1_quiet_link` and so on): no sleep for the backoff, no network. S10 applies: the Network framework can hold a send while the flow waits for a path, and the client gives it up after the send limit.

## Safety

The traffic you receive is the part of the picture the SafeSky Network knows about. It never replaces visual lookout, radio, procedures and good airmanship.

## Documentation

The full documentation, including the raw protocol for developers who write their own client, is on the SafeSky Network Developer Portal.

## Licence

The code of the library is under the Apache License 2.0 (`LICENSE` and `NOTICE` in this folder), copyright SafeSky SRL. Connecting to the SafeSky Network with it is governed by the SafeSky Network Terms, which every developer accepts on the SafeSky Network Developer Portal.
