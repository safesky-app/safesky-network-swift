// One UDP flow to the API (Network framework), with a mailbox for the reply datagrams.

import Foundation
import Network

/// One `NWConnection` per client: the replies come back to the address and port the datagram came from.
/// Datagrams are read continuously into a small mailbox; ``next(timeout:)`` waits for the next one.
///
/// Every failure is classified in the three classes of the specification (`UDPTransportFailure`): offline (quiet,
/// counted), dead socket (rebound at once) and other (raised). The flow's viability and better path handlers feed
/// the client's platform signal.
final class UDPChannel: UDPTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.safesky.network.udp")
    private let lock = NSLock()
    // Guarded by `lock`.
    private var mailbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var waiterID: UInt64 = 0
    private var broken = false
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var pathHint: (@Sendable () -> Void)?
    private var wasViable = true

    private static let mailboxLimit = 64

    private enum Pending {
        case ready(Data?)
        case waiting(UInt64)
    }

    init(address: UDPAddress) {
        let parameters = NWParameters.udp
        // A new connection resolves the host again: a rebind after a network change never reuses a stale address.
        connection = NWConnection(host: NWEndpoint.Host(address.host),
                                  port: NWEndpoint.Port(rawValue: address.port) ?? 52100, using: parameters)
    }

    /// Whether the flow failed and a new one must be made.
    var isBroken: Bool { locked { broken } }

    func setPathHint(_ handler: @escaping @Sendable () -> Void) {
        locked { pathHint = handler }
    }

    /// Starts the flow and waits until it is ready (the address is resolved and a path exists).
    func start(timeout: Double) async throws {
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        connection.viabilityUpdateHandler = { [weak self] viable in self?.viabilityChanged(viable) }
        connection.betterPathUpdateHandler = { [weak self] better in
            if better { self?.hint() }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            locked { readyWaiter = continuation }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finishStart(.failure(UDPTransportFailure.offline(
                    "UDP: no network path to the API after \(timeout) s")))
            }
        }
        receive()
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            finishStart(.success(()))
        case .failed(let error):
            markBroken()
            finishStart(.failure(Self.classify(error)))
        case .cancelled:
            markBroken()
            finishStart(.failure(UDPTransportFailure.deadSocket("UDP: the connection was closed")))
        default:
            break
        }
    }

    private func viabilityChanged(_ viable: Bool) {
        let regained: Bool = locked {
            defer { wasViable = viable }
            return viable && !wasViable
        }
        if regained { hint() }
    }

    private func hint() {
        let handler: (@Sendable () -> Void)? = locked { pathHint }
        handler?()
    }

    private func finishStart(_ result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>? = locked {
            defer { readyWaiter = nil }
            return readyWaiter
        }
        if case .failure = result, continuation != nil { connection.cancel() }
        continuation?.resume(with: result)
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.deliver(data) }
            if error == nil {
                self.receive()
            } else {
                self.markBroken()
            }
        }
    }

    private func deliver(_ data: Data) {
        let continuation: CheckedContinuation<Data?, Never>? = locked {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            if mailbox.count >= Self.mailboxLimit { mailbox.removeFirst() }
            mailbox.append(data)
            return nil
        }
        continuation?.resume(returning: data)
    }

    private func markBroken() {
        let continuation: CheckedContinuation<Data?, Never>? = locked {
            broken = true
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume(returning: nil)
    }

    /// Drops late replies to an earlier datagram, so they are not read as replies to the next one.
    func drain() { locked { mailbox.removeAll() } }

    /// Sends one datagram. A send the OS holds beyond `timeout` (a flow waiting for a network) is given up and
    /// reported as offline, so the caller never blocks on a lost signal.
    func send(_ datagram: Data, timeout: Double) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // The completion and the time limit race; whichever comes first resumes, exactly once.
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            connection.send(content: datagram, completion: .contentProcessed { error in
                if let error {
                    finish(.failure(Self.classify(error)))
                } else {
                    finish(.success(()))
                }
            })
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(UDPTransportFailure.offline(
                    "UDP: the send did not complete within \(timeout) s (no network path)")))
            }
        }
    }

    /// The next datagram received, or `nil` when none came within `timeout` seconds.
    func next(timeout: Double) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let pending: Pending = locked {
                if !mailbox.isEmpty { return .ready(mailbox.removeFirst()) }
                if broken { return .ready(nil) }
                waiterID &+= 1
                waiter = continuation
                return .waiting(waiterID)
            }
            switch pending {
            case .ready(let data):
                continuation.resume(returning: data)
            case .waiting(let id):
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.expire(id) }
            }
        }
    }

    private func expire(_ id: UInt64) {
        let continuation: CheckedContinuation<Data?, Never>? = locked {
            guard waiterID == id, let waiter else { return nil }
            self.waiter = nil
            return waiter
        }
        continuation?.resume(returning: nil)
    }

    func cancel() {
        connection.cancel()
        markBroken()
    }

    /// The three classes of the specification, from the Network framework's errors.
    static func classify(_ error: NWError) -> UDPTransportFailure {
        let text = "UDP: \(error)"
        switch error {
        case .posix(let code):
            switch code {
            case .ENETUNREACH, .ENETDOWN, .EHOSTUNREACH, .EHOSTDOWN, .EADDRNOTAVAIL, .ECONNREFUSED, .ECONNRESET,
                 .EPERM, .ETIMEDOUT, .EAGAIN:
                return .offline(text)
            case .EBADF, .ENOTCONN, .EPIPE, .ECANCELED, .ENOTSOCK:
                return .deadSocket(text)
            default:
                return .other(text)
            }
        case .dns:
            // The resolver cannot be reached, or the name cannot be resolved now: offline until a path exists.
            return .offline(text)
        default:
            return .other(text)
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// A flag that can be claimed once, from any thread: the first caller of ``claim()`` gets true, every other false.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
