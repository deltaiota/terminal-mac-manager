import Foundation
@testable import ManagerCore
@testable import ManagerRuntime
import XCTest

final class LifecycleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10000)

    func testPIDChangeRevokesAuthorityWithoutAction() throws {
        let plan = try LifecyclePlanner.plan(
            state: managedState(pid: "100"),
            status: GuestStatus(state: .running, pid: "101"),
            idleSince: now.addingTimeInterval(-10000),
            now: now,
            policy: IdlePolicy(pauseAfter: 1, stopAfter: 2)
        )

        XCTAssertEqual(plan.state, PowerState())
        XCTAssertEqual(plan.actions, [])
    }

    func testQueuedDemandResumesOnlyManagerPausedRuntime() throws {
        var state = managedState(pid: "200")
        state.pausedByManager = true

        // LeaseStore represents every live granted or queued lease as demand by passing nil.
        let plan = try LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .paused, pid: "200"),
            idleSince: nil,
            now: now,
            policy: IdlePolicy()
        )

        XCTAssertEqual(plan.actions, [.resume])
        XCTAssertTrue(plan.state.pausedByManager)
    }

    func testExpiredDemandUsesPersistedIdleDeadline() throws {
        let plan = try LifecyclePlanner.plan(
            state: managedState(pid: "300"),
            status: GuestStatus(state: .running, pid: "300"),
            idleSince: now.addingTimeInterval(-600),
            now: now,
            policy: IdlePolicy(pauseAfter: 600, stopAfter: 1800)
        )

        XCTAssertEqual(plan.actions, [.pause])
    }

    func testStopDeadlineResumesManagerPauseBeforeGracefulStop() throws {
        var state = managedState(pid: "400")
        state.pausedByManager = true

        let plan = try LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .paused, pid: "400"),
            idleSince: now.addingTimeInterval(-1800),
            now: now,
            policy: IdlePolicy(pauseAfter: 600, stopAfter: 1800)
        )

        XCTAssertEqual(plan.actions, [.resume, .stop])
    }

    func testExternallyPausedRuntimeIsNotResumedOrStopped() throws {
        let state = managedState(pid: "500")
        let plan = try LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .paused, pid: "500"),
            idleSince: now.addingTimeInterval(-10000),
            now: now,
            policy: IdlePolicy(pauseAfter: 1, stopAfter: 2)
        )

        XCTAssertEqual(plan.state, state)
        XCTAssertEqual(plan.actions, [])
    }

    func testExternalResumeSynchronizesPauseMarkerWithoutCommand() throws {
        var state = managedState(pid: "600")
        state.pausedByManager = true

        let plan = try LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .running, pid: "600"),
            idleSince: nil,
            now: now,
            policy: IdlePolicy()
        )

        XCTAssertFalse(plan.state.pausedByManager)
        XCTAssertEqual(plan.actions, [])
    }

    func testPendingShutdownNeverRepeatsStopEvenWhenDemandReturns() throws {
        var state = managedState(pid: "700")
        state.stopRequested = true

        let plan = try LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .running, pid: "700"),
            idleSince: nil,
            now: now,
            policy: IdlePolicy(pauseAfter: 1, stopAfter: 2)
        )

        XCTAssertEqual(plan.state, state)
        XCTAssertEqual(plan.actions, [])
    }

    func testObservedStoppingStateBecomesPendingWithoutAnotherStop() throws {
        let plan = try LifecyclePlanner.plan(
            state: managedState(pid: "750"),
            status: GuestStatus(state: .stopping, pid: "750"),
            idleSince: now.addingTimeInterval(-10000),
            now: now,
            policy: IdlePolicy(pauseAfter: 1, stopAfter: 2)
        )

        XCTAssertTrue(plan.state.stopRequested)
        XCTAssertEqual(plan.actions, [])
    }

    func testStoppedRuntimeRestartsOnlyWithDemand() throws {
        let policy = try IdlePolicy()
        let state = managedState(pid: "800")

        let demanded = LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .stopped, pid: nil),
            idleSince: nil,
            now: now,
            policy: policy
        )
        let idle = LifecyclePlanner.plan(
            state: state,
            status: GuestStatus(state: .stopped, pid: nil),
            idleSince: now,
            now: now,
            policy: policy
        )

        XCTAssertEqual(demanded.state, PowerState())
        XCTAssertEqual(demanded.actions, [.start])
        XCTAssertEqual(idle.state, PowerState())
        XCTAssertEqual(idle.actions, [])
    }

    func testUnownedActiveRuntimeIsNeverAdopted() throws {
        let plan = try LifecyclePlanner.plan(
            state: PowerState(),
            status: GuestStatus(state: .running, pid: "900"),
            idleSince: nil,
            now: now,
            policy: IdlePolicy()
        )

        XCTAssertEqual(plan.state, PowerState())
        XCTAssertEqual(plan.actions, [])
    }

    func testZeroDisablesIdleActionsAndNegativeDurationsFail() throws {
        let plan = try LifecyclePlanner.plan(
            state: managedState(pid: "1000"),
            status: GuestStatus(state: .running, pid: "1000"),
            idleSince: .distantPast,
            now: now,
            policy: IdlePolicy(pauseAfter: 0, stopAfter: 0)
        )

        XCTAssertEqual(plan.actions, [])
        XCTAssertThrowsError(try IdlePolicy(pauseAfter: -1, stopAfter: 0))
        XCTAssertThrowsError(try IdlePolicy(pauseAfter: 0, stopAfter: -1))
    }

    func testLaunchAgentIsOneShotAndCarriesOnlyExplicitPaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-mac-manager-runtime-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try Workspace(vm: "test_vm", root: root)
        let policy = try IdlePolicy(pauseAfter: 12, stopAfter: 34)
        let data = try RuntimeManager.launchAgent(
            workspace: workspace,
            executable: URL(fileURLWithPath: "/opt/tmm/bin/tmm"),
            terminalMac: URL(fileURLWithPath: "/opt/terminal-mac/bin/terminal-mac"),
            policy: policy
        )
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        let plist = try XCTUnwrap(object as? [String: Any])

        XCTAssertEqual(plist["Label"] as? String, "dev.deltaiota.terminal-mac-manager.test_vm")
        XCTAssertEqual(
            plist["ProgramArguments"] as? [String],
            ["/opt/tmm/bin/tmm", "--vm", "test_vm", "reconcile", "--pause-after", "12", "--stop-after", "34"]
        )
        XCTAssertEqual(plist["WatchPaths"] as? [String], [workspace.wakeFile.path])
        let interval = try XCTUnwrap(plist["StartInterval"] as? Int)
        XCTAssertTrue((1 ... 60).contains(interval), "A missed wake should delay reconciliation by at most a minute.")
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["AbandonProcessGroup"] as? Bool, true)
        XCTAssertNil(plist["KeepAlive"])
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(environment["TERMINAL_MAC_HOME"], root.standardizedFileURL.path)
        XCTAssertEqual(environment["TERMINAL_MAC_BIN"], "/opt/terminal-mac/bin/terminal-mac")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.machineDirectory.path))
    }

    private func managedState(pid: String) -> PowerState {
        var state = PowerState()
        state.managedPID = pid
        return state
    }
}
