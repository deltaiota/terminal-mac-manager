import Foundation
import ManagerCore
import XCTest

final class LeaseStoreTests: XCTestCase {
    private func sandbox() throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = try Workspace(vm: "studio", root: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return workspace
    }

    func testConcurrentConnectionsGrantExactlyOneDesktopAndQueueInOrder() async throws {
        let workspace = try sandbox()
        let tickets = try await withThrowingTaskGroup(of: Ticket.self) { group in
            for index in 0 ..< 12 {
                group.addTask {
                    let connection = try LeaseStore(workspace: workspace)
                    return try connection.request(kind: .desktop, owner: "agent-\(index)", reason: "test")
                }
            }
            var results: [Ticket] = []
            for try await ticket in group { results.append(ticket) }
            return results.sorted { $0.lease.id < $1.lease.id }
        }
        XCTAssertEqual(tickets.filter(\.lease.isGranted).map(\.lease.id), [tickets[0].lease.id])
        let manager = try LeaseStore(workspace: workspace)
        let queue = try manager.snapshot()
        XCTAssertEqual(queue.map(\.id), tickets.map(\.lease.id))
        XCTAssertEqual(queue.count, 12)
        for (index, ticket) in tickets.enumerated() {
            XCTAssertEqual(try manager.lookup(token: ticket.token)?.state, .granted)
            XCTAssertTrue(try manager.release(token: ticket.token))
            XCTAssertEqual(try manager.snapshot().first?.id, tickets.dropFirst(index + 1).first?.lease.id)
        }
    }

    func testRuntimeSurvivesDesktopHandoffAndManagerRestart() throws {
        let workspace = try sandbox()
        var now = Date(timeIntervalSince1970: 30000)
        let store = try LeaseStore(workspace: workspace, now: { now })
        let background = try store.request(kind: .runtime, owner: "build", reason: "running tests")
        let first = try store.request(kind: .desktop, owner: "build", reason: "setup")
        let next = try store.request(kind: .desktop, owner: "ui", reason: "inspect picker")
        try store.requestHandoff(id: first.lease.id)
        XCTAssertTrue(try XCTUnwrap(store.lookup(token: first.token)).handoffRequested)
        XCTAssertEqual(try store.lookup(token: next.token)?.state, .queued)
        try store.withPowerState { state, idle, _ in
            XCTAssertNil(idle)
            state.managedPID = "302"
        }
        let reopened = try LeaseStore(workspace: workspace, now: { now })
        XCTAssertTrue(try reopened.release(token: first.token))
        XCTAssertEqual(try store.lookup(token: next.token)?.state, .granted)
        XCTAssertFalse(try store.release(token: first.token))
        XCTAssertThrowsError(try store.requestHandoff(id: first.lease.id))
        XCTAssertFalse(try XCTUnwrap(reopened.lookup(token: next.token)).handoffRequested)
        XCTAssertTrue(try reopened.release(token: next.token))
        try store.withPowerState { state, idle, _ in
            XCTAssertNil(idle, "A background run is still using this machine.")
            XCTAssertEqual(state.managedPID, "302")
        }
        now.addTimeInterval(15)
        XCTAssertTrue(try store.release(token: background.token))
        try reopened.withPowerState { _, idle, _ in XCTAssertEqual(idle, now) }
    }

    func testPriorityAgingAndCancellationNeverPreemptTheHolder() throws {
        var now = Date(timeIntervalSince1970: 40000)
        let store = try LeaseStore(workspace: sandbox(), now: { now })
        let first = try store.request(kind: .desktop, owner: "first", reason: "hold")
        let old = try store.request(kind: .desktop, owner: "old", reason: "next", priority: .background)
        now.addTimeInterval(30)
        let routine = try store.request(kind: .desktop, owner: "regular", reason: "ordinary")
        let urgent = try store.request(kind: .desktop, owner: "hotfix", reason: "user waiting", priority: .urgent)
        XCTAssertEqual(try store.snapshot().map(\.owner), ["first", "hotfix", "regular", "old"])
        try store.prioritize(id: routine.lease.id, priority: .urgent)
        XCTAssertEqual(try store.snapshot().map(\.owner), ["first", "regular", "hotfix", "old"])
        XCTAssertThrowsError(try store.prioritize(id: first.lease.id, priority: .background))
        XCTAssertTrue(try store.release(token: routine.token))
        now.addTimeInterval(570)
        XCTAssertTrue(try store.release(token: first.token))
        XCTAssertEqual(try store.lookup(token: old.token)?.state, .granted)
        XCTAssertEqual(try store.lookup(token: urgent.token)?.state, .queued)
    }

    func testRenewalBoundaryAndDelayedExpiryUseRealDeadlines() throws {
        var now = Date(timeIntervalSince1970: 100_000)
        let store = try LeaseStore(workspace: sandbox(), now: { now })
        let first = try store.request(kind: .desktop, owner: "same label", reason: "first", ttl: 10)
        let next = try store.request(kind: .desktop, owner: "same label", reason: "second", ttl: 5)
        now.addTimeInterval(9)
        let renewed = try store.renew(token: first.token, ttl: 20)
        XCTAssertEqual(renewed.expiresAt, now.addingTimeInterval(20))
        now.addTimeInterval(1)
        XCTAssertEqual(try store.lookup(token: next.token)?.state, .queued)
        now = renewed.expiresAt
        XCTAssertThrowsError(try store.renew(token: first.token))
        let granted = try XCTUnwrap(store.lookup(token: next.token))
        XCTAssertEqual(granted.grantedAt, now)
        XCTAssertEqual(granted.expiresAt, now.addingTimeInterval(5), "Queue time must not consume the grant.")
        now.addTimeInterval(35)
        try store.withPowerState { _, idle, _ in XCTAssertEqual(idle, granted.expiresAt) }
        XCTAssertTrue(try store.snapshot().isEmpty)
    }

    func testAbandonedQueueEntriesDoNotClaimTheNextDesktop() throws {
        var now = Date(timeIntervalSince1970: 100_000)
        let store = try LeaseStore(workspace: sandbox(), now: { now })
        let held = try store.request(kind: .desktop, owner: "holder", reason: "long run", ttl: 3600)
        let abandoned = try store.request(kind: .desktop, owner: "gone", reason: "cancelled")
        now = abandoned.lease.expiresAt
        let fresh = try store.request(kind: .desktop, owner: "new", reason: "ready")
        XCTAssertTrue(try store.release(token: held.token))
        XCTAssertNil(try store.lookup(token: abandoned.token))
        XCTAssertEqual(try store.waitForGrant(id: fresh.lease.id, timeout: 1).owner, "new")
        XCTAssertThrowsError(try store.waitForGrant(id: abandoned.lease.id, timeout: 1))
    }

    func testInputRequiresAnActiveDesktopAndAFreeLegacyLock() throws {
        let workspace = try sandbox()
        try FileManager.default.createDirectory(at: workspace.machineDirectory, withIntermediateDirectories: true)
        let store = try LeaseStore(workspace: workspace)
        let runtime = try store.request(kind: .runtime, owner: "shared", reason: "testing")
        let first = try store.request(kind: .desktop, owner: "shared", reason: "ongoing")
        let second = try store.request(kind: .desktop, owner: "shared", reason: "waiting")
        var inputs: [String] = []
        for token in [runtime.token, second.token, first.token + "\0extra", "unknown"] {
            XCTAssertThrowsError(try store.withDesktop(token: token) { inputs.append("denied") })
        }
        try workspace.withGuestLock {
            XCTAssertThrowsError(try store.withDesktop(token: first.token) { inputs.append("legacy busy") })
        }
        try store.withDesktop(token: first.token) { inputs.append("first") }
        XCTAssertTrue(try store.release(token: first.token))
        XCTAssertThrowsError(try store.withDesktop(token: first.token) { inputs.append("stale") })
        try store.withDesktop(token: second.token) { inputs.append("second") }
        XCTAssertEqual(inputs, ["first", "second"])
    }

    func testOtherMachineAndPublicQueueCannotRecoverLeaseTokens() throws {
        let workspace = try sandbox()
        let store = try LeaseStore(workspace: workspace)
        let other = try LeaseStore(workspace: Workspace(vm: "other", root: workspace.root))
        let reason = "Review '应用' — O'Brien"
        let ticket = try store.request(kind: .desktop, owner: "review", reason: reason)
        XCTAssertNil(try other.lookup(token: ticket.token))
        XCTAssertFalse(try other.release(token: ticket.token))
        XCTAssertTrue(try other.request(kind: .desktop, owner: "review", reason: "parallel").lease.isGranted)
        let queue = try store.snapshot()
        XCTAssertEqual(queue.first?.reason, reason)
        XCTAssertNil(try JSONEncoder().encode(queue).range(of: Data(ticket.token.utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.machineDirectory.path))
    }

    func testHomeAliasesShareOneQueueButCannotRedirectAnotherGuestsDatabase() throws {
        let workspace = try sandbox()
        let home = workspace.root.appendingPathComponent("home")
        let alias = workspace.root.appendingPathComponent("alias")
        let first = try Workspace(vm: "one", root: home)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
        let holder = try LeaseStore(workspace: first)
        let waiter = try LeaseStore(workspace: Workspace(vm: "one", root: alias))
        let granted = try holder.request(kind: .desktop, owner: "first", reason: "testing")
        let queued = try waiter.request(kind: .desktop, owner: "second", reason: "review")
        XCTAssertEqual(queued.lease.state, .queued)
        try holder.release(token: granted.token)
        XCTAssertEqual(try waiter.lookup(token: queued.token)?.state, .granted)

        let other = try Workspace(vm: "two", root: alias)
        try FileManager.default.createSymbolicLink(
            at: other.directory.appendingPathComponent("leases.sqlite3"),
            withDestinationURL: first.directory.appendingPathComponent("leases.sqlite3")
        )
        XCTAssertThrowsError(try LeaseStore(workspace: other))
    }

    func testInvalidRequestsLeaveNoDemand() throws {
        let workspace = try sandbox()
        for vm in ["", "..", "../other", "--help", "a/b", "_vm", String(repeating: "a", count: 49)] {
            XCTAssertThrowsError(try Workspace(vm: vm, root: workspace.root))
        }
        let store = try LeaseStore(workspace: workspace)
        for ttl in [0, -1, 86401] {
            XCTAssertThrowsError(try store.request(kind: .desktop, owner: "ui", reason: "preview", ttl: ttl))
        }
        XCTAssertThrowsError(try store.request(kind: .desktop, owner: " ", reason: "preview"))
        XCTAssertThrowsError(try store.request(kind: .runtime, owner: "ui", reason: "\0"))
        XCTAssertTrue(try store.snapshot().isEmpty)
        try store.withPowerState { _, idle, _ in XCTAssertNotNil(idle) }
    }
}
