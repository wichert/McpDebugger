import Foundation

/// Builds the request for each step. Pure: the same state always gives the same request,
/// which is what makes a retry identical to the original.
enum FlowRequests {
    private static let appVersion =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    static let userAgent = Parameter("User-Agent", "McpDebugger/\(appVersion)")

    static func request(for kind: StepKind, _ state: FlowState) -> HTTPRequestSpec? {
        switch kind {
        case .unauthenticated:
            mcp(state.config.version == .v2026 ? "tools/list" : "initialize", id: 1, state, token: false)
        case .resourceMetadata, .authServerMetadata:
            state.probes.first.map {
                HTTPRequestSpec(method: "GET", url: $0, headers: [Parameter("Accept", "application/json"), userAgent])
            }
        case .registration: registration(state)
        case .authorize: authorize(state)
        case .callback: nil
        case .token: token(state)
        case .refresh: refresh(state)
        case .initialize: mcp("initialize", id: 2, state, token: true)
        case .initialized: mcp("notifications/initialized", id: nil, state, token: true)
        case .toolsList:
            mcp("tools/list", id: state.listID, state, token: true,
                params: state.toolsCursor.map { [.init(name: "cursor", value: .string($0))] } ?? [])
        }
    }

    /// Each call needs an ID that was not used before in the session.
    static func toolCall(_ tool: Tool, _ arguments: JSONValue, id: Int, _ state: FlowState) -> HTTPRequestSpec {
        var request = mcp("tools/call", id: id, state, token: true,
                          params: [.init(name: "name", value: .string(tool.name)), .init(name: "arguments", value: arguments)])
        if state.config.version == .v2026 {
            request.headers.append(Parameter("Mcp-Name", Tool.headerValue(tool.name)))
            request.headers += tool.headers(for: arguments)
        }
        request.limits = .toolCall
        return request
    }

    /// 2025-11-25 only: since 2026-07-28, closing the connection is enough.
    static func cancelled(id: Int, _ state: FlowState) -> HTTPRequestSpec {
        mcp("notifications/cancelled", id: nil, state, token: true,
            params: [.init(name: "requestId", value: .number("\(id)")), .init(name: "reason", value: "Stopped by the user")])
    }

    private static func mcp(_ method: String, id: Int?, _ state: FlowState, token: Bool,
                            params extra: [JSONValue.Member] = []) -> HTTPRequestSpec {
        let clientInfo: JSONValue = ["name": "McpDebugger", "version": .string(appVersion)]
        var headers = [Parameter("Content-Type", "application/json"),
                       Parameter("Accept", "application/json, text/event-stream"), userAgent]
        var params = extra

        switch state.config.version {
        case .v2026:
            headers.append(Parameter("MCP-Protocol-Version", ProtocolVersion.v2026.rawValue))
            headers.append(Parameter("Mcp-Method", method))
            params.append(.init(name: "_meta", value: [
                "io.modelcontextprotocol/protocolVersion": .string(ProtocolVersion.v2026.rawValue),
                "io.modelcontextprotocol/clientInfo": clientInfo,
                "io.modelcontextprotocol/clientCapabilities": [:],
            ]))
        case .v2025 where method == "initialize":
            params += [
                .init(name: "protocolVersion", value: .string(ProtocolVersion.v2025.rawValue)),
                .init(name: "capabilities", value: [:]),
                .init(name: "clientInfo", value: clientInfo),
            ]
        case .v2025:
            headers.append(Parameter("MCP-Protocol-Version", state.negotiatedVersion))
            if let session = state.sessionID { headers.append(Parameter("MCP-Session-Id", session)) }
        }
        if token { headers.append(Parameter("Authorization", "Bearer \(state.tokens.access)")) }

        var message: [JSONValue.Member] = [.init(name: "jsonrpc", value: "2.0")]
        if let id { message.append(.init(name: "id", value: .number("\(id)"))) }
        message.append(.init(name: "method", value: .string(method)))
        if !params.isEmpty { message.append(.init(name: "params", value: .object(params))) }
        return HTTPRequestSpec(method: "POST", url: state.server, headers: headers, body: JSONValue.object(message).compact, rpcID: id)
    }

    private static func registration(_ state: FlowState) -> HTTPRequestSpec? {
        guard let url = state.metadata.registrationEndpoint.flatMap(Discovery.httpURL) else { return nil }
        var body: [JSONValue.Member] = [
            .init(name: "client_name", value: "MCP Debugger"),
            .init(name: "redirect_uris", value: [.string(state.config.redirectURI)]),
            .init(name: "grant_types", value: ["authorization_code", "refresh_token"]),
            .init(name: "response_types", value: ["code"]),
            .init(name: "token_endpoint_auth_method", value: .string(registrationAuthMethod(state.metadata).rawValue)),
        ]
        if let scope = state.scope { body.append(.init(name: "scope", value: .string(scope))) }
        if state.config.version == .v2026 { body.append(.init(name: "application_type", value: "native")) }
        return HTTPRequestSpec(
            method: "POST", url: url,
            headers: [Parameter("Content-Type", "application/json"), Parameter("Accept", "application/json"), userAgent],
            body: JSONValue.object(body).compact)
    }

    /// A public client where possible, otherwise something the server does accept.
    private static func registrationAuthMethod(_ metadata: AuthServerMetadata) -> TokenAuthMethod {
        guard let supported = metadata.tokenEndpointAuthMethodsSupported else { return .none }
        return [TokenAuthMethod.none, .basic, .post].first { supported.contains($0.rawValue) } ?? .none
    }

    private static func authorize(_ state: FlowState) -> HTTPRequestSpec? {
        guard let endpoint = state.metadata.authorizationEndpoint.flatMap(Discovery.httpURL),
              var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: true),
              let client = state.client else { return nil }
        var parameters = [
            Parameter("response_type", "code"),
            Parameter("client_id", client.id),
            Parameter("redirect_uri", state.config.redirectURI),
            Parameter("code_challenge", state.pkce.challenge),
            Parameter("code_challenge_method", "S256"),
            Parameter("state", state.stateParameter),
            Parameter("resource", state.resource),
        ]
        if let scope = state.scope { parameters.append(Parameter("scope", scope)) }
        let existing = parts.percentEncodedQuery.map { $0.isEmpty ? "" : $0 + "&" } ?? ""
        parts.percentEncodedQuery = existing + FormEncoding.encode(parameters)
        return parts.url.map { HTTPRequestSpec(method: "GET", url: $0) }
    }

    private static func token(_ state: FlowState) -> HTTPRequestSpec? {
        tokenEndpoint(state, [
            Parameter("grant_type", "authorization_code"),
            Parameter("code", state.code),
            Parameter("redirect_uri", state.config.redirectURI),
            Parameter("code_verifier", state.pkce.verifier),
            Parameter("resource", state.resource),
        ])
    }

    /// The resource is sent again, as RFC 8707 asks, so the new token is for the same server.
    private static func refresh(_ state: FlowState) -> HTTPRequestSpec? {
        guard let token = state.tokens.refresh else { return nil }
        return tokenEndpoint(state, [
            Parameter("grant_type", "refresh_token"),
            Parameter("refresh_token", token),
            Parameter("resource", state.resource),
        ])
    }

    private static func tokenEndpoint(_ state: FlowState, _ form: [Parameter]) -> HTTPRequestSpec? {
        guard let url = state.metadata.tokenEndpoint.flatMap(Discovery.httpURL), let client = state.client else { return nil }
        var headers = [Parameter("Content-Type", "application/x-www-form-urlencoded"),
                       Parameter("Accept", "application/json"), userAgent]
        var parameters = form
        switch client.authMethod {
        case .none:
            parameters.append(Parameter("client_id", client.id))
        case .post:
            parameters.append(Parameter("client_id", client.id))
            parameters.append(Parameter("client_secret", client.secret ?? ""))
        case .basic:
            let pair = "\(FormEncoding.escape(client.id)):\(FormEncoding.escape(client.secret ?? ""))"
            headers.append(Parameter("Authorization", "Basic \(Data(pair.utf8).base64EncodedString())"))
        }
        return HTTPRequestSpec(method: "POST", url: url, headers: headers, body: FormEncoding.encode(parameters))
    }
}
