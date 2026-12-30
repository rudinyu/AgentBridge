import Foundation

/// Why a request the user wanted sent again after a usage limit reset was not sent.
public enum UsageLimitContinuationCancellation: String, CaseIterable, Equatable, Sendable {
    case byUser
    case removed
    case workspaceGone
    case changedSince
    case targetChanged
    case apiMode
    case busy
    case appBusy
    case terminalOpen
    case autonomousWorkflow
    case runLimit
    case limitedAgain
    case windowClosed

    public var message: String {
        switch self {
        case .byUser: "You cancelled it."
        case .removed: "It was removed, or cannot be read."
        case .workspaceGone: "Its workspace folder is no longer there."
        case .changedSince: "Something else was sent, run or changed in it since."
        case .targetChanged: "The provider, account or model is no longer the same."
        case .apiMode: "API mode is on, and paid calls are never sent automatically."
        case .busy: "Something was still running in it."
        case .appBusy: "AgentBridge was busy with something else."
        case .terminalOpen: "A terminal was open."
        case .autonomousWorkflow: "An autonomous workflow was active."
        case .runLimit: "Three tasks were already running."
        case .limitedAgain: "The account reached its usage limit again."
        case .windowClosed: "Its window was closed."
        }
    }
}

public enum UsageLimitContinuationEvent: Equatable, Sendable {
    case scheduled(Date)
    case sent
    case cancelled(UsageLimitContinuationCancellation)
}

extension BridgeService {
    /// Notes what became of a request the user wanted sent again. The request's
    /// text and images are never part of it. `targetID` is a session or a chat.
    public func recordUsageLimitContinuation(_ event: UsageLimitContinuationEvent, targetID: UUID) throws {
        let kind: String
        let message: String
        switch event {
        case .scheduled(let date):
            kind = "usage.continuation.scheduled"
            message = "The user asked to send the failed request once more at \(ISO8601DateFormatter().string(from: date)), after the usage limit resets."
        case .sent:
            kind = "usage.continuation.sent"
            message = "Sending the failed request once more after the usage limit reset, as the user asked."
        case .cancelled(let reason):
            kind = "usage.continuation.cancelled"
            message = "The failed request was not sent again automatically: \(reason.message)"
        }
        try store.appendEvent(AuditEvent(sessionID: targetID, kind: kind, message: message))
    }
}
