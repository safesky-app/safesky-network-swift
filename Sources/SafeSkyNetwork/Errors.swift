// Errors thrown by the client.

import Foundation

/// Every error of this library.
///
/// * ``refused(_:)``: the API refused the message. `refusal.reason` is a stable key you can test in code.
/// * ``rateLimited(_:retryAfter:)``: a kind of refusal, the API still answered 429 after the library waited as
///   asked. `retryAfter` is in seconds. ``refusal``, ``reason`` and ``status`` work for both refusals.
/// * ``transport(_:)``: the API could not be reached, after the retries.
/// * ``invalidArgument(_:)``: the library caught a mistake before sending (a wrong key, a position it can check).
public enum SafeSkyNetworkError: Error, Sendable, Equatable {
    case refused(Refusal)
    case rateLimited(Refusal, retryAfter: Double?)
    case transport(String)
    case invalidArgument(String)

    /// The refusal of a ``refused(_:)`` or ``rateLimited(_:retryAfter:)`` error, `nil` otherwise.
    public var refusal: Refusal? {
        switch self {
        case .refused(let refusal), .rateLimited(let refusal, _): return refusal
        case .transport, .invalidArgument: return nil
        }
    }

    /// The stable reason of a refusal (`units`, `missing_field`, `cadence` and others), `nil` otherwise.
    public var reason: String? { refusal?.reason }

    /// The status code of a refusal, `nil` otherwise.
    public var status: Int? { refusal?.status }

    /// The seconds the API asked to wait, for a ``rateLimited(_:retryAfter:)`` error.
    public var retryAfter: Double? {
        if case .rateLimited(_, let retryAfter) = self { return retryAfter }
        return nil
    }
}

extension SafeSkyNetworkError: LocalizedError, CustomStringConvertible {
    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .refused(let r):
            return "\(r.status) \(r.reason): \(r.message)"
        case .rateLimited(let r, let retryAfter):
            return "\(r.status) \(r.reason): \(r.message)" + (retryAfter.map { " (retry after \($0) s)" } ?? "")
        case .transport(let message), .invalidArgument(let message):
            return message
        }
    }
}
