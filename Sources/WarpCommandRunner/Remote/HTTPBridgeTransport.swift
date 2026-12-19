// The remote HTTP mode (OAuth, pairing codes) needs CryptoKit and Security,
// so it is built on macOS only. Linux builds refuse --http with a clear error.
#if os(macOS)
import Foundation
import MCP
import Logging

/// Pairs Streamable HTTP POST bodies with MCP JSON-RPC responses on a
/// long-lived 0.10 `Transport`. Requests are serialised so the SDK session
/// stays coherent. Repeat `initialize` calls reuse the first result for the
/// same requested protocol version (cloud hosts retry initialize; the 0.10
/// server would otherwise error).
actor HTTPBridgeTransport: Transport {
    /// Pipeline steps may run for 600s. Leave headroom so a live tool call is
    /// not cut off; abandoned waiters still cannot leak past this bound.
    static let defaultRequestTimeoutNanoseconds: UInt64 = 900_000_000_000

    let logger: Logger
    private let stream: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var pending: [String: Waiter] = [:]
    private var cachedInitialize: [String: Data] = [:]
    private var inFlightInitialize: [String: Task<Data, Error>] = [:]
    private let requestTimeoutNanoseconds: UInt64

    private struct Waiter {
        let continuation: CheckedContinuation<Data, Error>
        let timeoutTask: Task<Void, Never>
        let clientIdJSON: Data?
    }

    init(logger: Logger, requestTimeoutNanoseconds: UInt64 = HTTPBridgeTransport.defaultRequestTimeoutNanoseconds) {
        self.logger = logger
        self.requestTimeoutNanoseconds = requestTimeoutNanoseconds
        let pair = AsyncThrowingStream<Data, Error>.makeStream()
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    func connect() async throws {}

    func disconnect() async {
        continuation.finish()
        for (_, waiter) in pending {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(throwing: CancellationError())
        }
        pending.removeAll()
        inFlightInitialize.removeAll()
    }

    func send(_ data: Data) async throws {
        guard let id = jsonRPCId(data) else {
            logger.debug("MCP server sent a notification (\(data.count) bytes)")
            return
        }
        finish(internalId: id, payload: data)
    }

    func receive() -> AsyncThrowingStream<Data, Error> {
        stream
    }

    func pendingCount() -> Int {
        pending.count
    }

    /// Handle one HTTP JSON-RPC body. Notifications return nil (HTTP 202).
    /// `token` must be the access token already validated by the HTTP layer.
    /// Shell and keystroke tools are refused without one, so every remote path
    /// to `execute_pipeline` / `ssh_execute` passes the pairing-gated OAuth check.
    func handle(body: Data, token: OAuthService.AccessToken?) async throws -> Data? {
        guard let token else { throw HTTPBridgeError.unauthorized }

        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
        } catch {
            throw HTTPBridgeError.invalidJSON
        }
        if json is [Any] {
            throw HTTPBridgeError.invalidRequest
        }
        guard let obj = json as? [String: Any] else {
            throw HTTPBridgeError.invalidRequest
        }

        guard (obj["jsonrpc"] as? String) == "2.0",
              let method = obj["method"] as? String,
              !method.isEmpty else {
            throw HTTPBridgeError.invalidRequest
        }
        if method == "tools/call",
           let params = obj["params"] as? [String: Any],
           let name = params["name"] as? String,
           RemotePolicy.requiresRemoteAuthorization(name),
           !token.scopes.contains("mcp") {
            throw HTTPBridgeError.unauthorized
        }

        let hasId = obj.keys.contains("id")
        let clientIdJSON = hasId ? encodeJSONValue(obj["id"] as Any) : nil
        let protocolVersion = ((obj["params"] as? [String: Any])?["protocolVersion"] as? String) ?? ""

        if method == "initialize", hasId {
            if let cached = cachedInitialize[protocolVersion] {
                return restoreClientId(cached, clientIdJSON: clientIdJSON)
            }
            if let existing = inFlightInitialize[protocolVersion] {
                let sharedResponse = try await existing.value
                return restoreClientId(sharedResponse, clientIdJSON: clientIdJSON)
            }
            let initInternalId = UUID().uuidString
            guard let outbound = rewriteRequestId(obj, to: initInternalId) else {
                throw HTTPBridgeError.invalidRequest
            }
            let initTask = Task<Data, Error> {
                try await self.sendAndAwait(internalId: initInternalId, outbound: outbound, clientIdJSON: clientIdJSON)
            }
            inFlightInitialize[protocolVersion] = initTask
            defer { inFlightInitialize.removeValue(forKey: protocolVersion) }

            let response = try await initTask.value
            if let parsed = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
               parsed["result"] != nil {
                cachedInitialize[protocolVersion] = response
            }
            return restoreClientId(response, clientIdJSON: clientIdJSON)
        }
        if !hasId {
            continuation.yield(body)
            return nil
        }

        let internalId = UUID().uuidString
        guard let outbound = rewriteRequestId(obj, to: internalId) else {
            throw HTTPBridgeError.invalidRequest
        }
        return try await sendAndAwait(internalId: internalId, outbound: outbound, clientIdJSON: clientIdJSON)
    }
    private func sendAndAwait(internalId: String, outbound: Data, clientIdJSON: Data?) async throws -> Data {
        let timeoutNs = requestTimeoutNanoseconds
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: timeoutNs)
                    } catch {
                        return
                    }
                    await self.finishTimeout(internalId: internalId)
                }
                pending[internalId] = Waiter(
                    continuation: cont,
                    timeoutTask: timeoutTask,
                    clientIdJSON: clientIdJSON
                )
                continuation.yield(outbound)
            }
        } onCancel: {
            Task { await self.cancelPending(internalId: internalId) }
        }
    }

    private func cancelPending(internalId: String) {
        guard let waiter = pending.removeValue(forKey: internalId) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func finish(internalId: String, payload: Data) {
        guard let waiter = pending.removeValue(forKey: internalId) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: restoreClientId(payload, clientIdJSON: waiter.clientIdJSON))
    }

    private func finishTimeout(internalId: String) async {
        guard let waiter = pending.removeValue(forKey: internalId) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: jsonRPCTimeout(clientIdJSON: waiter.clientIdJSON))
    }

    private func jsonRPCId(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["id"] else { return nil }
        if let s = id as? String { return s }
        if let n = id as? NSNumber { return n.stringValue }
        return nil
    }

    private func rewriteRequestId(_ obj: [String: Any], to internalId: String) -> Data? {
        var copy = obj
        copy["id"] = internalId
        return try? JSONSerialization.data(withJSONObject: copy)
    }

    private func encodeJSONValue(_ value: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: [value])
    }

    private func restoreClientId(_ data: Data, clientIdJSON: Data?) -> Data {
        guard var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        if let clientIdJSON,
           let arr = try? JSONSerialization.jsonObject(with: clientIdJSON) as? [Any],
           let id = arr.first {
            obj["id"] = id
        }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? data
    }

    private func jsonRPCTimeout(clientIdJSON: Data?) -> Data {
        var obj: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": -32000, "message": "Request timed out"],
        ]
        if let clientIdJSON,
           let arr = try? JSONSerialization.jsonObject(with: clientIdJSON) as? [Any],
           let id = arr.first {
            obj["id"] = id
        } else {
            obj["id"] = NSNull()
        }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000,\"message\":\"Request timed out\"},\"id\":null}".utf8)
    }
}

enum HTTPBridgeError: Error {
    case invalidJSON
    case invalidRequest
    case unauthorized
}
#endif
