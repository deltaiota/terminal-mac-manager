import Foundation
import ManagerCore

package struct IdlePolicy: Equatable, Sendable {
    package let pauseAfter: Int
    package let stopAfter: Int

    package init(pauseAfter: Int = 600, stopAfter: Int = 1800) throws {
        guard pauseAfter >= 0, stopAfter >= 0 else {
            throw ManagerError("Idle policy durations must be nonnegative seconds; zero disables an action.")
        }
        self.pauseAfter = pauseAfter
        self.stopAfter = stopAfter
    }
}

struct GuestStatus: Equatable, Sendable {
    enum State: String, Sendable {
        case stopped, running, paused, stopping, unknown
    }

    let state: State
    let pid: String?
}

enum LifecycleAction: String, Sendable {
    case start, pause, resume, stop
}

struct LifecyclePlan: Equatable, Sendable {
    let state: PowerState
    let actions: [LifecycleAction]
    let explanation: String
}

enum LifecyclePlanner {
    static func plan(
        state original: PowerState,
        status: GuestStatus,
        idleSince: Date?,
        now: Date,
        policy: IdlePolicy
    ) -> LifecyclePlan {
        var state = original
        func plan(_ actions: [LifecycleAction], _ explanation: String) -> LifecyclePlan {
            LifecyclePlan(state: state, actions: actions, explanation: explanation)
        }

        if status.state == .stopped {
            state = PowerState()
            return idleSince == nil ? plan([.start], "A lease needs this VM.") : plan([], "Stopped.")
        }
        guard let managedPID = state.managedPID else {
            return plan([], "Externally started VM; power management disabled.")
        }
        guard status.pid == managedPID else {
            state = PowerState()
            return plan([], "New runtime detected; relinquished power management.")
        }
        if state.stopRequested || status.state == .stopping {
            state.stopRequested = true
            return plan([], "Graceful shutdown pending.")
        }
        if status.state == .running { state.pausedByManager = false }
        if status.state == .paused, !state.pausedByManager { return plan([], "Paused by the user.") }
        guard status.state == .running || status.state == .paused else { return plan([], "VM not ready.") }

        guard let idleSince else {
            return status.state == .paused ? plan([.resume], "New lease.") : plan([], "Running.")
        }
        let idle = now.timeIntervalSince(idleSince)
        if policy.stopAfter > 0, idle >= Double(policy.stopAfter) {
            return plan(status.state == .paused ? [.resume, .stop] : [.stop], "Stop deadline reached.")
        }
        if policy.pauseAfter > 0, idle >= Double(policy.pauseAfter), status.state == .running {
            return plan([.pause], "Pause deadline reached.")
        }
        return plan([], "No lifecycle transition due.")
    }
}

package enum RuntimeManager {
    package static func reconcile(store: LeaseStore, policy: IdlePolicy) throws -> String {
        // Save a successful resume even if the following graceful shutdown request fails.
        let outcome: Result<String, Error> = try store.withPowerState { state, idleSince, now in
            if idleSince != nil, state.managedPID == nil { return .success("Idle; no managed runtime.") }
            return Result {
                try store.workspace.withGuestLock {
                    let terminalMac = try TerminalMacClient(workspace: store.workspace)
                    let status = try terminalMac.status()
                    let plan = LifecyclePlanner.plan(
                        state: state,
                        status: status,
                        idleSince: idleSince,
                        now: now,
                        policy: policy
                    )
                    return try terminalMac.apply(plan, to: &state)
                }
            }
        }
        return try outcome.get()
    }

    package static func launchAgent(workspace: Workspace, executable: URL, policy: IdlePolicy) throws -> Data {
        let terminalMac = try workspace.terminalMacURL()
        return try launchAgent(
            workspace: workspace,
            executable: executable,
            terminalMac: terminalMac,
            policy: policy
        )
    }

    package static func launchAgent(
        workspace: Workspace,
        executable: URL,
        terminalMac: URL,
        policy: IdlePolicy
    ) throws -> Data {
        guard executable.isFileURL, executable.path.hasPrefix("/"),
              terminalMac.isFileURL, terminalMac.path.hasPrefix("/")
        else {
            throw ManagerError("LaunchAgent executables must use absolute file paths.")
        }

        let plist: [String: Any] = [
            "Label": "dev.deltaiota.terminal-mac-manager.\(workspace.vm)",
            "ProgramArguments": [
                executable.standardizedFileURL.path,
                "--vm", workspace.vm,
                "reconcile",
                "--pause-after", String(policy.pauseAfter),
                "--stop-after", String(policy.stopAfter),
            ],
            "EnvironmentVariables": [
                "TERMINAL_MAC_HOME": workspace.root.path,
                "TERMINAL_MAC_BIN": terminalMac.standardizedFileURL.path,
            ],
            "WatchPaths": [workspace.wakeFile.path],
            // Follow up on expiry and shutdown even if no new request touches the wake file.
            "StartInterval": 60,
            "RunAtLoad": true,
            "AbandonProcessGroup": true,
            "ProcessType": "Background",
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
    }
}

private struct TerminalMacClient {
    let workspace: Workspace
    let executable: URL

    init(workspace: Workspace) throws {
        self.workspace = workspace
        executable = try workspace.terminalMacURL()
    }

    func status() throws -> GuestStatus {
        try decodeStatus(run("status"))
    }

    func apply(_ plan: LifecyclePlan, to state: inout PowerState) throws -> String {
        state = plan.state
        guard !plan.actions.isEmpty else { return "VM '\(workspace.vm)': \(plan.explanation)" }
        var completed: [String] = []
        for action in plan.actions {
            switch action {
            case .start:
                let started = try decodeStatus(run("start"))
                guard started.state == .running, let pid = started.pid else {
                    return "Could not verify a new runtime; power management remains disabled."
                }
                state.managedPID = pid
                completed.append("started (PID \(pid))")
            case .pause:
                _ = try run("pause")
                state.pausedByManager = true
                completed.append("paused")
            case .resume:
                _ = try run("resume")
                state.pausedByManager = false
                completed.append("resumed")
            case .stop:
                if plan.state.pausedByManager {
                    let resumed = try status()
                    guard resumed.state == .running, resumed.pid == state.managedPID else {
                        return "Runtime changed after resume; skipped shutdown."
                    }
                }
                _ = try run("stop")
                state.stopRequested = true
                completed.append("requested graceful shutdown")
            }
        }
        return "VM '\(workspace.vm)' \(completed.joined(separator: ", "))."
    }

    private func run(_ command: String) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = [command, workspace.vm]
        var environment = ProcessInfo.processInfo.environment
        environment["TERMINAL_MAC_HOME"] = workspace.root.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let output = Pipe()
        // Keep diagnostics separate from JSON; drain stdout before waiting for child exit.
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            throw ManagerError("Cannot run terminal-mac \(command): \(error.localizedDescription)")
        }
        let stdout = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw ManagerError("terminal-mac \(command) failed with exit status \(process.terminationStatus).")
        }
        return stdout
    }

    private func decodeStatus(_ data: Data) throws -> GuestStatus {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let values = object as? [String: Any],
              let rawState = values["state"] as? String
        else {
            throw ManagerError("terminal-mac returned an invalid lifecycle response.")
        }
        let state = GuestStatus.State(rawValue: rawState) ?? .unknown
        let pid = values["pid"] as? String
        if let pid, !isValidPID(pid) {
            throw ManagerError("terminal-mac returned an invalid VM PID.")
        }
        return GuestStatus(state: state, pid: pid)
    }

    private func isValidPID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let pid = UInt64(value) else { return false }
        return pid > 0
    }
}
