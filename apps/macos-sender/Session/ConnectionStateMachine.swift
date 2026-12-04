import Foundation

/// Explicit connection state machine required by Section 12:
/// `IDLE → DISCOVERING → PAIRING → CONNECTING → STREAMING → DEGRADED → RECONNECTING → STREAMING or DISCONNECTED`
public enum SessionConnectionState: String, Codable, CaseIterable, Sendable {
    case idle = "IDLE"
    case discovering = "DISCOVERING"
    case pairing = "PAIRING"
    case connecting = "CONNECTING"
    case streaming = "STREAMING"
    case degraded = "DEGRADED"
    case reconnecting = "RECONNECTING"
    case disconnected = "DISCONNECTED"

    public var isActiveMediaSession: Bool {
        self == .streaming || self == .degraded
    }
}

public enum StateMachineError: LocalizedError, Sendable {
    case illegalTransition(from: SessionConnectionState, to: SessionConnectionState)

    public var errorDescription: String? {
        switch self {
        case let .illegalTransition(from, to):
            return "Illegal session state transition from \(from.rawValue) to \(to.rawValue)."
        }
    }
}

public struct ConnectionStateMachine: Sendable {
    public private(set) var state: SessionConnectionState = .idle
    public private(set) var reconnectAttempt: Int = 0

    public init(initial: SessionConnectionState = .idle) {
        self.state = initial
    }

    public static func isAllowedTransition(from: SessionConnectionState, to: SessionConnectionState) -> Bool {
        if from == to { return true }
        switch from {
        case .idle:
            return [.discovering, .pairing, .connecting, .disconnected].contains(to)
        case .discovering:
            return [.idle, .pairing, .connecting, .disconnected].contains(to)
        case .pairing:
            return [.connecting, .discovering, .disconnected, .idle].contains(to)
        case .connecting:
            return [.streaming, .reconnecting, .pairing, .disconnected, .idle].contains(to)
        case .streaming:
            return [.degraded, .reconnecting, .disconnected].contains(to)
        case .degraded:
            return [.streaming, .reconnecting, .disconnected].contains(to)
        case .reconnecting:
            return [.connecting, .streaming, .disconnected].contains(to)
        case .disconnected:
            return [.idle, .discovering, .pairing, .connecting].contains(to)
        }
    }

    public mutating func transition(to next: SessionConnectionState) throws {
        guard Self.isAllowedTransition(from: state, to: next) else {
            throw StateMachineError.illegalTransition(from: state, to: next)
        }
        if next == .reconnecting {
            reconnectAttempt += 1
        } else if next == .streaming || next == .idle || next == .disconnected {
            reconnectAttempt = 0
        }
        state = next
    }

    /// Bounded exponential backoff: `250 ms, 500 ms, 1000 ms, 2000 ms, 4000 ms`, capped at `5000 ms`.
    public static func backoffDelaySeconds(forAttempt attempt: Int) -> Double {
        let clampedExp = max(0, min(5, attempt - 1))
        let ms = min(5000.0, 250.0 * pow(2.0, Double(clampedExp)))
        return ms / 1000.0
    }
}
