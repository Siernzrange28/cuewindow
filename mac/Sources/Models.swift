import Foundation

struct CueControl: Decodable, Equatable, Sendable {
    let id: String
    let label: String
    let role: String
    let enabled: Bool
    let visible: Bool
}

struct CueWindowTarget: Decodable, Equatable, Sendable {
    let windowId: String
    let windowTitle: String
    let appName: String
    let appPid: Int32
    let isDemo: Bool

    enum CodingKeys: String, CodingKey {
        case windowId = "window_id"
        case windowTitle = "window_title"
        case appName = "app_name"
        case appPid = "app_pid"
        case isDemo = "is_demo"
    }
}

struct CuePendingAction: Decodable, Equatable, Sendable {
    let requestId: UInt64
    let snapshotRevision: UInt64
    let windowId: String
    let windowTitle: String
    let appPid: Int32
    let controlId: String
    let controlLabel: String
    let controlRole: String
    let queryLabel: String
    let createdAtMs: UInt64
    let expiresAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case snapshotRevision = "snapshot_revision"
        case windowId = "window_id"
        case windowTitle = "window_title"
        case appPid = "app_pid"
        case controlId = "control_id"
        case controlLabel = "control_label"
        case controlRole = "control_role"
        case queryLabel = "query_label"
        case createdAtMs = "created_at_ms"
        case expiresAtMs = "expires_at_ms"
    }
}

struct CueAuditEvent: Decodable, Equatable, Sendable {
    let timestampMs: UInt64
    let kind: String
    let summary: String

    enum CodingKeys: String, CodingKey {
        case timestampMs = "timestamp_ms"
        case kind
        case summary
    }
}

struct CueEngineStatus: Decodable, Equatable, Sendable {
    let running: Bool
    let target: CueWindowTarget?
    let snapshotRevision: UInt64
    let windowFocused: Bool
    let visibleControlCount: Int
    let controls: [CueControl]
    let highlightedControlIds: [String]
    let pending: CuePendingAction?
    let pendingRemainingMs: UInt64
    let recentEvents: [CueAuditEvent]

    enum CodingKeys: String, CodingKey {
        case running
        case target
        case snapshotRevision = "snapshot_revision"
        case windowFocused = "window_focused"
        case visibleControlCount = "visible_control_count"
        case controls
        case highlightedControlIds = "highlighted_control_ids"
        case pending
        case pendingRemainingMs = "pending_remaining_ms"
        case recentEvents = "recent_events"
    }
}

struct CueSnapshotDiff: Decodable, Equatable, Sendable {
    let changed: Bool
    let revision: UInt64
    let addedCount: Int
    let removedCount: Int
    let updatedCount: Int
    let visibleCount: Int
    let pendingInvalidated: Bool
    let invalidationReason: String?
    let message: String

    enum CodingKeys: String, CodingKey {
        case changed
        case revision
        case addedCount = "added_count"
        case removedCount = "removed_count"
        case updatedCount = "updated_count"
        case visibleCount = "visible_count"
        case pendingInvalidated = "pending_invalidated"
        case invalidationReason = "invalidation_reason"
        case message
    }
}

struct CueActionDecision: Decodable, Equatable, Sendable {
    let kind: String
    let query: String?
    let matches: [CueControl]?
    let controls: [CueControl]?
    let pending: CuePendingAction?
    let replacedRequestId: UInt64?
    let cancelledRequestId: UInt64?
    let reason: String?
    let message: String?
    let candidates: [CueControl]?
    let requestId: UInt64?
    let windowId: String?
    let controlId: String?
    let controlLabel: String?
    let controlRole: String?

    enum CodingKeys: String, CodingKey {
        case kind
        case query
        case matches
        case controls
        case pending
        case replacedRequestId = "replaced_request_id"
        case cancelledRequestId = "cancelled_request_id"
        case reason
        case message
        case candidates
        case requestId = "request_id"
        case windowId = "window_id"
        case controlId = "control_id"
        case controlLabel = "control_label"
        case controlRole = "control_role"
    }
}

struct CueVoicePolicyDecision: Decodable, Equatable, Sendable {
    let allowed: Bool
    let reason: String
}

enum CueCommandSource: UInt8, Sendable {
    case typed = 0
    case voiceFinal = 1
}

struct ControlSnapshotPayload: Sendable {
    let windowId: String
    let windowTitle: String
    let appName: String
    let appPid: Int32
    let windowFocused: Bool
    let frontmostWindowId: String
    let controls: [CueControl]
    let capturedAtMs: UInt64
}

struct SelectableWindow: Equatable, Sendable {
    let windowId: String
    let cgWindowNumber: Int
    let windowTitle: String
    let appName: String
    let appPid: Int32
    let bounds: CGRect
    let isDemo: Bool

    var displayName: String {
        if isDemo {
            return "Synthetic Demo — \(windowTitle) (Zero Permissions)"
        }
        let titlePart = windowTitle.isEmpty ? "Untitled Window" : windowTitle
        return "\(appName) — \(titlePart)"
    }
}

struct CueHostError: Error, CustomStringConvertible, Sendable {
    let description: String
    init(_ description: String) { self.description = description }
}

func monotonicNowMs() -> UInt64 {
    UInt64(ProcessInfo.processInfo.systemUptime * 1000.0)
}
