import Darwin
import Foundation
import ManagerCore
import ManagerMCP
import ManagerRuntime

@main
enum Command {
    static let usage = """
    Usage: tmm [--vm NAME] COMMAND       (default VM: default)

      request runtime|desktop --owner LABEL --reason TEXT [--priority LEVEL] [--ttl SECONDS]
      status                              List active leases, then the queue; no private tokens
      wait ID [--timeout SECONDS]         Wait for a desktop grant (default: 60s)
      inspect TOKEN                       Read a request or lease
      renew TOKEN [--ttl SECONDS]         Extend from now (default: original duration)
      release TOKEN                       Release a grant or cancel a queued request
      action TOKEN VERB [ARGS...]         Run a terminal-mac desktop action under the lease
      priority ID LEVEL                   Reorder a pending ticket, never preempt the holder
      handoff ID                          Ask the current desktop holder to yield
      mcp [--owner LABEL] [--config]      Serve over stdio or print client configuration
      launch-agent [IDLE OPTIONS]         Print a per-user launchd property list
      reconcile [IDLE OPTIONS]            Apply current power demand (for launchd)

    Priority: background, normal, urgent. TTL: 1–86400s (default: 900s).
    Idle options: --pause-after 600 --stop-after 1800 (seconds; 0 disables the action).
    """

    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("tmm: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        var input = Arguments(words: CommandLine.arguments.dropFirst())
        let vm = try input.consume("--vm") ? input.take("VM name") : "default"
        guard let command = input.words.popFirst(), !["--help", "-h", "help"].contains(command) else {
            print(usage)
            return
        }
        let workspace = try Workspace(vm: vm)
        let store = try LeaseStore(workspace: workspace)
        switch command {
        case "action":
            try action(&input, store: store)
        case "mcp":
            try mcp(&input, store: store)
        case "priority", "handoff":
            let id = try input.id()
            if command == "priority" {
                let level = try priority(input.take("priority"))
                try input.expectEnd()
                try store.prioritize(id: id, priority: level)
            } else {
                try input.expectEnd()
                try store.requestHandoff(id: id)
            }
            try emit(store.snapshot())
        case "launch-agent", "reconcile":
            let options = try input.options("--pause-after", "--stop-after")
            let policy = try IdlePolicy(
                pauseAfter: seconds(options["--pause-after"]) ?? 600,
                stopAfter: seconds(options["--stop-after"]) ?? 1800
            )
            if command == "launch-agent" {
                let data = try RuntimeManager.launchAgent(workspace: workspace, executable: executable, policy: policy)
                FileHandle.standardOutput.write(data)
            } else {
                try emit(["vm": vm, "result": RuntimeManager.reconcile(store: store, policy: policy)])
            }
        default:
            try lease(command, input: &input, store: store)
        }
    }

    private static func lease(_ command: String, input: inout Arguments, store: LeaseStore) throws {
        switch command {
        case "request":
            let rawKind = try input.take("kind")
            guard let kind = LeaseKind(rawValue: rawKind) else { throw ManagerError("Expected runtime or desktop.") }
            let options = try input.options("--owner", "--reason", "--priority", "--ttl")
            guard let owner = options["--owner"], let reason = options["--reason"] else {
                throw ManagerError("A request requires --owner and --reason.")
            }
            try emit(store.request(
                kind: kind,
                owner: owner,
                reason: reason,
                priority: priority(options["--priority"] ?? "normal"),
                ttl: seconds(options["--ttl"]) ?? 900
            ))
        case "status":
            try input.expectEnd()
            try emit(store.snapshot())
        case "wait":
            let id = try input.id()
            let timeout = try seconds(input.options("--timeout")["--timeout"]) ?? 60
            try emit(store.waitForGrant(id: id, timeout: timeout))
        case "inspect":
            let token = try input.take("token")
            try input.expectEnd()
            guard let lease = try store.lookup(token: token) else { throw ManagerError("Unknown or expired lease.") }
            try emit(lease)
        case "renew":
            let token = try input.take("token")
            let ttl = try seconds(input.options("--ttl")["--ttl"])
            try emit(store.renew(token: token, ttl: ttl))
        case "release":
            let token = try input.take("token")
            try input.expectEnd()
            try emit(["released": store.release(token: token)])
        default:
            throw ManagerError("Unknown command '\(command)'. Run tmm --help.")
        }
    }

    private static func action(_ input: inout Arguments, store: LeaseStore) throws {
        let workspace = store.workspace
        let vm = workspace.vm
        let token = try input.take("token")
        let verb = try input.take("action")
        let verbs = ["status", "screenshot", "click", "move", "drag", "scroll", "type", "key"]
        // The upstream CLI treats a leading action name as an omitted VM name.
        guard !verbs.contains(vm), vm != "snapshot" else {
            throw ManagerError("Use the MCP bridge for a VM named like a terminal-mac action.")
        }
        guard verbs.contains(verb) else {
            throw ManagerError("Expected a desktop action, not a lifecycle command.")
        }
        try store.withDesktop(token: token) {
            let process = Process()
            process.executableURL = try workspace.terminalMacURL()
            var environment = ProcessInfo.processInfo.environment
            environment["TERMINAL_MAC_HOME"] = workspace.root.path
            process.environment = environment
            var arguments = ["action", vm, verb]
            arguments.append(contentsOf: input.words)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ManagerError("Guest action failed.") }
        }
    }

    private static func mcp(_ input: inout Arguments, store: LeaseStore) throws {
        let workspace = store.workspace
        let leadingConfig = input.consume("--config")
        let owner = try input.consume("--owner") ? input.take("owner") : nil
        let config = leadingConfig || input.consume("--config")
        try input.expectEnd()
        if config {
            var args = ["--vm", workspace.vm, "mcp"]
            if let owner { args += ["--owner", owner] }
            let server: [String: Any] = try [
                "command": executable.path, "args": args,
                "env": [
                    "TERMINAL_MAC_HOME": workspace.root.path,
                    "TERMINAL_MAC_BIN": workspace.terminalMacURL().path,
                ],
            ]
            let data = try JSONSerialization.data(
                withJSONObject: ["mcpServers": ["terminal-mac": server]],
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            FileHandle.standardOutput.write(data)
            print()
        } else {
            try MCPProxy.run(store: store, owner: owner ?? "mcp-\(getpid())")
        }
    }

    private static var executable: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    }

    private static func priority(_ value: String) throws -> Priority {
        guard let level = Priority(rawValue: value)
        else { throw ManagerError("Expected background, normal or urgent.") }
        return level
    }

    private static func seconds(_ value: String?) throws -> Int? {
        guard let value else { return nil }
        guard let number = Int(value) else { throw ManagerError("Expected a whole number of seconds.") }
        return number
    }

    private static func emit(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}

private struct Arguments {
    var words: ArraySlice<String>

    mutating func consume(_ flag: String) -> Bool {
        guard words.first == flag else { return false }
        words.removeFirst()
        return true
    }

    mutating func take(_ name: String) throws -> String {
        guard let value = words.popFirst(), !value.hasPrefix("--") else { throw ManagerError("Missing \(name).") }
        return value
    }

    mutating func id() throws -> Int64 {
        guard let id = try Int64(take("request ID")),
              id > 0 else { throw ManagerError("Expected a positive request ID.") }
        return id
    }

    mutating func options(_ allowed: String...) throws -> [String: String] {
        var options: [String: String] = [:]
        while let flag = words.popFirst() {
            guard allowed.contains(flag), options[flag] == nil else {
                throw ManagerError("Unexpected or repeated option. Run tmm --help.")
            }
            options[flag] = try take("value for \(flag)")
        }
        return options
    }

    func expectEnd() throws {
        guard words.isEmpty else { throw ManagerError("Too many arguments. Run tmm --help.") }
    }
}
