// The remote HTTP mode (OAuth, pairing codes) needs CryptoKit and Security,
// so it is built on macOS only. Linux builds refuse --http with a clear error.
#if os(macOS)
import Foundation
import WCRIdentity
import NIOCore
import NIOHTTP1
import NIOPosix
import Logging
import MCP
import ServiceLifecycle

/// Loopback Streamable HTTP + OAuth 2.1. Binds 127.0.0.1 only.
final class RemoteHTTPServer: @unchecked Sendable {
    private let logger: Logger
    private let oauth: OAuthService
    private let bridge: HTTPBridgeTransport
    private let listenPort: Int
    private let issuer: String
    private let sseKeepaliveInterval: TimeAmount
    let sseStreams = SSEStreamCounter()
    private let lock = NSLock()
    private var boundChannel: Channel?

    init(
        logger: Logger,
        oauth: OAuthService,
        bridge: HTTPBridgeTransport,
        listenPort: Int,
        issuer: String,
        sseKeepaliveInterval: TimeAmount = .seconds(15)
    ) {
        self.logger = logger
        self.oauth = oauth
        self.bridge = bridge
        self.listenPort = listenPort
        self.issuer = issuer
        self.sseKeepaliveInterval = sseKeepaliveInterval
    }

    func bind() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bindError: Error?
        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelInitializer { channel in
                    // Pipelining assistance pauses reads until the response ends. GET /mcp
                    // SSE never sends HTTP .end, so that pause would hide the client FIN.
                    channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                        channel.pipeline.addHandler(RemoteHTTPHandler(
                            logger: self.logger,
                            oauth: self.oauth,
                            bridge: self.bridge,
                            issuer: self.issuer,
                            sseStreams: self.sseStreams,
                            sseKeepaliveInterval: self.sseKeepaliveInterval
                        ))
                    }
                }
            let channel = try await bootstrap.bind(host: "127.0.0.1", port: listenPort).get()
            rememberBoundChannel(channel)
            logger.info("Remote MCP listening on http://127.0.0.1:\(listenPort)/mcp (loopback only)")
            logger.info("OAuth issuer: \(issuer)")
            try await withTaskCancellationHandler {
                try await channel.closeFuture.get()
            } onCancel: {
                channel.close(promise: nil)
            }
            bindError = nil
        } catch {
            bindError = error
        }
        rememberBoundChannel(nil)
        if let bindError {
            try? await group.shutdownGracefully()
            throw bindError
        }
        try await group.shutdownGracefully()
    }

    func shutdown() {
        boundChannelSnapshot()?.close(promise: nil)
    }

    private func rememberBoundChannel(_ channel: Channel?) {
        lock.lock()
        boundChannel = channel
        lock.unlock()
    }

    private func boundChannelSnapshot() -> Channel? {
        lock.lock()
        defer { lock.unlock() }
        return boundChannel
    }
}

/// Counts open GET /mcp SSE streams so tests can prove disconnect cancels keepalives.
final class SSEStreamCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var activeCount = 0

    var active: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeCount
    }

    func begin() {
        lock.lock()
        activeCount += 1
        lock.unlock()
    }

    func end() {
        lock.lock()
        activeCount = max(0, activeCount - 1)
        lock.unlock()
    }
}

/// Caps how much of a request body the remote server will buffer.
struct RequestBodyLimiter: Sendable {
    static let defaultMaxBytes = 1 << 20  // 1 MiB

    let maxBytes: Int
    private(set) var received = 0
    private(set) var exceeded = false

    init(maxBytes: Int = RequestBodyLimiter.defaultMaxBytes) {
        self.maxBytes = maxBytes
    }

    /// Reject up front when the client declares a body that is too big.
    mutating func begin(declaredLength: Int?) {
        received = 0
        exceeded = (declaredLength ?? 0) > maxBytes
    }

    /// Returns false once the running total passes the cap.
    mutating func accept(byteCount: Int) -> Bool {
        if exceeded { return false }
        received += byteCount
        if received > maxBytes { exceeded = true }
        return !exceeded
    }
}

/// Finite JSON reply, or a long-lived GET /mcp SSE stream.
enum HTTPRouteResult: Sendable {
    case reply(HTTPReply)
    case eventStream(mcpSessionId: String?)
}

final class RemoteHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let logger: Logger
    private let oauth: OAuthService
    private let bridge: HTTPBridgeTransport
    private let issuer: String
    private let sseStreams: SSEStreamCounter
    private let sseKeepaliveInterval: TimeAmount
    private struct PendingRequest {
        let head: HTTPRequestHead
        let path: String
        let body: Data
        let exceededLimit: Bool
    }

    private var head: HTTPRequestHead?
    private var buffer = ByteBuffer()
    private var limiter = RequestBodyLimiter()
    private var requestQueue: [PendingRequest] = []
    private var processingRequest = false
    private var inputClosed = false
    private var isClosed = false
    private var keepaliveTask: RepeatedTask?
    private var eventStreamActive = false

    init(
        logger: Logger,
        oauth: OAuthService,
        bridge: HTTPBridgeTransport,
        issuer: String,
        sseStreams: SSEStreamCounter,
        sseKeepaliveInterval: TimeAmount
    ) {
        self.logger = logger
        self.oauth = oauth
        self.bridge = bridge
        self.issuer = issuer
        self.sseStreams = sseStreams
        self.sseKeepaliveInterval = sseKeepaliveInterval
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Once this connection is streaming SSE, no further HTTP/1.1 requests can
        // be answered on the same socket.
        guard !eventStreamActive, !isClosed else { return }

        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            buffer.clear()
            limiter.begin(declaredLength: requestHead.headers["content-length"].first.flatMap { Int($0) })
        case .body(var part):
            if limiter.accept(byteCount: part.readableBytes) {
                buffer.writeBuffer(&part)
            } else {
                buffer.clear()
            }
        case .end:
            guard let currentHead = head else { return }
            let exceeded = limiter.exceeded
            let body = exceeded ? Data() : (buffer.readData(length: buffer.readableBytes) ?? Data())
            head = nil
            buffer.clear()
            requestQueue.append(PendingRequest(
                head: currentHead,
                path: Self.pathOnly(currentHead.uri),
                body: body,
                exceededLimit: exceeded
            ))
            drainNextRequest(context: context)
        }
    }

    private func drainNextRequest(context: ChannelHandlerContext) {
        guard !processingRequest, !eventStreamActive, !isClosed else { return }
        guard !requestQueue.isEmpty else {
            if inputClosed, context.channel.isActive {
                context.close(promise: nil)
            }
            return
        }

        let request = requestQueue.removeFirst()
        if request.exceededLimit {
            requestQueue.removeAll()
            var headers = HTTPHeaders()
            headers.add(name: "Connection", value: "close")
            let reply = HTTPReply(status: .payloadTooLarge, headers: headers, body: Data("{\"error\":\"request_too_large\"}".utf8))
            logRequest(method: request.head.method, path: request.path, status: reply.status)
            writeReply(reply, method: request.head.method, context: context)
            context.close(promise: nil)
            return
        }
        processingRequest = true
        let promise = context.eventLoop.makePromise(of: HTTPRouteResult.self)
        promise.completeWithTask {
            await self.route(head: request.head, body: request.body, path: request.path)
        }
        let ctx = context
        let method = request.head.method
        let path = request.path
        promise.futureResult.whenComplete { result in
            ctx.eventLoop.execute {
                self.processingRequest = false
                guard !self.isClosed, ctx.channel.isActive else {
                    self.requestQueue.removeAll()
                    return
                }
                switch result {
                case .success(.reply(let reply)):
                    self.logRequest(method: method, path: path, status: reply.status)
                    self.writeReply(reply, method: method, context: ctx)
                    self.drainNextRequest(context: ctx)
                case .success(.eventStream(let sessionId)):
                    self.requestQueue.removeAll()
                    if self.inputClosed {
                        ctx.close(promise: nil)
                        return
                    }
                    self.logRequest(method: method, path: path, status: .ok)
                    self.beginEventStream(mcpSessionId: sessionId, context: ctx)
                case .failure:
                    self.logRequest(method: method, path: path, status: .internalServerError)
                    self.writeReply(HTTPReply(status: .internalServerError, body: Data("{\"error\":\"internal_error\"}".utf8)), method: method, context: ctx)
                    self.drainNextRequest(context: ctx)
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        isClosed = true
        requestQueue.removeAll()
        stopEventStream(closeChannel: false)
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        isClosed = true
        requestQueue.removeAll()
        stopEventStream(closeChannel: false)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        isClosed = true
        requestQueue.removeAll()
        stopEventStream(closeChannel: false)
        context.close(promise: nil)
        context.fireErrorCaught(error)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed {
            inputClosed = true
            if eventStreamActive {
                stopEventStream(closeChannel: true, context: context)
            } else if !processingRequest, requestQueue.isEmpty, context.channel.isActive {
                context.close(promise: nil)
            }
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    private func route(head: HTTPRequestHead, body: Data, path: String) async -> HTTPRouteResult {
        let method = head.method

        switch (method, path) {
        case (.GET, "/health"):
            return .reply(json(.ok, ["ok": true, "name": AppIdentity.displayName]))
        case (.GET, "/.well-known/oauth-protected-resource"),
             (.GET, "/.well-known/oauth-protected-resource/mcp"):
            return .reply(json(.ok, await oauth.protectedResourceMetadata()))
        case (.GET, "/.well-known/oauth-authorization-server"),
             (.GET, "/.well-known/oauth-authorization-server/mcp"),
             (.GET, "/.well-known/openid-configuration"),
             (.GET, "/.well-known/openid-configuration/mcp"):
            return .reply(json(.ok, await oauth.authorizationServerMetadata()))
        case (.POST, "/register"):
            return .reply(await handleRegister(body: body))
        case (.GET, "/authorize"):
            return .reply(await handleAuthorize(uri: head.uri))
        case (.POST, "/authorize"):
            return .reply(await handleConsent(body: body))
        case (.POST, "/token"):
            return .reply(await handleToken(body: body))
        case (.POST, "/revoke"):
            return .reply(await handleRevoke(head: head, body: body))
        case (.POST, "/mcp"):
            return .reply(withMCPCORS(await handleMCP(head: head, body: body)))
        case (.GET, "/mcp"):
            let result = await handleMCPGet(head: head)
            if case .reply(let reply) = result {
                return .reply(withMCPCORS(reply))
            }
            return result
        case (.HEAD, "/mcp"):
            return .reply(withMCPCORS(await handleMCPHead(head: head)))
        case (.DELETE, "/mcp"):
            return .reply(withMCPCORS(await handleMCPDelete(head: head)))
        case (.OPTIONS, "/mcp"):
            return .reply(handleMCPOptions())
        case (_, "/mcp"):
            return .reply(withMCPCORS(await handleMCPUnsupported(head: head)))
        default:
            return .reply(HTTPReply(status: .notFound, body: Data("not found".utf8), contentType: "text/plain"))
        }
    }

    private func handleRegister(body: Data) async -> HTTPReply {
        let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let name = obj["client_name"] as? String ?? "mcp-client"
        let uris = obj["redirect_uris"] as? [String] ?? []
        do {
            let client = try await oauth.register(clientName: name, redirectURIs: uris)
            return json(.created, [
                "client_id": client.clientId,
                "client_name": client.clientName,
                "redirect_uris": client.redirectURIs,
                "grant_types": ["authorization_code", "refresh_token"],
                "token_endpoint_auth_method": "none",
            ])
        } catch {
            if case OAuthError.registrationLimited = error {
                return oauthError(.tooManyRequests, "temporarily_unavailable", "client registration limit reached")
            }
            return oauthError(.badRequest, "invalid_client_metadata", error.localizedDescription)
        }
    }

    private func handleAuthorize(uri: String) async -> HTTPReply {
        let items = URLComponents(string: "http://loopback\(uri)")?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        guard let clientId = q("client_id"),
              let redirect = q("redirect_uri"),
              let challenge = q("code_challenge") else {
            return HTTPReply(status: .badRequest, body: Data("missing OAuth parameters".utf8), contentType: "text/plain")
        }
        let method = q("code_challenge_method") ?? "S256"
        guard method.uppercased() == "S256" else {
            return HTTPReply(status: .badRequest, body: Data("only S256 PKCE is supported".utf8), contentType: "text/plain")
        }
        guard await oauth.client(id: clientId)?.redirectURIs.contains(redirect) == true else {
            return HTTPReply(status: .badRequest, body: Data("unknown client or redirect_uri".utf8), contentType: "text/plain")
        }
        await oauth.preparePairing()
        let state = q("state") ?? ""
        let resource = q("resource")
        let html = consentHTML(
            clientId: clientId,
            redirectURI: redirect,
            challenge: challenge,
            state: state,
            resource: resource ?? ""
        )
        return HTTPReply(status: .ok, body: Data(html.utf8), contentType: "text/html; charset=utf-8")
    }

    private func handleConsent(body: Data) async -> HTTPReply {
        let form = Self.parseForm(body)
        guard form["decision"] == "allow",
              let clientId = form["client_id"],
              let redirect = form["redirect_uri"],
              let challenge = form["code_challenge"] else {
            return HTTPReply(status: .forbidden, body: Data("denied".utf8), contentType: "text/plain")
        }
        do {
            let code = try await oauth.mintAuthorizationCode(
                clientId: clientId,
                redirectURI: redirect,
                codeChallenge: challenge,
                resource: form["resource"],
                pairingCode: form["pairing_code"]
            )
            guard var comps = URLComponents(string: redirect) else {
                return oauthError(.badRequest, "invalid_request", "bad redirect")
            }
            var items = comps.queryItems ?? []
            items.append(URLQueryItem(name: "code", value: code))
            if let state = form["state"], !state.isEmpty {
                items.append(URLQueryItem(name: "state", value: state))
            }
            comps.queryItems = items
            var headers = HTTPHeaders()
            headers.add(name: "Location", value: comps.string ?? redirect)
            return HTTPReply(status: .seeOther, headers: headers, body: Data())
        } catch OAuthError.pairingRequired {
            return HTTPReply(
                status: .forbidden,
                body: Data("Wrong or expired pairing code. Check the code shown on the Mac and try again from your chat app.".utf8),
                contentType: "text/plain"
            )
        } catch {
            return oauthError(.badRequest, error.localizedDescription, "authorization failed")
        }
    }

    private func handleToken(body: Data) async -> HTTPReply {
        let form = Self.parseForm(body)
        let grant = form["grant_type"] ?? ""
        do {
            if grant == "authorization_code" {
                let token = try await oauth.exchangeCode(
                    code: form["code"] ?? "",
                    clientId: form["client_id"] ?? "",
                    redirectURI: form["redirect_uri"] ?? "",
                    codeVerifier: form["code_verifier"] ?? ""
                )
                return tokenJSON(token)
            }
            if grant == "refresh_token" {
                let token = try await oauth.refresh(
                    refreshToken: form["refresh_token"] ?? "",
                    clientId: form["client_id"] ?? ""
                )
                return tokenJSON(token)
            }
            return oauthError(.badRequest, "unsupported_grant_type", grant)
        } catch {
            return oauthError(.badRequest, error.localizedDescription, "token exchange failed")
        }
    }

    private func handleRevoke(head: HTTPRequestHead, body: Data) async -> HTTPReply {
        let form = Self.parseForm(body)
        let token = form["token"] ?? bearer(head) ?? ""
        guard !token.isEmpty else {
            return oauthError(.badRequest, "invalid_request", "missing token")
        }
        try? await oauth.revoke(token: token)
        return HTTPReply(status: .ok, body: Data())
    }

    private func handleMCP(head: HTTPRequestHead, body: Data) async -> HTTPReply {
        guard let raw = bearer(head), let token = await oauth.validateAccessToken(raw) else {
            return unauthorized()
        }
        do {
            if let response = try await bridge.handle(body: body, token: token) {
                return HTTPReply(status: .ok, body: response, contentType: "application/json")
            }
            return HTTPReply(status: .accepted, body: Data())
        } catch HTTPBridgeError.unauthorized {
            return unauthorized()
        } catch HTTPBridgeError.invalidJSON {
            return jsonRPCError(code: -32700, message: "Parse error")
        } catch HTTPBridgeError.invalidRequest {
            return jsonRPCError(code: -32600, message: "Invalid Request")
        } catch {
            logger.error("MCP HTTP error: \(error)")
            return jsonRPCError(code: -32600, message: "Invalid Request")
        }
    }

    private func handleMCPGet(head: HTTPRequestHead) async -> HTTPRouteResult {
        guard let raw = bearer(head), await oauth.validateAccessToken(raw) != nil else {
            return .reply(unauthorized())
        }
        return .eventStream(mcpSessionId: mcpSessionId(head))
    }

    private func handleMCPHead(head: HTTPRequestHead) async -> HTTPReply {
        guard let raw = bearer(head), await oauth.validateAccessToken(raw) != nil else {
            return unauthorized()
        }
        var headers = HTTPHeaders()
        headers.add(name: "Cache-Control", value: "no-cache")
        if let session = mcpSessionId(head) {
            headers.add(name: "Mcp-Session-Id", value: session)
        }
        return HTTPReply(status: .ok, headers: headers, body: Data(), contentType: "text/event-stream")
    }

    private func handleMCPDelete(head: HTTPRequestHead) async -> HTTPReply {
        guard let raw = bearer(head), await oauth.validateAccessToken(raw) != nil else {
            return unauthorized()
        }
        return methodNotAllowed()
    }

    private func handleMCPOptions() -> HTTPReply {
        var headers = HTTPHeaders()
        headers.add(name: "Access-Control-Allow-Origin", value: "*")
        headers.add(name: "Access-Control-Allow-Methods", value: "POST, GET, HEAD, OPTIONS")
        headers.add(name: "Access-Control-Allow-Headers", value: "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version")
        return HTTPReply(status: .noContent, headers: headers, body: Data())
    }

    private func handleMCPUnsupported(head: HTTPRequestHead) async -> HTTPReply {
        guard let raw = bearer(head), await oauth.validateAccessToken(raw) != nil else {
            return unauthorized()
        }
        return methodNotAllowed()
    }

    private func tokenJSON(_ token: OAuthService.AccessToken) -> HTTPReply {
        json(.ok, [
            "access_token": token.token,
            "refresh_token": token.refreshToken,
            "token_type": "Bearer",
            "expires_in": Int(OAuthService.accessTTL),
            "scope": token.scopes.joined(separator: " "),
        ])
    }

    private func bearer(_ head: HTTPRequestHead) -> String? {
        guard let value = head.headers["authorization"].first else { return nil }
        let prefix = "Bearer "
        guard value.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        return String(value.dropFirst(prefix.count))
    }

    private func mcpSessionId(_ head: HTTPRequestHead) -> String? {
        head.headers["mcp-session-id"].first.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func unauthorized() -> HTTPReply {
        var headers = HTTPHeaders()
        headers.add(
            name: "WWW-Authenticate",
            value: "Bearer realm=\"\(AppIdentity.displayName)\", resource_metadata=\"\(issuer)/.well-known/oauth-protected-resource\""
        )
        return json(
            .unauthorized,
            [
                "error": "invalid_token",
                "error_description": "missing or invalid access token",
            ],
            headers: headers
        )
    }

    private func methodNotAllowed() -> HTTPReply {
        var headers = HTTPHeaders()
        headers.add(name: "Allow", value: "POST, GET, HEAD, OPTIONS")
        return json(.methodNotAllowed, ["error": "method_not_allowed"], headers: headers)
    }

    private func jsonRPCError(code: Int, message: String) -> HTTPReply {
        json(.badRequest, [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message],
            "id": NSNull(),
        ])
    }

    private func json(_ status: HTTPResponseStatus, _ object: [String: Any], headers: HTTPHeaders = HTTPHeaders()) -> HTTPReply {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPReply(status: status, headers: headers, body: data, contentType: "application/json")
    }

    private func oauthError(_ status: HTTPResponseStatus, _ code: String, _ description: String) -> HTTPReply {
        json(status, ["error": code, "error_description": description])
    }

    private func logRequest(method: HTTPMethod, path: String, status: HTTPResponseStatus) {
        logger.info("HTTP \(method.rawValue) \(path) -> \(status.code)")
    }

    private func withMCPCORS(_ reply: HTTPReply) -> HTTPReply {
        var copy = reply
        if copy.headers["access-control-allow-origin"].isEmpty {
            copy.headers.add(name: "Access-Control-Allow-Origin", value: "*")
        }
        if copy.headers["access-control-expose-headers"].isEmpty {
            copy.headers.add(name: "Access-Control-Expose-Headers", value: "Mcp-Session-Id")
        }
        return copy
    }

    private func writeReply(_ reply: HTTPReply, method: HTTPMethod, context: ChannelHandlerContext) {
        guard !isClosed, context.channel.isActive else { return }
        var headers = reply.headers
        if headers["content-type"].isEmpty {
            headers.add(name: "Content-Type", value: reply.contentType)
        }
        let bodyLength = method == .HEAD ? 0 : reply.body.count
        headers.add(name: "Content-Length", value: "\(bodyLength)")
        if headers["cache-control"].isEmpty {
            headers.add(name: "Cache-Control", value: "no-store")
        }
        let head = HTTPResponseHead(version: .http1_1, status: reply.status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if method != .HEAD, !reply.body.isEmpty {
            var buf = context.channel.allocator.buffer(capacity: reply.body.count)
            buf.writeBytes(reply.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buf))), promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    private func beginEventStream(mcpSessionId: String?, context: ChannelHandlerContext) {
        guard !isClosed, !inputClosed, !eventStreamActive, context.channel.isActive else { return }
        eventStreamActive = true
        sseStreams.begin()
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/event-stream")
        headers.add(name: "Cache-Control", value: "no-cache")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "Access-Control-Allow-Origin", value: "*")
        headers.add(name: "Access-Control-Expose-Headers", value: "Mcp-Session-Id")
        if let mcpSessionId {
            headers.add(name: "Mcp-Session-Id", value: mcpSessionId)
        }
        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        var hello = context.channel.allocator.buffer(capacity: 16)
        hello.writeString(": connected\n\n")
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(hello))), promise: nil)
        context.read()

        let ctx = context
        keepaliveTask = context.eventLoop.scheduleRepeatedTask(
            initialDelay: sseKeepaliveInterval,
            delay: sseKeepaliveInterval
        ) { [weak self] task in
            guard let self, ctx.channel.isActive else {
                task.cancel()
                self?.stopEventStream(closeChannel: false)
                return
            }
            var ping = ctx.channel.allocator.buffer(capacity: 16)
            ping.writeString(": keepalive\n\n")
            ctx.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(ping)))).whenFailure { _ in
                task.cancel()
                self.stopEventStream(closeChannel: true, context: ctx)
            }
        }
    }

    private func stopEventStream(closeChannel: Bool, context: ChannelHandlerContext? = nil) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        if eventStreamActive {
            eventStreamActive = false
            sseStreams.end()
        }
        if closeChannel, let context, context.channel.isActive {
            context.close(promise: nil)
        }
    }

    private func consentHTML(clientId: String, redirectURI: String, challenge: String, state: String, resource: String) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        return """
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Allow Warp Command Runner</title>
        <style>body{font-family:system-ui,sans-serif;max-width:36rem;margin:2rem auto;padding:0 1rem;line-height:1.5}
        button{font-size:1rem;padding:.5rem 1rem;margin-right:.5rem}</style></head><body>
        <h1>Allow this app to use your terminal?</h1>
        <p><strong>\(esc(AppIdentity.displayName))</strong> on this Mac will run commands that a cloud chat (Grok, ChatGPT, Claude, or similar) sends.</p>
        <p>Only continue if you started this from your own Grok, ChatGPT, or Claude connector settings.</p>
        <form method="post" action="/authorize">
        <input type="hidden" name="client_id" value="\(esc(clientId))">
        <input type="hidden" name="redirect_uri" value="\(esc(redirectURI))">
        <input type="hidden" name="code_challenge" value="\(esc(challenge))">
        <input type="hidden" name="state" value="\(esc(state))">
        <input type="hidden" name="resource" value="\(esc(resource))">
        <p>Enter the pairing code shown on the Mac (notification and the Terminal running <code>--http</code>). It is single use and expires in 10 minutes.</p>
        <p><input name="pairing_code" autocomplete="off" autocapitalize="characters" spellcheck="false" required aria-label="Pairing code"></p>
        <button type="submit" name="decision" value="allow">Allow</button>
        <button type="submit" name="decision" value="deny" formnovalidate>Deny</button>
        </form></body></html>
        """
    }

    private static func parseForm(_ body: Data) -> [String: String] {
        guard let raw = String(data: body, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            out[parts[0].removingPercentEncoding ?? parts[0]] = parts[1]
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? parts[1]
        }
        return out
    }

    /// Path without query string, so logs never include OAuth codes or tokens.
    static func pathOnly(_ uri: String) -> String {
        let raw: String
        if let q = uri.firstIndex(of: "?") {
            raw = String(uri[..<q])
        } else {
            raw = uri
        }
        if raw.contains("://"), let url = URL(string: raw) {
            let path = url.path
            return Self.stripTrailingSlash(path.isEmpty ? "/" : path)
        }
        return Self.stripTrailingSlash(raw.isEmpty ? "/" : raw)
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }
}

struct HTTPReply: Sendable {
    var status: HTTPResponseStatus
    var headers: HTTPHeaders
    var body: Data
    var contentType: String

    init(status: HTTPResponseStatus, headers: HTTPHeaders = HTTPHeaders(), body: Data, contentType: String = "application/json") {
        self.status = status
        self.headers = headers
        self.body = body
        self.contentType = contentType
    }
}

struct HTTPListenService: Service {
    let server: RemoteHTTPServer

    func run() async throws {
        try await server.bind()
    }
}
#endif
