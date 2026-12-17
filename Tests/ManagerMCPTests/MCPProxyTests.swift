import Foundation
import ManagerCore
@testable import ManagerMCP
import XCTest

final class MCPProxyTests: XCTestCase {
    func testExtendsNativeHandshakeAndToolSchemas() throws {
        let fixture = try Fixture()
        let upstream = StubUpstream { line in
            let request = try Self.object(line)
            let result: [String: Any]
            switch request["method"] as? String {
            case "initialize":
                result = [
                    "protocolVersion": "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "terminal-mac", "version": "0.2.0-6"],
                    "instructions": "Native instructions.",
                ]
            case "tools/list":
                let screenshot: [String: Any] = [
                    "name": "screenshot",
                    "description": "native",
                    "inputSchema": ["type": "object", "properties": [String: Any]()],
                ]
                result = ["tools": [screenshot]]
            default:
                throw ManagerError("Unexpected upstream request")
            }
            return try Self.data(["jsonrpc": "2.0", "id": XCTUnwrap(request["id"]), "result": result])
        }
        let session = MCPProxy.Session(store: fixture.store, owner: "client-a", upstream: upstream)
        defer { session.close() }

        let initialize = try XCTUnwrap(try session.handle(Self.request(
            "initialize",
            id: 1,
            params: ["protocolVersion": "2025-06-18"]
        )))
        let initializeResult = try Self.result(initialize)
        XCTAssertEqual((initializeResult["serverInfo"] as? [String: Any])?["version"] as? String, "0.2.0-6")
        let instructions = try XCTUnwrap(initializeResult["instructions"] as? String)
        XCTAssertTrue(instructions.contains("Native instructions."))
        XCTAssertTrue(instructions.contains("lease_request"))

        let list = try XCTUnwrap(try session.handle(Self.request("tools/list", id: "list")))
        let tools = try XCTUnwrap(try Self.result(list)["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.first?["description"] as? String, "native")
        XCTAssertEqual(
            Set(tools.compactMap { $0["name"] as? String }),
            Set(["screenshot", "lease_request", "lease_status", "lease_renew", "lease_release"])
        )
        let requestTool = try XCTUnwrap(tools.first { $0["name"] as? String == "lease_request" })
        let requestSchema = try XCTUnwrap(requestTool["inputSchema"] as? [String: Any])
        XCTAssertEqual(Set(requestSchema["required"] as? [String] ?? []), Set(["kind", "reason"]))
        XCTAssertEqual(upstream.requests.count, 2)
    }

    func testRejectsUnknownMethodsAndOnlyForwardsInitializedNotifications() throws {
        let fixture = try Fixture()
        let upstream = StubUpstream { _ in throw ManagerError("Unexpected upstream request") }
        let session = MCPProxy.Session(store: fixture.store, owner: "client-a", upstream: upstream)
        defer { session.close() }
        let unknown = try XCTUnwrap(try session.handle(Self.request("resources/list", id: 3)))
        XCTAssertEqual(try (Self.object(unknown)["error"] as? [String: Any])?["code"] as? Int, -32601)
        XCTAssertTrue(upstream.requests.isEmpty)

        XCTAssertNil(try session.handle(Self.request("notifications/progress", id: nil)))
        XCTAssertEqual(upstream.notifications.count, 0)
        XCTAssertNil(try session.handle(Self.request("notifications/initialized", id: nil)))
        XCTAssertEqual(upstream.notifications.count, 1)

        let parseError = try XCTUnwrap(try session.handle(Data("not json".utf8)))
        XCTAssertEqual(try (Self.object(parseError)["error"] as? [String: Any])?["code"] as? Int, -32700)
    }

    func testOpenPipeDeliversShortRequestsAndPreservesPartialNextLine() throws {
        let pipe = Pipe()
        let input = pipe.fileHandleForReading
        let output = pipe.fileHandleForWriting
        let received = expectation(description: "First request delivered before closing stdin")
        let finished = expectation(description: "Second request and EOF")
        DispatchQueue.global().async {
            let reader = MCPProxy.LineReader(input)
            XCTAssertEqual(reader.next(), Data("first".utf8))
            received.fulfill()
            XCTAssertEqual(reader.next(), Data("second".utf8))
            XCTAssertNil(reader.next())
            finished.fulfill()
        }
        try output.write(contentsOf: Data("first\r\nsec".utf8))
        wait(for: [received], timeout: 2)
        try output.write(contentsOf: Data("ond\n".utf8))
        try output.close()
        wait(for: [finished], timeout: 2)
    }

    func testDesktopCallsRequireGrantedLeaseAndPreserveNativeContent() throws {
        let fixture = try Fixture()
        let content = [
            ["type": "image", "data": "AQID", "mimeType": "image/jpeg"],
            ["type": "text", "text": "Screen: 100×80."],
        ]
        let nativeReply = try Self.data(["jsonrpc": "2.0", "id": 4, "result": ["content": content]])
        let nativeError = try Self.data([
            "jsonrpc": "2.0", "id": 5,
            "result": [
                "content": [["type": "text", "text": "Guest helper is unavailable."]],
                "isError": true,
            ],
        ])
        let upstream = StubUpstream { line in
            let request = try Self.object(line)
            let params = request["params"] as? [String: Any]
            return (params?["name"] as? String) == "key" ? nativeError : nativeReply
        }
        let session = MCPProxy.Session(store: fixture.store, owner: "client-a", upstream: upstream)
        defer { session.close() }

        let denied = try XCTUnwrap(try session.handle(Self.toolCall("screenshot", id: 1)))
        XCTAssertEqual(try Self.toolIsError(denied), true)
        XCTAssertEqual(upstream.requests.count, 0)

        let leaseResponse = try XCTUnwrap(try session.handle(Self.toolCall(
            "lease_request", id: 2,
            arguments: ["kind": "desktop", "reason": "inspect settings", "priority": "urgent", "ttl": 60]
        )))
        let lease = try Self.toolJSON(leaseResponse)
        XCTAssertEqual(lease["kind"] as? String, "desktop")
        XCTAssertEqual(lease["state"] as? String, "granted")
        XCTAssertNil(lease["token"])

        let forwarded = try XCTUnwrap(try session.handle(Self.toolCall("screenshot", id: 4)))
        XCTAssertEqual(forwarded, nativeReply)
        XCTAssertEqual(upstream.requests.count, 1)

        let errored = try XCTUnwrap(try session.handle(Self.toolCall("key", id: 5, arguments: ["key": "return"])))
        XCTAssertEqual(errored, nativeError)
        XCTAssertEqual(upstream.requests.count, 2)

        session.close()
        XCTAssertTrue(try fixture.store.snapshot().isEmpty)
    }

    func testQueuedRequestIsStableAndCannotReachUpstreamUntilGranted() throws {
        let fixture = try Fixture()
        let blocker = try fixture.store.request(kind: .desktop, owner: "other", reason: "first")
        let upstream = StubUpstream { line in
            let request = try Self.object(line)
            return try Self.data([
                "jsonrpc": "2.0", "id": request["id"]!,
                "result": ["content": [["type": "text", "text": "Done."]]],
            ])
        }
        let session = MCPProxy.Session(store: fixture.store, owner: "client-b", upstream: upstream)
        defer { session.close() }

        let first = try Self.toolJSON(XCTUnwrap(try session.handle(Self.toolCall(
            "lease_request", id: 1, arguments: ["kind": "desktop", "reason": "second"]
        ))))
        XCTAssertEqual(first["state"] as? String, "queued")
        let duplicate = try Self.toolJSON(XCTUnwrap(try session.handle(Self.toolCall(
            "lease_request", id: 2, arguments: ["kind": "desktop", "reason": "replacement ignored"]
        ))))
        XCTAssertEqual(duplicate["id"] as? Int, first["id"] as? Int)
        XCTAssertEqual(try fixture.store.snapshot().count, 2)

        let queuedCall = try XCTUnwrap(try session.handle(Self.toolCall("click", id: 3, arguments: ["x": 1, "y": 2])))
        XCTAssertEqual(try Self.toolIsError(queuedCall), true)
        XCTAssertEqual(upstream.requests.count, 0)

        XCTAssertTrue(try fixture.store.release(token: blocker.token))
        let grantedCall = try XCTUnwrap(try session.handle(Self.toolCall("click", id: 4, arguments: ["x": 1, "y": 2])))
        XCTAssertEqual(try Self.toolIsError(grantedCall), false)
        XCTAssertEqual(upstream.requests.count, 1)
    }

    func testRenewStatusAndReleaseStayScopedToConnection() throws {
        let fixture = try Fixture()
        let upstream = StubUpstream { _ in
            XCTFail("Lease tools must not reach terminal-mac")
            return Data()
        }
        let session = MCPProxy.Session(store: fixture.store, owner: "client-c", upstream: upstream)
        defer { session.close() }

        _ = try XCTUnwrap(try session.handle(Self.toolCall(
            "lease_request", id: 1, arguments: ["kind": "runtime", "reason": "keep awake", "ttl": 60]
        )))
        let renewed = try Self.toolJSON(XCTUnwrap(try session.handle(Self.toolCall(
            "lease_renew", id: 2, arguments: ["kind": "runtime", "ttl": 120]
        ))))
        XCTAssertEqual(renewed["ttl"] as? Int, 120)
        XCTAssertEqual(renewed["state"] as? String, "granted")

        let statusReply = try XCTUnwrap(try session.handle(Self.toolCall("lease_status", id: 3)))
        let statusResult = try Self.result(statusReply)
        let statusContent = try XCTUnwrap(statusResult["content"] as? [[String: Any]])
        let statusText = try XCTUnwrap(statusContent.first?["text"] as? String)
        let leases = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(statusText.utf8)) as? [[String: Any]])
        XCTAssertEqual(leases.count, 1)
        XCTAssertEqual(leases.first?["kind"] as? String, "runtime")

        let released = try Self.toolJSON(XCTUnwrap(try session.handle(Self.toolCall(
            "lease_release", id: 4, arguments: ["kind": "runtime"]
        ))))
        XCTAssertEqual(released["state"] as? String, "released")
        XCTAssertTrue(try fixture.store.snapshot().isEmpty)
        XCTAssertTrue(upstream.requests.isEmpty)
    }

    func testStatusIsSafeWithoutLeaseAndInvalidLeaseInputStaysLocal() throws {
        let fixture = try Fixture()
        let upstream = StubUpstream { line in
            let request = try Self.object(line)
            return try Self.data([
                "jsonrpc": "2.0", "id": request["id"]!,
                "result": ["content": [["type": "text", "text": "VM is running."]]],
            ])
        }
        let session = MCPProxy.Session(store: fixture.store, owner: "client-c", upstream: upstream)
        defer { session.close() }

        let status = try XCTUnwrap(try session.handle(Self.toolCall("status", id: 1)))
        XCTAssertEqual(try Self.toolIsError(status), false)
        XCTAssertEqual(upstream.requests.count, 1)

        let invalid = try XCTUnwrap(try session.handle(Self.toolCall(
            "lease_request", id: 2,
            arguments: ["kind": "runtime", "reason": "keep awake", "ttl": 1.5]
        )))
        XCTAssertEqual(try Self.toolIsError(invalid), true)
        XCTAssertEqual(upstream.requests.count, 1)
        XCTAssertTrue(try fixture.store.snapshot().isEmpty)
    }

    func testIntegerIDsAndOneSecondTTLDoNotBridgeToBoolean() throws {
        let fixture = try Fixture()
        let upstream = StubUpstream { _ in throw ManagerError("Unexpected native call") }
        let session = MCPProxy.Session(store: fixture.store, owner: "client", upstream: upstream)
        defer { session.close() }
        let invalidValues: [Any] = [true, 1.5, 1e40]
        for invalid in invalidValues {
            let response = try XCTUnwrap(try session.handle(Self.toolCall(
                "lease_request", id: 0, arguments: ["kind": "desktop", "reason": "preview", "ttl": invalid]
            )))
            XCTAssertTrue(try Self.toolIsError(response))
        }
        let response = try XCTUnwrap(try session.handle(Self.toolCall(
            "lease_request", id: 1, arguments: ["kind": "desktop", "reason": "preview", "ttl": 1]
        )))
        XCTAssertEqual(try Self.toolJSON(response)["state"] as? String, "granted")
    }
}

extension MCPProxyTests {
    private final class StubUpstream: MCPProxy.Upstream {
        let handler: (Data) throws -> Data
        var requests: [Data] = []
        var notifications: [Data] = []

        init(handler: @escaping (Data) throws -> Data) {
            self.handler = handler
        }

        func request(_ line: Data) throws -> Data {
            requests.append(line)
            return try handler(line)
        }

        func notify(_ line: Data) throws {
            notifications.append(line)
        }
    }

    private final class Fixture {
        let root: URL
        let store: LeaseStore

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let workspace = try Workspace(vm: "mcp-test", root: root)
            try FileManager.default.createDirectory(at: workspace.machineDirectory, withIntermediateDirectories: true)
            store = try LeaseStore(workspace: workspace)
        }

        deinit {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func request(_ method: String, id: Any?, params: [String: Any] = [:]) throws -> Data {
        var value: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let id { value["id"] = id }
        if !params.isEmpty { value["params"] = params }
        return try data(value)
    }

    private static func toolCall(_ name: String, id: Any, arguments: [String: Any] = [:]) throws -> Data {
        try request("tools/call", id: id, params: ["name": name, "arguments": arguments])
    }

    private static func data(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func result(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try object(data)["result"] as? [String: Any])
    }

    private static func toolIsError(_ data: Data) throws -> Bool {
        try (result(data)["isError"] as? Bool) ?? false
    }

    private static func toolJSON(_ data: Data) throws -> [String: Any] {
        let result = try result(data)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}
