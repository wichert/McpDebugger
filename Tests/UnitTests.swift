import CFNetwork
import Foundation
import Testing
@testable import McpDebugger

struct UnitTests {
    /// Otherwise a build from Xcode, or a test run, could replace itself with a release.
    @Test @MainActor func developmentBuildsDoNotUpdate() {
        #expect(Updates() == nil)
    }

    @Test func refreshBeforeExpiry() {
        let now = Date()
        func tokens(_ lifetime: TimeInterval, left: TimeInterval, refresh: String? = "r") -> Tokens {
            Tokens(access: "a", refresh: refresh, expiry: now.addingTimeInterval(left), lifetime: lifetime)
        }
        #expect(tokens(300, left: 29).expiresSoon(at: now))
        #expect(!tokens(300, left: 31).expiresSoon(at: now))
        #expect(tokens(10, left: 4).expiresSoon(at: now))
        #expect(!tokens(10, left: 6).expiresSoon(at: now))
        #expect(!tokens(300, left: 1, refresh: nil).expiresSoon(at: now))
        #expect(!Tokens(access: "a", refresh: "r").expiresSoon(at: now))
    }

    @Test func refreshRequest() throws {
        var config = FlowConfig()
        config.serverURL = "https://mcp.example.com/mcp"
        var state = try #require(FlowState(config: config))
        state.metadata.tokenEndpoint = "https://auth.example.com/token"
        state.client = ClientCredentials(id: "c", secret: "s", authMethod: .basic)
        #expect(FlowRequests.request(for: .refresh, state) == nil)
        state.tokens.refresh = "r t"
        let request = try #require(FlowRequests.request(for: .refresh, state))
        #expect(request.url.absoluteString == "https://auth.example.com/token" && request.isForm)
        #expect(request.body == "grant_type=refresh_token&refresh_token=r%20t&resource=https%3A%2F%2Fmcp.example.com%2Fmcp")
        #expect(request.headers.contains(Parameter("Authorization", "Basic Yzpz")))
    }

    @Test func eventStreamIsFormatted() {
        let stream = ": hi\r\n\r\nevent: message\r\ndata: {\"b\":1,\r\ndata: \"a\":\"x\u{2028}y\"}\r\nid: 7\r\n\r\ndata: plain\n\ndata: {\"cut"
        #expect(ServerSentEvents.formatted(stream) == """
            : hi

            event: message
            data: {
              "b": 1,
              "a": "x\u{2028}y"
            }
            id: 7

            data: plain

            data: {"cut
            """)
        #expect(ServerSentEvents.formatted("data: plain\n\n") == nil)
        let long = ServerSentEvents.formatted(String(repeating: "data: {\"a\":1}\n\n", count: 100_000))
        #expect((long?.utf8.count ?? 0) < JSONValue.displayLimit * 2)
        #expect(long?.hasSuffix("(shortened for display)") == true)
    }

    @Test func headersHideSecrets() {
        func summary(_ name: String, _ value: String) -> String? {
            Parameter(name, value).headerSummary.map { $0.shown + "<\($0.standIn)>" }
        }
        #expect(summary("Authorization", "Bearer abc.def") == "Bearer <secret>")
        #expect(summary("authorization", "Basic dTpw") == "Basic <secret>")
        #expect(summary("Authorization", "abc") == "<secret>")
        #expect(summary("Authorization", "Bearer ") == nil)
        #expect(summary("Accept", "application/json") == nil)
        #expect(summary("Cookie", "sid=a=b==; theme=dark;lang=") == "<sid, theme, lang>")
        #expect(summary("Cookie", "nameless; a=1") == "<unnamed, a>")
        #expect(summary("Cookie", "") == nil)
        #expect(summary("Set-Cookie", "sid=a=b; Path=/; Expires=Wed, 09 Jun 2027 10:18:14 GMT; HttpOnly") == "<sid>")
        #expect(summary("set-cookie", "a=1; Expires=Wed, 09 Jun 2027 10:18:14 GMT, b=2; Secure,c=3") == "<a, b, c>")
        #expect(summary("Set-Cookie", "nameless; Path=/") == "<unnamed>")
    }

    @Test func challengeWithQuotedCommasAndSeveralSchemes() {
        let header = #"Basic realm="a, b", Bearer error="invalid_token", scope="x y", Resource_Metadata="https://a.example/m?x=1,2", error_description="say \"hi\"", DPoP algs=ES256"#
        let challenges = AuthChallenge.parse(header)
        #expect(challenges.map(\.scheme) == ["Basic", "Bearer", "DPoP"])
        #expect(challenges[0].parameters["realm"] == "a, b")
        #expect(challenges[1].parameters == [
            "error": "invalid_token", "scope": "x y", "resource_metadata": "https://a.example/m?x=1,2",
            "error_description": #"say "hi""#,
        ])
        #expect(AuthChallenge.bearer(in: "bearer")?.parameters == [:])
    }

    @Test(arguments: ["", ",,,", "=", "Basic abc==", "Bearer x=\"unterminated", "Bearer x=\"\\"])
    func malformedChallengesDoNotHangOrCrash(header: String) {
        _ = AuthChallenge.parse(header)
    }

    @Test func discoveryOrder() {
        func strings(_ urls: [URL]) -> [String] { urls.map(\.absoluteString) }
        #expect(strings(Discovery.resourceMetadataURLs(for: URL(string: "https://example.com/public/mcp")!)) == [
            "https://example.com/.well-known/oauth-protected-resource/public/mcp",
            "https://example.com/.well-known/oauth-protected-resource",
        ])
        #expect(strings(Discovery.resourceMetadataURLs(for: URL(string: "https://example.com/")!)) == [
            "https://example.com/.well-known/oauth-protected-resource",
        ])
        #expect(strings(Discovery.authServerMetadataURLs(for: URL(string: "https://auth.example.com/tenant1")!)) == [
            "https://auth.example.com/.well-known/oauth-authorization-server/tenant1",
            "https://auth.example.com/.well-known/openid-configuration/tenant1",
            "https://auth.example.com/tenant1/.well-known/openid-configuration",
        ])
        #expect(strings(Discovery.authServerMetadataURLs(for: URL(string: "https://auth.example.com")!)) == [
            "https://auth.example.com/.well-known/oauth-authorization-server",
            "https://auth.example.com/.well-known/openid-configuration",
        ])
    }

    @Test func resourceMatching() {
        let server = URL(string: "https://mcp.example.com/v1/mcp")!
        #expect(Discovery.match(resource: "https://MCP.example.com/v1/mcp", server: server) == .exact)
        #expect(Discovery.match(resource: "https://mcp.example.com", server: server) == .parent)
        #expect(Discovery.match(resource: "https://mcp.example.com/v1", server: server) == .parent)
        #expect(Discovery.match(resource: "https://mcp.example.com/v", server: server) == .mismatch)
        #expect(Discovery.match(resource: "https://other.example.com/v1/mcp", server: server) == .mismatch)
        #expect(Discovery.canonicalResource(URL(string: "HTTPS://Example.com/#x")!) == "https://example.com")
    }

    /// Test vector from RFC 7636 appendix B.
    @Test func pkce() {
        #expect(PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge
            == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(PKCE.random().verifier.count == 43)
    }

    @Test func issuerTable() {
        func verdict(_ received: String?, _ advertised: Bool) -> IssuerVerdict {
            .evaluate(received: received, recorded: "https://a.example", advertised: advertised)
        }
        #expect(verdict("https://a.example", true) == .match)
        #expect(verdict("https://a.example/", true) == .mismatch)
        #expect(verdict(nil, true) == .missing)
        #expect(verdict("https://a.example", false) == .match)
        #expect(verdict("https://b.example", false) == .mismatch)
        #expect(verdict(nil, false) == .notProvided)
    }

    @Test func eventStream() {
        #expect(ServerSentEvents.payloads(in: ": hi\r\nid: 1\r\ndata:\r\n\r\ndata: a\ndata: b\n\ndata: c\n\n") == ["", "a\nb", "c"])
    }

    /// Runs the quoted text through a real shell.
    @Test func curlQuoting() throws {
        let nasty = "it's $HOME `id` \"x\" \\ !\n%41 {a,b}"
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", "printf %s \(CurlCommand.quote(nasty))"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == nasty)
    }

    @Test func curlProxy() {
        let request = HTTPRequestSpec(method: "GET", url: URL(string: "https://a.example/")!)
        #expect(!CurlCommand.make(request, proxy: .direct).contains("--proxy"))
        #expect(CurlCommand.make(request, proxy: .http(host: "127.0.0.1", port: 9090)).contains("--proxy 'http://127.0.0.1:9090'"))
        #expect(ProxyChoice.socks(host: "::1", port: 1080).curlURL == "socks5h://[::1]:1080")
    }

    @Test func proxySelection() {
        func choose(_ settings: [String: Any]) -> ProxyChoice {
            let url = URL(string: "https://a.example/")!
            let list = CFNetworkCopyProxiesForURL(url as CFURL, settings as CFDictionary).takeRetainedValue()
            return ProxyResolver.choose(from: list, url: url)
        }
        #expect(choose([:]) == .direct)
        let https: [String: Any] = ["HTTPSEnable": 1, "HTTPSProxy": "proxy.example", "HTTPSPort": 3128]
        #expect(choose(https) == .http(host: "proxy.example", port: 3128))
        #expect(choose(https.merging(["ExceptionsList": ["*.example"]]) { $1 }) == .direct)
        let script = "function FindProxyForURL(url, host) { return 'PROXY pac.example:8080'; }"
        #expect(choose(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigJavaScript": script]) == .http(host: "pac.example", port: 8080))
    }

    /// Settings as macOS reports them, including an exception that has to be ignored.
    static func systemProxy(port: Int) -> [String: Any] {
        ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port, "HTTPSEnable": 0,
         "ExceptionsList": ["localhost", "127.0.0.1"], "FTPPassive": 1]
    }

    @Test func localhostOverride() async {
        let local = URL(string: "http://localhost:8900/mcp")!
        let system = Self.systemProxy(port: 9090)
        #expect(ProxyOverride.localhost(URL(string: "https://a.example/")!, system: system) == nil)
        #expect(ProxyOverride.localhost(local, system: ["HTTPEnable": 0, "HTTPProxy": "127.0.0.1", "HTTPPort": 9090]) == nil)
        let override = ProxyOverride.localhost(local, system: system)
        #expect(await ProxyResolver.proxy(for: local, override: override) == .http(host: "127.0.0.1", port: 9090))
    }

    @Test func settingsFromAnOlderVersionStillLoad() throws {
        let config = try JSONDecoder().decode(FlowConfig.self, from: Data(#"{"serverURL":"https://a.example/mcp"}"#.utf8))
        #expect(config.serverURL == "https://a.example/mcp" && !config.proxyLocalhost)
        #expect(config.redirectURI == FlowConfig().redirectURI)
    }

    @Test func callbackParsing() {
        let redirect = URL(string: "http://localhost:8765/callback")!
        #expect(CallbackListener.parse("GET /callback?code=a&state=b HTTP/1.1\r\nHost: x", redirect: redirect)?.url.absoluteString
            == "http://localhost:8765/callback?code=a&state=b")
        #expect(CallbackListener.parse("GET /favicon.ico HTTP/1.1", redirect: redirect) == nil)
        #expect(CallbackListener.parse("GET /callback HTTP/1.1", redirect: redirect) == nil)
        #expect(CallbackListener.parse("nonsense", redirect: redirect) == nil)
    }

    @Test func clientSecretIsNotSaved() throws {
        var config = FlowConfig()
        config.clientSecret = "hunter2"
        #expect(!String(decoding: try JSONEncoder().encode(config), as: UTF8.self).contains("hunter2"))
    }
}
