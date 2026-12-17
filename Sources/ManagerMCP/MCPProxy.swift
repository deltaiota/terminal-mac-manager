import Foundation
import ManagerCore

package enum MCPProxy {
    package static func run(store: LeaseStore, owner: String) throws {
        let upstream = try ProcessUpstream(workspace: store.workspace)
        let session = Session(store: store, owner: owner, upstream: upstream)
        defer {
            session.close()
            upstream.close()
        }

        let reader = LineReader(FileHandle.standardInput)
        while let line = reader.next() {
            if let response = try session.handle(line) {
                try writeLine(response, to: FileHandle.standardOutput)
            }
        }
    }

    static let leaseInstructions = """
    This server coordinates shared access to the virtual Mac. Call `lease_request` for a desktop \
    lease before screenshot or input tools; a queued lease cannot use the desktop until it becomes \
    granted. A runtime lease keeps the VM in demand but does not grant desktop access. Renew leases \
    while work continues and release both kinds promptly when finished. Each connection owns at most \
    one request of each kind; lease tokens are kept inside this bridge.
    """

    static var leaseTools: [[String: Any]] { [
        [
            "name": "lease_request",
            "description": "Request a runtime or desktop lease. Repeating a request returns the existing lease.",
            "inputSchema": schema([
                "kind": ["type": "string", "enum": ["runtime", "desktop"]],
                "reason": ["type": "string", "minLength": 1],
                "priority": ["type": "string", "enum": ["background", "normal", "urgent"], "default": "normal"],
                "ttl": ["type": "integer", "minimum": 1, "maximum": 86400, "default": 900],
            ], required: ["kind", "reason"]),
        ],
        [
            "name": "lease_status",
            "description": "List this connection's granted and queued leases.",
            "inputSchema": schema([:]),
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "lease_renew",
            "description": "Renew this connection's request of the given kind, optionally changing its TTL.",
            "inputSchema": schema([
                "kind": ["type": "string", "enum": ["runtime", "desktop"]],
                "ttl": ["type": "integer", "minimum": 1, "maximum": 86400],
            ], required: ["kind"]),
        ],
        [
            "name": "lease_release",
            "description": "Release this connection's request of the given kind.",
            "inputSchema": schema([
                "kind": ["type": "string", "enum": ["runtime", "desktop"]],
            ], required: ["kind"]),
        ],
    ] }

    private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }
}

extension MCPProxy {
    final class Session {
        private let store: LeaseStore
        private let owner: String
        private let upstream: any Upstream
        private var tokens: [LeaseKind: String] = [:]

        init(store: LeaseStore, owner: String, upstream: any Upstream) {
            self.store = store
            self.owner = owner
            self.upstream = upstream
        }

        func handle(_ line: Data) throws -> Data? {
            let object: Any
            do {
                object = try JSONSerialization.jsonObject(with: line)
            } catch {
                return try response(id: NSNull(), errorCode: -32700, message: "Parse error")
            }
            guard let request = object as? [String: Any] else {
                return try response(id: NSNull(), errorCode: -32600, message: "Invalid Request")
            }

            let hasID = request.keys.contains("id")
            let id = request["id"] ?? NSNull()
            let validID = !hasID || id is String || Self.integer(id) != nil
            guard validID, request["jsonrpc"] as? String == "2.0",
                  let method = request["method"] as? String, !method.isEmpty
            else {
                return try response(id: validID ? id : NSNull(), errorCode: -32600, message: "Invalid Request")
            }

            if !hasID {
                if method == "notifications/initialized" {
                    try upstream.notify(line)
                }
                return nil
            }

            switch method {
            case "initialize":
                return try extendInitialize(upstream.request(line))
            case "ping":
                return try upstream.request(line)
            case "tools/list":
                return try extendTools(upstream.request(line))
            case "tools/call":
                return try call(request: request, original: line, id: id)
            default:
                return try response(id: id, errorCode: -32601, message: "Method not found")
            }
        }

        func close() {
            for token in tokens.values {
                _ = try? store.release(token: token)
            }
            tokens.removeAll(keepingCapacity: false)
        }

        private func call(request: [String: Any], original: Data, id: Any) throws -> Data {
            let params = request["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]

            if name.hasPrefix("lease_") {
                do {
                    let value: any Encodable
                    switch name {
                    case "lease_request": value = try requestLease(arguments)
                    case "lease_status": value = try ownLeases()
                    case "lease_renew": value = try renewLease(arguments)
                    case "lease_release": value = try releaseLease(arguments)
                    default: throw ManagerError("Unknown lease tool: \(name)")
                    }
                    return try toolResponse(id: id, value: value)
                } catch {
                    return try toolError(id: id, error)
                }
            }

            if name == "status" {
                return try upstream.request(original)
            }

            guard let token = tokens[.desktop] else {
                return try toolError(
                    id: id,
                    ManagerError("Request a desktop lease before using '\(name.isEmpty ? "this tool" : name)'.")
                )
            }
            let reply: Result<Data, Error>
            do {
                reply = try store.withDesktop(token: token) { Result { try upstream.request(original) } }
            } catch {
                return try toolError(id: id, error)
            }
            return try reply.get()
        }

        private func requestLease(_ arguments: [String: Any]) throws -> Lease {
            let kind = try leaseKind(arguments)
            guard let reason = arguments["reason"] as? String, !reason.isEmpty else {
                throw ManagerError("Missing non-empty 'reason'.")
            }
            let priority: Priority
            if let raw = arguments["priority"] {
                guard let text = raw as? String, let parsed = Priority(rawValue: text) else {
                    throw ManagerError("'priority' must be background, normal or urgent.")
                }
                priority = parsed
            } else {
                priority = .normal
            }
            let ttl = try optionalInteger(arguments, key: "ttl") ?? 900
            if let token = tokens[kind] {
                if let lease = try store.lookup(token: token) {
                    return lease
                }
                tokens.removeValue(forKey: kind)
            }
            let ticket = try store.request(kind: kind, owner: owner, reason: reason, priority: priority, ttl: ttl)
            tokens[kind] = ticket.token
            return ticket.lease
        }

        private func ownLeases() throws -> [Lease] {
            var leases: [Lease] = []
            for kind in LeaseKind.allCases {
                guard let token = tokens[kind] else { continue }
                if let lease = try store.lookup(token: token) {
                    leases.append(lease)
                } else {
                    tokens.removeValue(forKey: kind)
                }
            }
            return leases
        }

        private func renewLease(_ arguments: [String: Any]) throws -> Lease {
            let kind = try leaseKind(arguments)
            guard let token = tokens[kind] else {
                throw ManagerError("This connection has no \(kind.rawValue) lease to renew.")
            }
            let ttl = try optionalInteger(arguments, key: "ttl")
            return try store.renew(token: token, ttl: ttl)
        }

        private func releaseLease(_ arguments: [String: Any]) throws -> [String: String] {
            let kind = try leaseKind(arguments)
            guard let token = tokens[kind] else {
                return ["kind": kind.rawValue, "state": "missing"]
            }
            let released = try store.release(token: token)
            tokens.removeValue(forKey: kind)
            return ["kind": kind.rawValue, "state": released ? "released" : "missing"]
        }

        private func leaseKind(_ arguments: [String: Any]) throws -> LeaseKind {
            guard let raw = arguments["kind"] as? String, let kind = LeaseKind(rawValue: raw) else {
                throw ManagerError("'kind' must be runtime or desktop.")
            }
            return kind
        }

        private static func integer(_ raw: Any) -> Int? {
            // JSON numbers 0 and 1 can also bridge to Bool on Darwin.
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return Int(exactly: number)
        }

        private func optionalInteger(_ arguments: [String: Any], key: String) throws -> Int? {
            guard let raw = arguments[key] else { return nil }
            guard let value = Self.integer(raw) else { throw ManagerError("'\(key)' must be an integer.") }
            return value
        }

        private func extendInitialize(_ data: Data) throws -> Data {
            try modifyResult(data) { result in
                let native = result["instructions"] as? String
                result["instructions"] = [native, MCPProxy.leaseInstructions]
                    .compactMap(\.self)
                    .joined(separator: "\n\n")
            }
        }

        private func extendTools(_ data: Data) throws -> Data {
            try modifyResult(data) { result in
                var tools = result["tools"] as? [[String: Any]] ?? []
                let names = Set(tools.compactMap { $0["name"] as? String })
                tools.append(contentsOf: MCPProxy.leaseTools.filter { tool in
                    guard let name = tool["name"] as? String else { return false }
                    return !names.contains(name)
                })
                result["tools"] = tools
            }
        }

        private func modifyResult(_ data: Data, _ body: (inout [String: Any]) -> Void) throws -> Data {
            guard var envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ManagerError("terminal-mac returned an invalid MCP response.")
            }
            guard var result = envelope["result"] as? [String: Any] else { return data }
            body(&result)
            envelope["result"] = result
            return try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        }

        private func toolResponse(id: Any, value: any Encodable) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            // JSONEncoder guarantees UTF-8.
            let text = try String(data: encoder.encode(value), encoding: .utf8)!
            return try MCPProxy.encode([
                "jsonrpc": "2.0",
                "id": id,
                "result": ["content": [["type": "text", "text": text]]],
            ])
        }

        private func toolError(id: Any, _ error: Error) throws -> Data {
            try MCPProxy.encode([
                "jsonrpc": "2.0",
                "id": id,
                "result": [
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true,
                ],
            ])
        }

        private func response(id: Any, errorCode: Int, message: String) throws -> Data {
            try MCPProxy.encode([
                "jsonrpc": "2.0",
                "id": id,
                "error": ["code": errorCode, "message": message],
            ])
        }
    }
}

extension MCPProxy {
    protocol Upstream: AnyObject {
        func request(_ line: Data) throws -> Data
        func notify(_ line: Data) throws
    }

    final class ProcessUpstream: Upstream {
        private let process: Process
        private let input: FileHandle
        private let output: LineReader

        init(workspace: Workspace) throws {
            let process = Process()
            let inputPipe = Pipe()
            let outputPipe = Pipe()
            process.executableURL = try workspace.terminalMacURL()
            process.arguments = ["mcp", workspace.vm]
            var environment = ProcessInfo.processInfo.environment
            environment["TERMINAL_MAC_HOME"] = workspace.root.path
            process.environment = environment
            process.standardInput = inputPipe
            process.standardOutput = outputPipe
            process.standardError = FileHandle.standardError
            try process.run()

            self.process = process
            input = inputPipe.fileHandleForWriting
            output = LineReader(outputPipe.fileHandleForReading)
        }

        func request(_ line: Data) throws -> Data {
            try MCPProxy.writeLine(line, to: input)
            guard let response = output.next() else {
                throw ManagerError("terminal-mac MCP exited before replying.")
            }
            return response
        }

        func notify(_ line: Data) throws {
            try MCPProxy.writeLine(line, to: input)
        }

        func close() {
            try? input.close()
            if process.isRunning { process.terminate() }
        }
    }

    final class LineReader {
        private let handle: FileHandle
        private var buffer = Data()

        init(_ handle: FileHandle) {
            self.handle = handle
        }

        func next() -> Data? {
            var scanned = 0
            while true {
                if let newline = buffer.dropFirst(scanned).firstIndex(of: 0x0A) {
                    var line = buffer[..<newline]
                    buffer = buffer[buffer.index(after: newline)...]
                    if line.last == 0x0D { line.removeLast() }
                    return line
                }
                // read(upToCount:) can wait for the whole count or EOF on a macOS pipe.
                // MCP peers keep the pipe open while waiting for our reply.
                let chunk = handle.availableData
                if chunk.isEmpty {
                    guard !buffer.isEmpty else { return nil }
                    defer { buffer.removeAll(keepingCapacity: false) }
                    var line = buffer
                    if line.last == 0x0D { line.removeLast() }
                    return line
                }
                scanned = buffer.count
                if buffer.isEmpty { buffer = chunk } else { buffer.append(chunk) }
            }
        }
    }

    private static func writeLine(_ line: Data, to handle: FileHandle) throws {
        try handle.write(contentsOf: line)
        try handle.write(contentsOf: Data([0x0A]))
    }

    private static func encode(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
