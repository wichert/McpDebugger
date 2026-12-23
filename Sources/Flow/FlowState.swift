import Foundation

enum ProtocolVersion: String, CaseIterable, Codable, Sendable {
    case v2026 = "2026-07-28"
    case v2025 = "2025-11-25"
}

enum RegistrationMode: String, CaseIterable, Codable, Sendable {
    case dynamic = "Dynamic (DCR)"
    case preregistered = "Pre-registered"
}

struct FlowConfig: Codable, Equatable, Sendable {
    var serverURL = ""
    /// Use the macOS proxy for servers on this Mac too. macOS skips it for those.
    var proxyLocalhost = false
    var version = ProtocolVersion.v2026
    var registration = RegistrationMode.dynamic
    var redirectURI = "http://localhost:8765/callback"
    var scopeOverride = ""
    /// Ask for offline_access when the authorization server lists it, as 2026-07-28 allows.
    var offlineAccess = false
    var clientID = ""
    var clientSecret = ""
    var authMethod = TokenAuthMethod.none
    var expectedIssuer = ""

    /// The client secret is left out on purpose: it is kept in memory only.
    private enum CodingKeys: String, CodingKey {
        case serverURL, proxyLocalhost, version, registration, redirectURI, scopeOverride, offlineAccess, clientID, authMethod, expectedIssuer
    }

    /// Server URL, or nil while it is incomplete.
    var server: URL? { Discovery.httpURL(serverURL.trimmingCharacters(in: .whitespacesAndNewlines)) }

    /// What has to be fixed before a flow can start.
    var problem: String? {
        if server == nil { return "Enter an http or https server URL." }
        guard let redirect = URL(string: redirectURI), redirect.scheme == "http", Discovery.isLoopback(redirect),
              let port = redirect.port, (1...65535).contains(port) else {
            return "The redirect URI must look like http://localhost:8765/callback."
        }
        if registration == .preregistered {
            if clientID.isEmpty { return "Enter the client ID." }
            if authMethod != .none, clientSecret.isEmpty { return "Enter the client secret." }
        }
        return nil
    }
}

extension FlowConfig {
    /// Fields that are missing keep their default, so settings saved by an older version still load.
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func load<T: Decodable>(_ key: CodingKeys, _ field: inout T) throws {
            if let value = try values.decodeIfPresent(T.self, forKey: key) { field = value }
        }
        try load(.serverURL, &serverURL)
        try load(.proxyLocalhost, &proxyLocalhost)
        try load(.version, &version)
        try load(.registration, &registration)
        try load(.redirectURI, &redirectURI)
        try load(.scopeOverride, &scopeOverride)
        try load(.offlineAccess, &offlineAccess)
        try load(.clientID, &clientID)
        try load(.authMethod, &authMethod)
        try load(.expectedIssuer, &expectedIssuer)
    }
}

enum StepKind: Equatable, Sendable {
    case unauthenticated, resourceMetadata, authServerMetadata, registration
    case authorize, callback, token, refresh
    case initialize, initialized, toolsList

    static func sequence(for config: FlowConfig) -> [StepKind] {
        [.unauthenticated, .resourceMetadata, .authServerMetadata]
            + (config.registration == .dynamic ? [.registration] : [])
            + [.authorize, .callback, .token]
            + (config.version == .v2025 ? [.initialize, .initialized] : [])
            + [.toolsList]
    }

    func title(_ version: ProtocolVersion) -> String {
        switch self {
        case .unauthenticated: version == .v2026 ? "tools/list without token" : "initialize without token"
        case .resourceMetadata: "Protected resource metadata"
        case .authServerMetadata: "Authorization server metadata"
        case .registration: "Register client (DCR)"
        case .authorize: "Authorize in browser"
        case .callback: "Callback with code"
        case .token: "Exchange code for token"
        case .refresh: "Refresh access token"
        case .initialize: "initialize with token"
        case .initialized: "notifications/initialized"
        case .toolsList: "tools/list with token"
        }
    }
}

/// Everything the flow has learned so far. A value type, so that each step can keep the
/// state from before it ran and a retry can go back to it.
struct FlowState: Equatable, Sendable {
    let config: FlowConfig
    let server: URL
    /// The step to run next. Nil when the flow is complete.
    var next: StepKind? = .unauthenticated

    /// Discovery locations still to try, current one first.
    var probes: [URL] = []
    var probingChallengeURL = false
    var redirects = 0

    var challengeScope: String?
    var resource: String
    var resourceScopes: [String]?
    var issuer = ""
    var metadata = AuthServerMetadata()
    var client: ClientCredentials?
    var pkce = PKCE.random()
    var stateParameter = PKCE.randomString()
    var code = ""
    var tokens = Tokens()
    /// The step to run again once a rejected access token has been refreshed.
    var resumeAfterRefresh: StepKind?
    /// Set after a refresh, so that a token that is rejected again does not refresh in a loop.
    var refreshTried = false
    var sessionID: String?
    var negotiatedVersion: String

    var tools: [Tool] = []
    /// Names that the server gave to more than one tool. Only the first of those is in `tools`.
    var repeatedToolNames: Set<String> = []
    /// Cursors of the pages fetched so far, in order. The last one is the page to fetch next.
    var toolsCursors: [String] = []
    var toolsCursor: String? { toolsCursors.last }
    /// JSON-RPC ID of the next tools/list request.
    var listID = 3

    init?(config: FlowConfig) {
        guard config.problem == nil, let server = config.server else { return nil }
        self.config = config
        self.server = server
        resource = Discovery.canonicalResource(server)
        negotiatedVersion = config.version.rawValue
    }

    /// Scope to request: the user's override, the 401 challenge, then the resource metadata.
    /// Plus offline_access if that is turned on and the authorization server supports it.
    var scope: String? {
        var scopes = baseScope?.split(separator: " ").map(String.init) ?? []
        if offlineAccessSupported, !scopes.contains(Self.offlineAccess) { scopes.append(Self.offlineAccess) }
        return scopes.isEmpty ? nil : scopes.joined(separator: " ")
    }

    static let offlineAccess = "offline_access"

    var offlineAccessSupported: Bool {
        config.offlineAccess && metadata.scopesSupported?.contains(Self.offlineAccess) == true
    }

    private var baseScope: String? {
        let override = config.scopeOverride.trimmingCharacters(in: .whitespaces)
        if !override.isEmpty { return override }
        if let challengeScope, !challengeScope.isEmpty { return challengeScope }
        guard let resourceScopes, !resourceScopes.isEmpty else { return nil }
        return resourceScopes.joined(separator: " ")
    }
}

struct Check: Equatable, Sendable {
    enum Level: Sendable { case pass, note, warning, failure }
    var level: Level
    var text: String
}

extension StepKind {
    /// Steps that send the access token to the MCP server.
    var usesAccessToken: Bool { [.initialize, .initialized, .toolsList].contains(self) }
}

/// Result of looking at a response.
struct Outcome: Sendable {
    var checks: [Check] = []
    /// State to continue with. Nil when the flow cannot technically go on.
    var next: FlowState?

    var failed: Bool { checks.contains { $0.level == .failure } }

    mutating func pass(_ text: String) { checks.append(Check(level: .pass, text: text)) }
    mutating func note(_ text: String) { checks.append(Check(level: .note, text: text)) }
    mutating func warn(_ text: String) { checks.append(Check(level: .warning, text: text)) }
    mutating func fail(_ text: String) { checks.append(Check(level: .failure, text: text)) }

    /// Records a failure that leaves nothing to continue with.
    func stopped(_ text: String) -> Outcome {
        var copy = self
        copy.fail(text)
        copy.next = nil
        return copy
    }
}
