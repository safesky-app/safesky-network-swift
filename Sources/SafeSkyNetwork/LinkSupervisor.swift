// Link supervision (API specification 4.8): keeps the UDP link alive in flight.
//
// The only proof the link works is a reply from the server. Five seconds without a reply (since the last reply or,
// before any reply, since the first send), noticed at an unanswered send, make the link lost and rebind the socket
// (close, resolve the host again, bind on a new local port). Rebinds are spaced by a backoff with jitter, reset by
// the first reply or by a platform signal. A dead socket rebinds at once. Offline errors are quiet and
// counted. The app reads the state instead of catching a stream of errors.
//
// `LinkSupervisor` is the pure state machine, over an injectable monotonic clock, so the shared scenarios of
// `sdk/README.md` run deterministically. The client owns one and drives it at every send.

import Foundation

/// The state of the UDP link, as the client sees it from the replies of the API.
public enum LinkState: String, Codable, Sendable {
    /// No reply yet since the client started.
    case connecting
    /// The last send was answered.
    case connected
    /// Sends went unanswered, under five seconds of silence since the last reply.
    case degraded
    /// Five seconds without a reply; the client rebinds the socket with a backoff.
    case lost
    /// The API answered that the key is revoked or suspended: the link works, the key does not. Replace the key
    /// in the SafeSky Network Developer Portal.
    case keyRevoked
}

/// The link as the client sees it: the state and the counters behind it.
public struct LinkStatus: Hashable, Sendable {
    public var state: LinkState
    /// Consecutive sends without a reply.
    public var unansweredSends: Int
    /// Rebinds of the socket since the last reply.
    public var rebinds: Int
    /// Seconds since the last reply, `nil` before the first one.
    public var secondsSinceLastReply: Double?

    public init(state: LinkState, unansweredSends: Int = 0, rebinds: Int = 0, secondsSinceLastReply: Double? = nil) {
        self.state = state
        self.unansweredSends = unansweredSends
        self.rebinds = rebinds
        self.secondsSinceLastReply = secondsSinceLastReply
    }
}

/// The parameters of link supervision. The defaults are those of the specification, identical in every library;
/// change them only with a reason (a firmware that needs a shorter reply wait, a test).
public struct LinkSupervisionOptions: Hashable, Sendable {
    /// Seconds without a reply (since the last reply or, before any reply, since the first send) after which an
    /// unanswered send makes the link lost and rebinds the socket. The SafeSky app's own value.
    public var silenceBeforeRebind: Double
    /// Seconds between the first rebind and the next one; doubles up to ``maxRebindInterval``.
    public var minRebindInterval: Double
    /// Cap of the seconds between two rebinds.
    public var maxRebindInterval: Double
    /// Random seconds added to each interval, so that many devices do not rebind together.
    public var rebindJitter: Double
    /// Seconds a rebind may take before it counts as failed.
    public var rebindTimeout: Double
    /// Seconds the OS may hold a send before it counts as unanswered (an iOS flow waiting for a network).
    public var sendTimeout: Double
    /// Seconds after the first send during which platform signals are ignored (phones emit a spurious one).
    public var startupGrace: Double
    /// Seconds between two offline warnings.
    public var offlineWarningInterval: Double
    /// Whether the client watches the network path itself (`NWPathMonitor` and the flow's viability) and calls
    /// ``SafeSkyNetworkClient/notifyNetworkChanged()`` on its own.
    public var watchesNetworkPath: Bool
    /// Whether the client warns once, through the link observer, when a position goes out while the app is in
    /// the background and its Info.plist declares no location background mode (iOS only).
    public var warnsInBackground: Bool

    public init(silenceBeforeRebind: Double = 5, minRebindInterval: Double = 5, maxRebindInterval: Double = 30,
                rebindJitter: Double = 1, rebindTimeout: Double = 10, sendTimeout: Double = 1, startupGrace: Double = 3,
                offlineWarningInterval: Double = 30, watchesNetworkPath: Bool = true, warnsInBackground: Bool = true) {
        self.silenceBeforeRebind = max(0, silenceBeforeRebind)
        self.minRebindInterval = max(0, minRebindInterval)
        self.maxRebindInterval = max(self.minRebindInterval, maxRebindInterval)
        self.rebindJitter = max(0, rebindJitter)
        self.rebindTimeout = max(0, rebindTimeout)
        self.sendTimeout = max(0, sendTimeout)
        self.startupGrace = max(0, startupGrace)
        self.offlineWarningInterval = max(0, offlineWarningInterval)
        self.watchesNetworkPath = watchesNetworkPath
        self.warnsInBackground = warnsInBackground
    }

    /// The values of the specification.
    public static let `default` = LinkSupervisionOptions()
}

/// What the app wants to hear from the link: every state change, and the rate limited offline warnings. Both are
/// called from the client's own context; hop to the main actor yourself to touch the UI.
public struct LinkObserver: Sendable {
    public var stateChanged: (@Sendable (LinkState) -> Void)?
    public var warning: (@Sendable (String) -> Void)?

    public init(stateChanged: (@Sendable (LinkState) -> Void)? = nil, warning: (@Sendable (String) -> Void)? = nil) {
        self.stateChanged = stateChanged
        self.warning = warning
    }
}

/// How a UDP transport failed, in the three classes of the specification.
enum UDPTransportFailure: Error, Equatable {
    /// No network can carry the datagram now: quiet, counts as unanswered.
    case offline(String)
    /// The socket itself is gone (iOS closes the sockets of a backgrounded app): rebind at once.
    case deadSocket(String)
    /// Anything else: raised to the caller.
    case other(String)

    var message: String {
        switch self {
        case .offline(let m), .deadSocket(let m), .other(let m): return m
        }
    }
}

/// One UDP flow to the API. `UDPChannel` is the real one (Network framework); tests inject a fake.
protocol UDPTransport: AnyObject, Sendable {
    /// Resolves the host and opens the flow. Throws a `UDPTransportFailure`.
    func start(timeout: Double) async throws
    /// Sends one datagram. Throws a `UDPTransportFailure`; `.offline` when the OS held it beyond `timeout`.
    func send(_ datagram: Data, timeout: Double) async throws
    /// The next datagram received, or `nil` when none came within `timeout` seconds or the flow is broken.
    func next(timeout: Double) async -> Data?
    /// Drops late replies to an earlier datagram.
    func drain()
    func cancel()
    var isBroken: Bool { get }
    /// Called when the platform says the flow is viable again or a better path exists.
    func setPathHint(_ handler: @escaping @Sendable () -> Void)
}

/// The state machine of link supervision. Times are the monotonic clock in nanoseconds.
struct LinkSupervisor {
    let options: LinkSupervisionOptions
    private(set) var state: LinkState = .connecting
    private(set) var unanswered = 0
    private(set) var rebinds = 0
    private(set) var lastReplyAt: UInt64?
    private var nextRebindAt: UInt64?
    private var firstSendAt: UInt64?
    private var rebindRequested = false
    private var lastWarningAt: UInt64?

    init(options: LinkSupervisionOptions) {
        self.options = options
    }

    /// Marks a send about to go; the startup grace counts from the first one.
    mutating func noteSend(at now: UInt64) {
        if firstSendAt == nil { firstSendAt = now }
    }

    /// Whether the socket must be rebound before this send: a platform signal asked for it, or the link is lost
    /// (the silence reached ``LinkSupervisionOptions/silenceBeforeRebind``) and the backoff allows another attempt.
    func rebindDue(at now: UInt64) -> Bool {
        if rebindRequested { return true }
        guard state == .lost else { return false }
        guard let next = nextRebindAt else { return true }
        return now >= next
    }

    /// Records a rebind attempt (successful or not) and schedules the earliest next one: 5, 10, 20, 30 s and so on,
    /// plus `jitter` seconds.
    mutating func noteRebind(at now: UInt64, jitter: Double) {
        rebindRequested = false
        rebinds += 1
        let base = min(options.minRebindInterval * pow(2, Double(rebinds - 1)), options.maxRebindInterval)
        nextRebindAt = now &+ UInt64(max(base + jitter, 0) * 1e9)
    }

    /// A reply came back: the link works. Returns the new state when it changed.
    mutating func noteReply(at now: UInt64, keyRevoked: Bool = false) -> LinkState? {
        unanswered = 0
        rebinds = 0
        nextRebindAt = nil
        rebindRequested = false
        lastReplyAt = now
        return transition(to: keyRevoked ? .keyRevoked : .connected)
    }

    /// A send got no reply (or could not leave). The silence is the time since the last reply or, before any
    /// reply, since the first send: at `silenceBeforeRebind` or more the link is lost. Returns the new state when
    /// it changed.
    mutating func noteUnanswered(at now: UInt64) -> LinkState? {
        unanswered += 1
        let since = lastReplyAt ?? firstSendAt ?? now
        if Double(now &- since) / 1e9 >= options.silenceBeforeRebind { return transition(to: .lost) }
        // Before the first reply the client is still connecting, not degraded.
        if lastReplyAt == nil && state == .connecting { return nil }
        return transition(to: .degraded)
    }

    /// The platform says the network changed. Ignored during the startup grace and before the first send.
    /// Returns whether it was taken into account.
    mutating func noteNetworkChanged(at now: UInt64) -> Bool {
        guard let first = firstSendAt, Double(now &- first) / 1e9 >= options.startupGrace else { return false }
        rebinds = 0
        nextRebindAt = nil
        rebindRequested = true
        return true
    }

    /// Whether an offline warning may be emitted now (one per `offlineWarningInterval`).
    mutating func shouldWarn(at now: UInt64) -> Bool {
        if let last = lastWarningAt, Double(now &- last) / 1e9 < options.offlineWarningInterval { return false }
        lastWarningAt = now
        return true
    }

    func status(at now: UInt64) -> LinkStatus {
        LinkStatus(state: state, unansweredSends: unanswered, rebinds: rebinds,
                   secondsSinceLastReply: lastReplyAt.map { Double(now &- $0) / 1e9 })
    }

    private mutating func transition(to new: LinkState) -> LinkState? {
        guard new != state else { return nil }
        state = new
        return new
    }
}
