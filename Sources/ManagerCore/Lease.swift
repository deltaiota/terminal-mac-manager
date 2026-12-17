import Foundation

package enum LeaseKind: String, Codable, CaseIterable, Sendable {
    case runtime, desktop
}

package enum Priority: String, Codable, CaseIterable, Sendable {
    case background, normal, urgent
}

/// Public queue information. The owner is a label for coordination, never proof of ownership.
package struct Lease: Codable, Equatable, Sendable {
    package enum State: String, Codable, Sendable { case queued, granted }

    package let state: State
    package let id: Int64
    package let kind: LeaseKind
    package let owner: String
    package let reason: String
    package let priority: Priority
    package let requestedAt: Date
    package let grantedAt: Date?
    package let expiresAt: Date
    package let ttl: Int
    package let handoffRequested: Bool

    package var isGranted: Bool { state == .granted }
}

/// Only the requester receives the token. Reusing a display name cannot recover a prior lease.
package struct Ticket: Encodable, Sendable {
    package let token: String
    package let lease: Lease
}

package struct PowerState: Codable, Equatable, Sendable {
    package var managedPID: String?
    package var pausedByManager = false
    package var stopRequested = false

    package init() {}
}

package struct ManagerError: LocalizedError, CustomStringConvertible {
    package let description: String
    package var errorDescription: String? { description }

    package init(_ description: String) {
        self.description = description
    }
}
