import Foundation

/// Checks a response against the spec and works out the state to continue with.
enum FlowMachine {
    static func apply(_ response: HTTPResponseRecord, to state: FlowState) -> Outcome {
        guard let kind = state.next else { return Outcome() }
        if [301, 302, 303, 307, 308].contains(response.status) { return redirect(response, kind, state) }
        return switch kind {
        case .unauthenticated: unauthenticated(response, state)
        case .resourceMetadata: resourceMetadata(response, state)
        case .authServerMetadata: authServerMetadata(response, state)
        case .registration: registration(response, state)
        case .token: token(response, state)
        case .refresh: refresh(response, state)
        case .initialize, .initialized, .toolsList: authenticated(response, kind, state)
        case .authorize, .callback: Outcome()
        }
    }

    // MARK: Redirects

    private static func redirect(_ response: HTTPResponseRecord, _ kind: StepKind, _ state: FlowState) -> Outcome {
        var outcome = Outcome()
        guard kind == .resourceMetadata || kind == .authServerMetadata, let current = state.probes.first else {
            return outcome.stopped("The server redirected a POST request. Those are not followed, because the body or token could end up at another server.")
        }
        guard let location = response.header("Location"),
              let target = URL(string: location, relativeTo: current)?.absoluteURL,
              Discovery.httpURL(target.absoluteString) != nil else {
            return outcome.stopped("Redirect without a usable Location header.")
        }
        guard state.redirects < 5 else { return outcome.stopped("Too many redirects.") }
        var next = state
        next.probes[0] = target
        next.redirects += 1
        outcome.next = next
        if Discovery.isSecure(current), !Discovery.isSecure(target) {
            outcome.fail("Redirects from HTTPS to plain HTTP: \(target.absoluteString)")
        } else if Discovery.origin(current) != Discovery.origin(target) {
            outcome.warn("Redirects to a different origin: \(target.absoluteString)")
        } else {
            outcome.note("Redirects to \(target.absoluteString)")
        }
        return outcome
    }

    // MARK: Step 1

    private static func unauthenticated(_ response: HTTPResponseRecord, _ state: FlowState) -> Outcome {
        var outcome = Outcome()
        var next = state
        next.next = .resourceMetadata
        next.probes = Discovery.resourceMetadataURLs(for: state.server)
        let fallback = "Trying the well-known locations instead."

        if response.status == 401 {
            outcome.pass("Server asks for authorization with 401")
            if let header = response.header("WWW-Authenticate") {
                if let challenge = AuthChallenge.bearer(in: header) {
                    next.challengeScope = challenge.parameters["scope"]
                    if let location = challenge.parameters["resource_metadata"] {
                        if let url = Discovery.httpURL(location) {
                            outcome.pass("Challenge has a resource_metadata URL")
                            next.probes = [url]
                            next.probingChallengeURL = true
                        } else {
                            outcome.fail("resource_metadata is not an absolute URL: \(location)")
                        }
                    } else {
                        outcome.note("Challenge has no resource_metadata. \(fallback)")
                    }
                    if let scope = next.challengeScope {
                        outcome.note("Challenge asks for scope: \(scope)")
                        offlineAccessAdvertised(scope.split(separator: " ").map(String.init), "The challenge's scope", state, &outcome)
                    }
                } else {
                    outcome.warn("WWW-Authenticate has no Bearer challenge. \(fallback)")
                }
            } else {
                outcome.warn("The 401 has no WWW-Authenticate header, which HTTP requires. \(fallback)")
            }
        } else if (200..<300).contains(response.status) {
            outcome.warn("Server answered without a token, so this request needs no authorization. Continuing with the well-known locations.")
        } else {
            outcome.fail("Expected 401, got \(response.status).")
            if let error = RPCReply.find(id: 1, in: response)?.errorSummary { outcome.note(error) }
        }
        outcome.next = next
        return outcome
    }

    // MARK: Discovery

    /// Handles a discovery location that did not give a usable document.
    private static func probeFailed(_ reason: String, _ state: FlowState) -> Outcome {
        var outcome = Outcome()
        var next = state
        next.redirects = 0
        if state.probingChallengeURL {
            next.probingChallengeURL = false
            next.probes = Discovery.resourceMetadataURLs(for: state.server)
            outcome.next = next
            outcome.fail("The URL from the 401 challenge does not work: \(reason)")
            return outcome
        }
        next.probes.removeFirst()
        guard !next.probes.isEmpty else { return outcome.stopped("\(reason) No locations left to try.") }
        outcome.next = next
        outcome.note("\(reason) Trying the next location.")
        return outcome
    }

    private static func document<T: Decodable>(_ type: T.Type, _ response: HTTPResponseRecord) -> Result<T, Reason> {
        guard response.status == 200 else { return .failure(Reason(text: "Got status \(response.status).")) }
        do { return .success(try response.decode(type)) } catch {
            return .failure(Reason(text: "The response is not a valid metadata document."))
        }
    }

    private struct Reason: Error { var text: String }

    private static func resourceMetadata(_ response: HTTPResponseRecord, _ state: FlowState) -> Outcome {
        let metadata: ResourceMetadata
        switch document(ResourceMetadata.self, response) {
        case .failure(let reason): return probeFailed(reason.text, state)
        case .success(let value): metadata = value
        }
        var outcome = Outcome()
        var next = state

        if let resource = metadata.resource {
            switch Discovery.match(resource: resource, server: state.server) {
            case .exact:
                outcome.pass("resource matches the server URL")
                next.resource = resource
            case .parent:
                outcome.warn("resource is \(resource), which is broader than the server URL")
                next.resource = resource
            case .mismatch:
                outcome.fail("resource is \(resource), which does not match the server URL. Clients must not use this document.")
            }
        } else {
            outcome.fail("The required field resource is missing.")
        }

        guard let servers = metadata.authorizationServers, let issuer = servers.first else {
            return outcome.stopped("authorization_servers must list at least one authorization server.")
        }
        guard let issuerURL = Discovery.httpURL(issuer) else {
            return outcome.stopped("The authorization server is not a valid URL: \(issuer)")
        }
        outcome.pass("Authorization server: \(issuer)")
        if servers.count > 1 { outcome.note("\(servers.count) authorization servers listed; using the first.") }
        requireSecure(issuerURL, "authorization server", &outcome)

        next.resourceScopes = metadata.scopesSupported
        offlineAccessAdvertised(metadata.scopesSupported ?? [], "scopes_supported", state, &outcome)
        next.issuer = issuer
        next.probes = Discovery.authServerMetadataURLs(for: issuerURL)
        next.probingChallengeURL = false
        next.redirects = 0
        next.next = .authServerMetadata
        outcome.next = next
        return outcome
    }

    /// Since 2026-07-28, refresh tokens are the client's business, not a resource requirement.
    private static func offlineAccessAdvertised(_ scopes: [String], _ source: String, _ state: FlowState, _ outcome: inout Outcome) {
        guard scopes.contains(FlowState.offlineAccess) else { return }
        let text = "\(source) includes offline_access. MCP servers should not list it, because refresh tokens are not a resource requirement. Asking for it is up to the client."
        if state.config.version == .v2026 { outcome.warn(text) } else { outcome.note(text + " (This advice is new in 2026-07-28.)") }
    }

    private static func requireSecure(_ url: URL, _ name: String, _ outcome: inout Outcome) {
        if !Discovery.isSecure(url) { outcome.fail("The \(name) must use HTTPS: \(url.absoluteString)") }
    }

    private static func authServerMetadata(_ response: HTTPResponseRecord, _ state: FlowState) -> Outcome {
        let metadata: AuthServerMetadata
        switch document(AuthServerMetadata.self, response) {
        case .failure(let reason): return probeFailed(reason.text, state)
        case .success(let value): metadata = value
        }
        let config = state.config
        var outcome = Outcome()
        var next = state
        next.metadata = metadata

        if metadata.issuer == state.issuer {
            outcome.pass("issuer matches")
        } else {
            outcome.fail("issuer is \(metadata.issuer ?? "missing"), expected exactly \(state.issuer). Clients must not use this document.")
            next.issuer = metadata.issuer ?? state.issuer
        }

        if let methods = metadata.codeChallengeMethodsSupported {
            if methods.contains("S256") {
                outcome.pass("PKCE with S256 is supported")
            } else {
                outcome.fail("code_challenge_methods_supported does not include S256.")
            }
        } else {
            outcome.fail("code_challenge_methods_supported is missing. Clients must refuse to proceed.")
        }

        for (name, value) in [("authorization_endpoint", metadata.authorizationEndpoint),
                              ("token_endpoint", metadata.tokenEndpoint)] {
            guard let url = value.flatMap(Discovery.httpURL) else {
                return outcome.stopped("\(name) is missing or not a valid URL.")
            }
            requireSecure(url, name, &outcome)
        }

        if config.offlineAccess {
            if next.offlineAccessSupported {
                outcome.pass("offline_access is supported, so it is added to the scope")
            } else {
                outcome.note("offline_access is not in scopes_supported, so it is not requested.")
            }
        }

        switch config.registration {
        case .dynamic:
            guard let url = metadata.registrationEndpoint.flatMap(Discovery.httpURL) else {
                return outcome.stopped("There is no registration_endpoint, so the server does not support DCR. Use a pre-registered client.")
            }
            requireSecure(url, "registration_endpoint", &outcome)
            outcome.pass("DCR is supported")
            if config.version == .v2026 {
                outcome.note("DCR is deprecated as of 2026-07-28 in favour of Client ID Metadata Documents.")
            }
            next.next = .registration
        case .preregistered:
            let expected = config.expectedIssuer.trimmingCharacters(in: .whitespaces)
            if expected.isEmpty {
                outcome.note("No expected issuer set, so it is not checked that these credentials belong to this server.")
            } else if expected == next.issuer {
                outcome.pass("Credentials belong to this issuer")
            } else {
                outcome.fail("These credentials are for \(expected), not \(next.issuer). Clients must not reuse them with another server.")
            }
            let supported = metadata.tokenEndpointAuthMethodsSupported ?? [TokenAuthMethod.basic.rawValue]
            if !supported.contains(config.authMethod.rawValue) {
                outcome.warn("Token auth method \(config.authMethod.rawValue) is not among the supported methods: \(supported.joined(separator: ", "))")
            }
            next.client = ClientCredentials(
                id: config.clientID, secret: config.authMethod == .none ? nil : config.clientSecret, authMethod: config.authMethod)
            prepareAuthorization(&next)
        }
        outcome.next = next
        return outcome
    }

    /// Every authorization attempt gets fresh PKCE and state values.
    private static func prepareAuthorization(_ state: inout FlowState) {
        state.pkce = .random()
        state.stateParameter = PKCE.randomString()
        state.next = .authorize
    }

    // MARK: Registration

    private static func registration(_ response: HTTPResponseRecord, _ state: FlowState) -> Outcome {
        var outcome = Outcome()
        guard (200..<300).contains(response.status) else { return oauthError("Registration failed", response) }
        guard let reply = try? response.decode(RegistrationResponse.self), let id = reply.clientId, !id.isEmpty else {
            return outcome.stopped("The response has no client_id.")
        }
        if response.status == 201 {
            outcome.pass("Client registered")
        } else {
            outcome.warn("Client registered, but with status \(response.status) instead of 201.")
        }
        if let grants = reply.grantTypes, !grants.contains("refresh_token") {
            outcome.note("The server did not register the refresh_token grant, so it may not issue refresh tokens.")
        }
        if let uris = reply.redirectUris, !uris.contains(state.config.redirectURI) {
            outcome.fail("The server registered other redirect URIs: \(uris.joined(separator: ", "))")
        }
        var method = reply.clientSecret == nil ? TokenAuthMethod.none : .basic
        if let name = reply.tokenEndpointAuthMethod {
            if let known = TokenAuthMethod(rawValue: name) {
                method = known
            } else {
                outcome.fail("Unsupported token_endpoint_auth_method: \(name)")
            }
        }
        if method != .none, reply.clientSecret == nil {
            outcome.fail("The server selected \(method.rawValue) but sent no client_secret.")
        }
        var next = state
        next.client = ClientCredentials(id: id, secret: reply.clientSecret, authMethod: method)
        prepareAuthorization(&next)
        outcome.next = next
        return outcome
    }

    private static func oauthError(_ prefix: String, _ response: HTTPResponseRecord) -> Outcome {
        let detail = (try? response.decode(OAuthErrorResponse.self))?.summary ?? "no OAuth error in the response"
        return Outcome().stopped("\(prefix) with status \(response.status): \(detail)")
    }

    // MARK: Callback

    static func applyCallback(_ parameters: [Parameter], to state: FlowState) -> Outcome {
        var outcome = Outcome()
        func value(_ name: String) -> String? { parameters.first { $0.name == name }?.value }

        if value("state") == state.stateParameter {
            outcome.pass("state matches")
        } else {
            outcome.fail(value("state") == nil ? "state is missing from the callback." : "state does not match the request.")
        }

        let strict = state.config.version == .v2026
        let verdict = IssuerVerdict.evaluate(
            received: value("iss"), recorded: state.issuer,
            advertised: state.metadata.authorizationResponseIssParameterSupported ?? false)
        switch verdict {
        case .match: outcome.pass("iss matches the authorization server")
        case .notProvided: outcome.note("No iss parameter, and the server does not advertise one.")
        case .mismatch, .missing:
            let text = verdict == .missing
                ? "iss is missing, although the server advertises it."
                : "iss is \(value("iss") ?? ""), expected exactly \(state.issuer)."
            if strict { outcome.fail("\(text) Clients must reject this response.") } else { outcome.warn(text) }
        }

        if let error = value("error") {
            // The spec forbids acting on error details from an unverified issuer.
            if strict, verdict == .mismatch || verdict == .missing {
                return outcome.stopped("The callback reports an error, but it does not come from a verified issuer.")
            }
            return outcome.stopped("Authorization failed: \(value("error_description").map { "\(error): \($0)" } ?? error)")
        }
        guard let code = value("code"), !code.isEmpty else { return outcome.stopped("The callback has no code.") }
        outcome.pass("Received an authorization code")
        var next = state
        next.code = code
        next.next = .token
        outcome.next = next
        return outcome
    }

    // MARK: Token

    private static func token(_ response: HTTPResponseRecord, _ state: FlowState) -> Outcome {
        guard response.status == 200 else { return oauthError("Token request failed", response) }
        var outcome = Outcome()
        guard let read = readTokens(response, state, &outcome) else { return outcome.stopped("The response has no access_token.") }
        let (reply, tokens) = read
        if let requested = state.scope, let granted = reply.scope {
            let missing = Set(requested.split(separator: " ")).subtracting(granted.split(separator: " ")).sorted()
            if missing.isEmpty {
                outcome.pass("All requested scopes were granted")
            } else {
                outcome.warn("Not granted: \(missing.joined(separator: " "))")
            }
        }
        if tokens.refresh != nil {
            outcome.pass("Received a refresh token")
        } else {
            outcome.note("No refresh token, so you will have to authorize again when the access token expires.")
        }
        var next = state
        next.tokens = tokens
        next.refreshTried = false
        next.next = state.config.version == .v2025 ? .initialize : .toolsList
        outcome.next = next
        return outcome
    }

    static func refresh(_ response: HTTPResponseRecord, _ state: FlowState) -> Outcome {
        guard response.status == 200 else {
            var outcome = oauthError("Refreshing the token failed", response)
            outcome.note("Authorize again: under Authorization, retry \"Authorize in browser\".")
            return outcome
        }
        var outcome = Outcome()
        guard var tokens = readTokens(response, state, &outcome)?.1 else { return outcome.stopped("The response has no access_token.") }
        if let new = tokens.refresh, new != state.tokens.refresh {
            outcome.pass("Received a new refresh token, which replaces the old one")
        } else {
            tokens.refresh = state.tokens.refresh
            if state.client?.authMethod == TokenAuthMethod.none {
                outcome.warn("The refresh token was not replaced. OAuth 2.1 requires that for public clients such as this one.")
            } else {
                outcome.note("Keeping the same refresh token.")
            }
        }
        var next = state
        next.tokens = tokens
        next.refreshTried = true
        next.next = state.resumeAfterRefresh
        next.resumeAfterRefresh = nil
        outcome.next = next
        return outcome
    }

    /// Reads a successful token response. Nil if it has no access token.
    private static func readTokens(_ response: HTTPResponseRecord, _ state: FlowState, _ outcome: inout Outcome) -> (TokenResponse, Tokens)? {
        guard let reply = try? response.decode(TokenResponse.self), let access = reply.accessToken, !access.isEmpty else { return nil }
        outcome.pass(state.next == .refresh ? "Received a new access token" : "Received an access token")
        if reply.tokenType?.lowercased() != "bearer" {
            outcome.fail("token_type is \(reply.tokenType ?? "missing"), expected Bearer.")
        }
        var tokens = Tokens(access: access, refresh: reply.refreshToken.flatMap { $0.isEmpty ? nil : $0 })
        // Read separately, so that a server that sends these as text does not break the whole response.
        let json = JSONValue(parsing: response.body)
        func seconds(_ name: String) -> TimeInterval? {
            guard let value = json?[name] else { return nil }
            return value.double ?? value.string.flatMap(Double.init)
        }
        if let lifetime = seconds("expires_in"), lifetime > 0 {
            tokens.lifetime = lifetime
            tokens.expiry = Date().addingTimeInterval(lifetime)
            outcome.note("The access token expires in \(duration(lifetime)).")
        } else if tokens.refresh != nil || state.tokens.refresh != nil {
            outcome.note("expires_in is missing, so the app only refreshes once the server rejects the access token.")
        }
        if let lifetime = seconds("refresh_expires_in"), lifetime > 0 {
            outcome.note("The refresh token expires after \(duration(lifetime)) without use (refresh_expires_in, which is not part of OAuth).")
        }
        return (reply, tokens)
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        return formatter.string(from: seconds) ?? "\(Int(seconds)) seconds"
    }

    // MARK: Authenticated MCP requests

    private static func authenticated(_ response: HTTPResponseRecord, _ kind: StepKind, _ state: FlowState) -> Outcome {
        var outcome = Outcome()
        var next = state
        if response.status == 401, state.tokens.refresh != nil, !state.refreshTried, let problem = accessProblem(response) {
            outcome.warn("\(problem) Refreshing it and trying again.")
            next.resumeAfterRefresh = kind
            next.next = .refresh
            // The server may have seen this ID already.
            if kind == .toolsList { next.listID += 1 }
            outcome.next = next
            return outcome
        }
        if let problem = accessProblem(response) { return outcome.stopped(problem) }
        next.refreshTried = false

        if kind == .initialized {
            guard (200..<300).contains(response.status) else {
                return outcome.stopped("Notification rejected with status \(response.status).")
            }
            if response.status == 202 {
                outcome.pass("Notification accepted")
            } else {
                outcome.warn("Expected status 202, got \(response.status).")
            }
            next.next = .toolsList
            outcome.next = next
            return outcome
        }

        let reply = RPCReply.find(id: kind == .initialize ? 2 : state.listID, in: response)
        if let error = reply?.errorSummary { return outcome.stopped(error) }
        guard response.status == 200 else { return outcome.stopped("Expected status 200, got \(response.status).") }
        guard let result = reply?.result else { return outcome.stopped("The response has no matching JSON-RPC result.") }
        outcome.pass("The server accepts the access token")

        if kind == .initialize {
            next.sessionID = response.header("MCP-Session-Id")
            if let version = result["protocolVersion"]?.string {
                next.negotiatedVersion = version
                if version == state.config.version.rawValue {
                    outcome.pass("Negotiated protocol version \(version)")
                } else {
                    outcome.fail("The server only offers protocol version \(version).")
                }
            } else {
                outcome.fail("protocolVersion is missing from the result.")
            }
            next.next = .initialized
        } else {
            guard let definitions = result["tools"]?.array else { return outcome.stopped("The result has no tools list.") }
            addTools(definitions, to: &next, &outcome)
            if state.config.version == .v2026 {
                let missing = ["resultType", "ttlMs", "cacheScope"].filter { result[$0] == nil }
                if !missing.isEmpty { outcome.warn("Required in 2026-07-28 but missing: \(missing.joined(separator: ", "))") }
            }
            next.next = nil
            if let cursor = result["nextCursor"]?.string {
                if state.toolsCursors.contains(cursor) {
                    outcome.warn("nextCursor points to a page that was already fetched. Stopping here.")
                } else {
                    outcome.note("There are more tools on the next page.")
                    next.toolsCursors.append(cursor)
                    next.listID += 1
                    next.next = .toolsList
                }
            }
        }
        outcome.next = next
        return outcome
    }

    private static func addTools(_ definitions: [JSONValue], to state: inout FlowState, _ outcome: inout Outcome) {
        outcome.pass("\(definitions.count) tool\(definitions.count == 1 ? "" : "s") listed")
        for definition in definitions {
            guard let tool = Tool(definition, version: state.config.version) else {
                outcome.warn("Skipped a tool without a name.")
                continue
            }
            guard !state.tools.contains(where: { $0.name == tool.name }) else {
                outcome.warn("Skipped a second tool with the name \(tool.name).")
                state.repeatedToolNames.insert(tool.name)
                continue
            }
            if let problem = tool.problem { outcome.warn("\(tool.name) cannot be used. \(problem)") }
            if tool.inputSchema["type"]?.string != "object" { outcome.warn("\(tool.name): inputSchema must have type \"object\".") }
            if state.config.version == .v2025, let schema = tool.outputSchema, schema["type"]?.string != "object" {
                outcome.warn("\(tool.name): outputSchema must have type \"object\" in 2025-11-25.")
            }
            state.tools.append(tool)
        }
    }

    /// Why the server refused the access token, if it did.
    static func accessProblem(_ response: HTTPResponseRecord) -> String? {
        let challenge = response.header("WWW-Authenticate").flatMap(AuthChallenge.bearer)?.parameters ?? [:]
        let detail = challenge["error_description"] ?? challenge["error"]
        if response.status == 401 {
            guard let detail else { return "The server rejected the access token." }
            return "The server rejected the access token: \(detail)" + (".!?".contains(detail.last ?? ".") ? "" : ".")
        }
        if response.status == 403, challenge["error"] == "insufficient_scope" {
            return "The token lacks scope. Needed: \(challenge["scope"] ?? "not specified")"
        }
        return nil
    }
}
