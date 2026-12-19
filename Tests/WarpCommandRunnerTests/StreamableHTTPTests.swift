import XCTest
import Foundation
import Logging
@testable import WarpCommandRunner
@testable import WCRIdentity

#if os(macOS)
final class StreamableHTTPTests: XCTestCase {
    func testMCPMethodsUnauthenticatedAndAuthenticated() async throws {
        let harness = try await HTTPHarness.start()
        defer { harness.stop() }

        let mcp = harness.url("/mcp")

        let get401 = try await harness.request("GET", mcp)
        XCTAssertEqual(get401.status, 401)
        XCTAssertTrue(get401.header("WWW-Authenticate")?.contains("resource_metadata") == true)
        XCTAssertEqual(get401.json["error"] as? String, "invalid_token")
        XCTAssertFalse(get401.body.isEmpty)

        let head401 = try await harness.request("HEAD", mcp)
        XCTAssertEqual(head401.status, 401)
        XCTAssertTrue(head401.header("WWW-Authenticate")?.contains("resource_metadata") == true)
        XCTAssertTrue(head401.body.isEmpty)

        let delete401 = try await harness.request("DELETE", mcp)
        XCTAssertEqual(delete401.status, 401)
        XCTAssertEqual(delete401.json["error"] as? String, "invalid_token")

        let options = try await harness.request("OPTIONS", mcp)
        XCTAssertEqual(options.status, 204)
        XCTAssertEqual(options.header("Access-Control-Allow-Origin"), "*")
        XCTAssertEqual(options.header("Access-Control-Allow-Methods"), "POST, GET, HEAD, OPTIONS")
        XCTAssertEqual(
            options.header("Access-Control-Allow-Headers"),
            "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version"
        )

        let put404Gone = try await harness.request("PUT", mcp)
        XCTAssertEqual(put404Gone.status, 401, "unauthenticated /mcp must not 404")

        let trailing = try await harness.request("GET", harness.url("/mcp/"))
        XCTAssertEqual(trailing.status, 401, "trailing slash on /mcp must not 404")

        let token = try await harness.mintToken()
        let auth = ["Authorization": "Bearer \(token.token)"]

        let head200 = try await harness.request("HEAD", mcp, headers: auth)
        XCTAssertEqual(head200.status, 200)
        XCTAssertTrue(head200.body.isEmpty)
        XCTAssertTrue(head200.header("Content-Type")?.contains("text/event-stream") == true)

        let delete405 = try await harness.request("DELETE", mcp, headers: auth)
        XCTAssertEqual(delete405.status, 405)
        XCTAssertEqual(delete405.header("Allow"), "POST, GET, HEAD, OPTIONS")

        let put405 = try await harness.request("PUT", mcp, headers: auth)
        XCTAssertEqual(put405.status, 405)

        let session = ["Authorization": "Bearer \(token.token)", "Mcp-Session-Id": "sess-example"]
        let sse = try await harness.streamGET(mcp, headers: session)
        XCTAssertEqual(sse.status, 200)
        XCTAssertTrue(sse.contentType.contains("text/event-stream"))
        XCTAssertEqual(sse.cacheControl, "no-cache")
        XCTAssertEqual(sse.sessionId, "sess-example")
        XCTAssertTrue(String(data: sse.preview, encoding: .utf8)?.contains(": connected") == true)
        XCTAssertGreaterThan(harness.server.sseStreams.active, 0)
        sse.cancel()
        try await harness.waitForSSEIdle()
        XCTAssertEqual(harness.server.sseStreams.active, 0)
    }

    func testOpenIDConfigurationMatchesAuthorizationServerMetadata() async throws {
        let harness = try await HTTPHarness.start()
        defer { harness.stop() }

        let openid = try await harness.request("GET", harness.url("/.well-known/openid-configuration"))
        let oauth = try await harness.request("GET", harness.url("/.well-known/oauth-authorization-server"))
        XCTAssertEqual(openid.status, 200)
        XCTAssertEqual(oauth.status, 200)
        XCTAssertEqual(openid.body, oauth.body)
        XCTAssertEqual(openid.json["issuer"] as? String, harness.issuer)
    }

    func testBatchJSONRPCReturnsJSONRPCErrorObject() async throws {
        let harness = try await HTTPHarness.start()
        defer { harness.stop() }
        let token = try await harness.mintToken()
        let batch = try JSONSerialization.data(withJSONObject: [
            ["jsonrpc": "2.0", "id": 1, "method": "ping"],
        ])
        let reply = try await harness.request(
            "POST",
            harness.url("/mcp"),
            headers: [
                "Authorization": "Bearer \(token.token)",
                "Content-Type": "application/json",
            ],
            body: batch
        )
        XCTAssertEqual(reply.status, 400)
        XCTAssertEqual(reply.json["jsonrpc"] as? String, "2.0")
        let error = reply.json["error"] as? [String: Any]
        XCTAssertEqual((error?["code"] as? NSNumber)?.intValue, -32600)
        XCTAssertEqual(error?["message"] as? String, "Invalid Request")
    }

    func testRequestLogContainsMethodPathStatusAndOmitsToken() async throws {
        let recorder = RecordingLogHandler()
        let harness = try await HTTPHarness.start(logHandler: recorder)
        defer { harness.stop() }

        let secret = "wcr-test-bearer-do-not-log"
        _ = try await harness.request(
            "GET",
            harness.url("/mcp"),
            headers: ["Authorization": "Bearer \(secret)"]
        )
        _ = try await harness.request("GET", harness.url("/authorize?code=wcr-oauth-code-secret"))

        let blob = recorder.joined()
        XCTAssertTrue(blob.contains("HTTP GET /mcp -> 401"), blob)
        XCTAssertTrue(blob.contains("HTTP GET /authorize -> 400"), blob)
        XCTAssertFalse(blob.contains(secret), blob)
        XCTAssertFalse(blob.contains("wcr-oauth-code-secret"), blob)
        XCTAssertFalse(blob.contains("Authorization"), blob)
    }

    func testHalfClosedPostStillReceivesResponse() async throws {
        let harness = try await HTTPHarness.start()
        defer { harness.stop() }
        let pump = Task {
            for try await data in await harness.bridge.receive() {
                try await Task.sleep(nanoseconds: 50_000_000)
                let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": obj["id"] as Any, "result": ["pong": true]]
                try await harness.bridge.send(JSONSerialization.data(withJSONObject: reply))
            }
        }
        defer { pump.cancel() }
        let token = try await harness.mintToken()
        let body = "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"ping\"}"
        let client = try RawHTTPClient(url: harness.url("/mcp"))
        defer { client.close() }
        try client.send("POST /mcp HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token.token)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        client.halfCloseWrite()
        let raw = String(decoding: client.readAll(), as: UTF8.self)
        XCTAssertTrue(raw.contains("HTTP/1.1 200 OK"), raw)
        XCTAssertTrue(raw.contains("Access-Control-Allow-Origin: *"), raw)
        XCTAssertTrue(raw.contains("\"id\":42"), raw)
    }
    func testPipelinedRequestsReplyInOrder() async throws {
        let harness = try await HTTPHarness.start()
        defer { harness.stop() }
        let pump = Task {
            for try await data in await harness.bridge.receive() {
                let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let tag = ((obj["params"] as? [String: Any])?["tag"] as? String) ?? ""
                Task {
                    if tag == "first" { try? await Task.sleep(nanoseconds: 80_000_000) }
                    let reply: [String: Any] = ["jsonrpc": "2.0", "id": obj["id"] as Any, "result": ["tag": tag]]
                    try? await harness.bridge.send(JSONSerialization.data(withJSONObject: reply))
                }
            }
        }
        defer { pump.cancel() }
        let token = try await harness.mintToken()
        let b1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":{\"tag\":\"first\"}}"
        let b2 = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\",\"params\":{\"tag\":\"second\"}}"
        let client = try RawHTTPClient(url: harness.url("/mcp"))
        defer { client.close() }
        let h = "POST /mcp HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token.token)\r\nContent-Type: application/json\r\nContent-Length: "
        try client.send("\(h)\(b1.utf8.count)\r\n\r\n\(b1)\(h)\(b2.utf8.count)\r\n\r\n\(b2)")
        client.halfCloseWrite()
        let raw = String(decoding: client.readAll(), as: UTF8.self)
        let i1 = try XCTUnwrap(raw.range(of: "\"first\"")?.lowerBound, raw)
        let i2 = try XCTUnwrap(raw.range(of: "\"second\"")?.lowerBound, raw)
        XCTAssertLessThan(i1, i2)
    }
    func testSecondRequestOnActiveSSEAndBindConflictCleanup() async throws {
        let harness = try await HTTPHarness.start()
        defer { harness.stop() }
        let token = try await harness.mintToken()
        let client = try RawHTTPClient(url: harness.url("/mcp"))
        let req = "GET /mcp HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\nAuthorization: Bearer \(token.token)\r\n\r\n"
        try client.send(req)
        let parsed = try client.readUntilSSEHello()
        XCTAssertEqual(parsed.status, 200)
        XCTAssertEqual(parsed.headers["access-control-allow-origin"], "*")
        XCTAssertEqual(harness.server.sseStreams.active, 1)
        try client.send(req)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(harness.server.sseStreams.active, 1)
        client.close()
        try await harness.waitForSSEIdle()
        let b = HTTPBridgeTransport(logger: Logger(label: "wcr-conflict-b"))
        let conflict = RemoteHTTPServer(logger: Logger(label: "wcr-conflict"), oauth: harness.oauth, bridge: b, listenPort: harness.port, issuer: harness.issuer)
        do { try await conflict.bind(); XCTFail("expected bind conflict") } catch {}
    }
}

private final class HTTPHarness {
    let server: RemoteHTTPServer
    let oauth: OAuthService
    let bridge: HTTPBridgeTransport
    let port: Int
    let issuer: String
    private let task: Task<Void, Error>
    private let tmp: URL

    static func start(logHandler: RecordingLogHandler? = nil) async throws -> HTTPHarness {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wcr-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let port = Int.random(in: 41000...59000)
        let issuer = "http://127.0.0.1:\(port)"
        let logger: Logger
        if let logHandler {
            logger = Logger(label: "wcr-http-test") { _ in logHandler }
        } else {
            logger = Logger(label: "wcr-http-test")
        }
        let oauth = OAuthService(issuer: issuer, storeURL: tmp.appendingPathComponent("oauth.json"))
        let bridge = HTTPBridgeTransport(logger: logger)
        let server = RemoteHTTPServer(
            logger: logger,
            oauth: oauth,
            bridge: bridge,
            listenPort: port,
            issuer: issuer
        )
        let task = Task { try await server.bind() }
        let harness = HTTPHarness(server: server, oauth: oauth, bridge: bridge, port: port, issuer: issuer, task: task, tmp: tmp)
        try await harness.waitHealthy()
        return harness
    }

    private init(server: RemoteHTTPServer, oauth: OAuthService, bridge: HTTPBridgeTransport, port: Int, issuer: String, task: Task<Void, Error>, tmp: URL) {
        self.server = server
        self.oauth = oauth
        self.bridge = bridge
        self.port = port
        self.issuer = issuer
        self.task = task
        self.tmp = tmp
    }

    func stop() {
        server.shutdown()
        Task { await bridge.disconnect() }
        task.cancel()
        try? FileManager.default.removeItem(at: tmp)
    }

    func url(_ path: String) -> URL {
        URL(string: issuer + path)!
    }

    func mintToken() async throws -> OAuthService.AccessToken {
        let client = try await oauth.register(
            clientName: "test",
            redirectURIs: ["https://chatgpt.com/connector/oauth/callback"]
        )
        let verifier = OAuthCrypto.randomURLSafe()
        let challenge = OAuthCrypto.s256Challenge(verifier: verifier)
        let pairing = StreamPairingCapture()
        await oauth.setPairingDisplay { pairing.handle($0) }
        await oauth.preparePairing()
        let code = try await oauth.mintAuthorizationCode(
            clientId: client.clientId,
            redirectURI: "https://chatgpt.com/connector/oauth/callback",
            codeChallenge: challenge,
            resource: "https://mcp.example.com/mcp",
            pairingCode: pairing.code
        )
        return try await oauth.exchangeCode(
            code: code,
            clientId: client.clientId,
            redirectURI: "https://chatgpt.com/connector/oauth/callback",
            codeVerifier: verifier
        )
    }

    func request(
        _ method: String,
        _ url: URL,
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> HTTPResult {
        var lastError: Error?
        for _ in 0..<50 {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = 5
            for (name, value) in headers {
                req.setValue(value, forHTTPHeaderField: name)
            }
            req.httpBody = body
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let http = resp as? HTTPURLResponse
                return HTTPResult(status: http?.statusCode ?? -1, headers: http, body: data)
            } catch {
                lastError = error
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        throw lastError ?? URLError(.cannotConnectToHost)
    }

    func streamGET(_ url: URL, headers: [String: String]) async throws -> SSEProbe {
        // Raw TCP so the test can FIN the socket. URLSession.bytes cancel does not
        // close a chunkless SSE GET in time for the leak assertion.
        let client = try RawHTTPClient(url: url)
        var request = "GET \(url.path) HTTP/1.1\r\nHost: \(url.host ?? "127.0.0.1")\r\nAccept: text/event-stream\r\n"
        for (name, value) in headers {
            request += "\(name): \(value)\r\n"
        }
        request += "\r\n"
        try client.send(request)
        let parsed = try client.readUntilSSEHello()
        return SSEProbe(
            status: parsed.status,
            contentType: parsed.headers["content-type"] ?? "",
            cacheControl: parsed.headers["cache-control"] ?? "",
            sessionId: parsed.headers["mcp-session-id"],
            preview: parsed.preview,
            cancel: { client.close() }
        )
    }

    func waitForSSEIdle() async throws {
        for _ in 0..<40 {
            if server.sseStreams.active == 0 { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("SSE stream still active after disconnect")
    }

    private func waitHealthy() async throws {
        _ = try await request("GET", url("/health"))
    }
}

private struct HTTPResult {
    let status: Int
    let headers: HTTPURLResponse?
    let body: Data

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }

    func header(_ name: String) -> String? {
        headers?.value(forHTTPHeaderField: name)
    }
}

private struct SSEProbe {
    let status: Int
    let contentType: String
    let cacheControl: String
    let sessionId: String?
    let preview: Data
    let cancel: () -> Void
}

/// Blocking loopback HTTP/1.1 client for SSE leak tests. Closing the fd is a real TCP FIN.
private final class RawHTTPClient: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(url: URL) throws {
        guard let host = url.host, let port = url.port else {
            throw URLError(.badURL)
        }
        let socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socketFD >= 0 else { throw URLError(.cannotCreateFile) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(socketFD)
            throw URLError(.cannotFindHost)
        }
        let rc = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(socketFD)
            throw URLError(.cannotConnectToHost)
        }
        fd = socketFD
    }

    func send(_ text: String) throws {
        lock.lock()
        let socketFD = fd
        lock.unlock()
        guard socketFD >= 0 else { throw URLError(.networkConnectionLost) }
        try text.withCString { pointer in
            let length = strlen(pointer)
            let sent = Darwin.send(socketFD, pointer, length, 0)
            guard sent == length else { throw URLError(.networkConnectionLost) }
        }
    }

    func readUntilSSEHello() throws -> (status: Int, headers: [String: String], preview: Data) {
        var buffer = Data()
        var tmp = [UInt8](repeating: 0, count: 1024)
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recvMore(&tmp)
            guard n > 0 else { throw URLError(.timedOut) }
            buffer.append(contentsOf: tmp.prefix(n))
        }
        let split = buffer.range(of: Data("\r\n\r\n".utf8))!
        let headText = String(data: buffer.subdata(in: buffer.startIndex..<split.lowerBound), encoding: .utf8) ?? ""
        var preview = buffer.subdata(in: split.upperBound..<buffer.endIndex)
        while preview.range(of: Data(": connected".utf8)) == nil, preview.count < 64 {
            let n = recvMore(&tmp)
            guard n > 0 else { break }
            preview.append(contentsOf: tmp.prefix(n))
        }
        let lines = headText.split(separator: "\r\n")
        let status = Int(lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? -1
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return (status, headers, preview)
    }

    func halfCloseWrite() {
        lock.lock(); let socketFD = fd; lock.unlock()
        if socketFD >= 0 { Darwin.shutdown(socketFD, SHUT_WR) }
    }

    func readAll() -> Data {
        var out = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recvMore(&tmp)
            if n <= 0 { break }
            out.append(contentsOf: tmp.prefix(n))
        }
        return out
    }

    func close() {
        lock.lock()
        let socketFD = fd
        fd = -1
        lock.unlock()
        if socketFD >= 0 {
            Darwin.shutdown(socketFD, SHUT_RDWR)
            Darwin.close(socketFD)
        }
    }

    deinit { close() }

    private func recvMore(_ tmp: inout [UInt8]) -> Int {
        lock.lock()
        let socketFD = fd
        lock.unlock()
        guard socketFD >= 0 else { return 0 }
        return tmp.withUnsafeMutableBytes { raw in
            Darwin.recv(socketFD, raw.baseAddress, raw.count, 0)
        }
    }
}

private final class StreamPairingCapture: @unchecked Sendable {
    var code: String?
    func handle(_ value: String) { code = value }
}

final class RecordingLogHandler: LogHandler, @unchecked Sendable {
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .info
    private let lock = NSLock()
    private var messages: [String] = []

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        lock.lock()
        messages.append("\(event.message)")
        lock.unlock()
    }

    func joined() -> String {
        lock.lock()
        defer { lock.unlock() }
        return messages.joined(separator: "\n")
    }
}
#endif
