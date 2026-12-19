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
