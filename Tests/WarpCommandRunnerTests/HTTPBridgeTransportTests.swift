import XCTest
import Foundation
import Logging
@testable import WarpCommandRunner

#if os(macOS)
final class HTTPBridgeTransportTests: XCTestCase {
    func testDuplicateJSONRPCIdsDoNotLeakContinuation() async throws {
        let bridge = HTTPBridgeTransport(logger: Logger(label: "wcr-bridge-dup"))
        let pump = Task {
            do {
                for try await data in await bridge.receive() {
                    let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                    let reply: [String: Any] = [
                        "jsonrpc": "2.0",
                        "id": obj["id"] as Any,
                        "result": ["ok": true],
                    ]
                    try await bridge.send(JSONSerialization.data(withJSONObject: reply))
                }
            } catch {
                // disconnect finishes the stream
            }
        }
        defer {
            pump.cancel()
            Task { await bridge.disconnect() }
        }

        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "ping",
        ])
        let firstTask = Task { try await bridge.handle(body: body, token: Self.dummyToken) }
        let secondTask = Task { try await bridge.handle(body: body, token: Self.dummyToken) }
        let firstReply = try await firstTask.value
        let secondReply = try await secondTask.value
        let r1 = try XCTUnwrap(firstReply)
        let r2 = try XCTUnwrap(secondReply)
        XCTAssertEqual(Self.jsonId(r1), 1)
        XCTAssertEqual(Self.jsonId(r2), 1)
        let leftover = await bridge.pendingCount()
        XCTAssertEqual(leftover, 0)
    }

    func testPendingRequestTimesOutWithJSONRPCError() async throws {
        let bridge = HTTPBridgeTransport(
            logger: Logger(label: "wcr-bridge-timeout"),
            requestTimeoutNanoseconds: 80_000_000
        )
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 7,
            "method": "ping",
        ])
        let maybeData = try await bridge.handle(body: body, token: Self.dummyToken)
        let data = try XCTUnwrap(maybeData)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let error = obj["error"] as? [String: Any]
        XCTAssertEqual((error?["code"] as? NSNumber)?.intValue, -32000)
        XCTAssertEqual((obj["id"] as? NSNumber)?.intValue, 7)
        let leftover = await bridge.pendingCount()
        XCTAssertEqual(leftover, 0)
        await bridge.disconnect()
    }

    func testBatchAndNonObjectPayloadsAreInvalidRequest() async throws {
        let bridge = HTTPBridgeTransport(logger: Logger(label: "wcr-bridge-batch"))
        let token = Self.dummyToken
        let batch = try JSONSerialization.data(withJSONObject: [
            ["jsonrpc": "2.0", "id": 1, "method": "ping"],
        ])
        do {
            _ = try await bridge.handle(body: batch, token: token)
            XCTFail("batch must fail")
        } catch HTTPBridgeError.invalidRequest {
            // expected
        }
        do {
            _ = try await bridge.handle(body: Data("[]".utf8), token: token)
            XCTFail("empty batch must fail")
        } catch HTTPBridgeError.invalidRequest {
            // expected
        }
        do {
            _ = try await bridge.handle(body: Data("1".utf8), token: token)
            XCTFail("bare number must fail")
        } catch HTTPBridgeError.invalidRequest {
            // expected
        }
        do {
            _ = try await bridge.handle(body: Data("{".utf8), token: token)
            XCTFail("truncated JSON must fail")
        } catch HTTPBridgeError.invalidJSON {
            // expected
        }
        let leftover = await bridge.pendingCount()
        XCTAssertEqual(leftover, 0)
        await bridge.disconnect()
    }

    func testMalformedJSONRPCObjectsRejectedWithoutLeakingWaiters() async throws {
        let bridge = HTTPBridgeTransport(logger: Logger(label: "wcr-bridge-malformed"))
        let token = Self.dummyToken
        for payload in ["{}", "{\"id\":1}", "{\"jsonrpc\":\"2.0\",\"id\":1}", "{\"jsonrpc\":\"1.0\",\"method\":\"ping\"}"] {
            do {
                _ = try await bridge.handle(body: Data(payload.utf8), token: token)
                XCTFail("malformed payload must fail: \(payload)")
            } catch HTTPBridgeError.invalidRequest {
                // expected
            }
        }
        let leftover = await bridge.pendingCount()
        XCTAssertEqual(leftover, 0)
        await bridge.disconnect()
    }

    func testConcurrentInitializeCoalescesIntoSingleUpstreamCall() async throws {
        let bridge = HTTPBridgeTransport(logger: Logger(label: "wcr-bridge-init"))
        actor Counter { var n = 0; func inc() { n += 1 }; func value() -> Int { n } }
        let counter = Counter()
        let pump = Task {
            for try await data in await bridge.receive() {
                await counter.inc()
                try await Task.sleep(nanoseconds: 40_000_000)
                let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": obj["id"] as Any, "result": ["protocolVersion": "2025-03-26"]]
                try await bridge.send(JSONSerialization.data(withJSONObject: reply))
            }
        }
        defer { pump.cancel(); Task { await bridge.disconnect() } }
        let b1 = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 11, "method": "initialize", "params": ["protocolVersion": "2025-03-26"]])
        let b2 = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 22, "method": "initialize", "params": ["protocolVersion": "2025-03-26"]])
        async let r1 = bridge.handle(body: b1, token: Self.dummyToken)
        async let r2 = bridge.handle(body: b2, token: Self.dummyToken)
        let v1 = try await r1
        let v2 = try await r2
        let d1 = try XCTUnwrap(v1)
        let d2 = try XCTUnwrap(v2)
        XCTAssertEqual(Self.jsonId(d1), 11)
        XCTAssertEqual(Self.jsonId(d2), 22)
        let seen = await counter.value()
        XCTAssertEqual(seen, 1)
    }

    func testCancelledCallerClearsPendingWaiterImmediately() async throws {
        let bridge = HTTPBridgeTransport(logger: Logger(label: "wcr-bridge-cancel"), requestTimeoutNanoseconds: 60_000_000_000)
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 9, "method": "ping"])
        let task = Task { try await bridge.handle(body: body, token: Self.dummyToken) }
        for _ in 0..<20 {
            if await bridge.pendingCount() == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        task.cancel()
        _ = try? await task.value
        let leftover = await bridge.pendingCount()
        XCTAssertEqual(leftover, 0)
        await bridge.disconnect()
    }

    private static var dummyToken: OAuthService.AccessToken {
        OAuthService.AccessToken(
            token: "t",
            clientId: "c",
            refreshToken: "r",
            expiresAt: Date().addingTimeInterval(3600),
            scopes: ["mcp"],
            refreshExpiresAt: Date().addingTimeInterval(OAuthService.refreshTTL)
        )
    }

    private static func jsonId(_ data: Data) -> Int? {
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (obj["id"] as? NSNumber)?.intValue
    }
}
#endif
