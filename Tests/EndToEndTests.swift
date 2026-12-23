import Foundation
import Testing
@testable import McpDebugger

/// Runs complete flows over real HTTP against tools/mock_server.py.
@MainActor @Suite(.serialized)
final class EndToEndTests {
    private let process = Process()
    private let base: String

    init() throws {
        let root = try #require(ProcessInfo.processInfo.environment["MCP_DEBUGGER_ROOT"])
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["\(root)/tools/mock_server.py", "0"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        base = "http://127.0.0.1:\(port.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    deinit { process.terminate() }

    private func runner(_ scenario: String, _ version: ProtocolVersion = .v2026, _ change: (inout FlowConfig) -> Void = { _ in }) -> FlowRunner {
        var config = FlowConfig()
        config.serverURL = "\(base)/\(scenario)/mcp"
        config.version = version
        config.redirectURI = "http://localhost:18765/callback"
        change(&config)
        // Stands in for the browser: follows the redirect to the callback listener.
        return FlowRunner(config: config, defaults: nil) { url in
            Task.detached { _ = try? await URLSession.shared.data(from: url) }
        }
    }

    private func runAll(_ runner: FlowRunner) async {
        runner.runToEnd()
        await runner.settle()
    }

    private func failures(_ runner: FlowRunner) -> [String] {
        runner.steps.last?.outcome.checks.filter { $0.level == .failure }.map(\.text) ?? []
    }

    @Test(arguments: ProtocolVersion.allCases)
    func dynamicRegistration(version: ProtocolVersion) async throws {
        let runner = runner("ok", version)
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        #expect(runner.steps.map(\.kind) == StepKind.sequence(for: runner.config))
        // One of the mock tools breaks the 2026-07-28 rules, which gives a warning.
        #expect(runner.steps.dropLast().allSatisfy { $0.status == .passed })
        #expect(runner.steps.last?.status == (version == .v2026 ? .warning : .passed))
        #expect(runner.upcoming.isEmpty)
        let registration = try #require(runner.steps.first { $0.kind == .registration }?.request?.body)
        #expect(registration.contains(#""application_type":"native""#) == (version == .v2026))
    }

    @Test(arguments: ProtocolVersion.allCases, [TokenAuthMethod.basic, .post])
    func preregistered(version: ProtocolVersion, method: TokenAuthMethod) async {
        let runner = runner("ok", version) {
            $0.registration = .preregistered
            $0.clientID = "static-client"
            $0.clientSecret = "static-secret"
            $0.authMethod = method
            $0.expectedIssuer = "\(base)/ok"
        }
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        #expect(!runner.steps.contains { $0.kind == .registration })
    }

    @Test func wrongSecretShowsTheServersAnswer() async {
        let runner = runner("ok") {
            $0.registration = .preregistered
            $0.clientID = "static-client"
            $0.clientSecret = "wrong"
            $0.authMethod = .basic
        }
        await runAll(runner)
        #expect(runner.steps.last?.response?.status == 401)
        #expect(failures(runner).first?.contains("invalid_client") == true)
    }

    @Test func credentialsForAnotherIssuerStopTheFlow() async {
        let runner = runner("ok") {
            $0.registration = .preregistered
            $0.clientID = "static-client"
            $0.expectedIssuer = "https://elsewhere.example"
        }
        await runAll(runner)
        #expect(runner.steps.last?.kind == .authServerMetadata)
        #expect(runner.steps.last?.canContinueAnyway == true)
    }

    @Test(arguments: [("nopkce", StepKind.authServerMetadata), ("wrongissuer", .authServerMetadata), ("wrongiss", .callback)])
    func violationsStopUntilOverridden(scenario: String, kind: StepKind) async throws {
        let runner = runner(scenario)
        await runAll(runner)
        let step = try #require(runner.steps.last)
        #expect(step.kind == kind && step.canContinueAnyway)
        #expect(!runner.canAdvance)
        runner.continueAnyway(step.id)
        await runner.settle()
        #expect(runner.isComplete, "\(failures(runner))")
    }

    @Test func wrongIssOnlyWarnsIn2025() async {
        let runner = runner("wrongiss", .v2025)
        await runAll(runner)
        #expect(runner.isComplete)
        #expect(runner.steps.first { $0.kind == .callback }?.status == .warning)
    }

    @Test(arguments: ["nochallenge", "redirect"])
    func extraDiscoveryStepsAreVisible(scenario: String) async {
        let runner = runner(scenario)
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        #expect(runner.steps.filter { $0.kind == .resourceMetadata }.compactMap(\.response?.status)
            == (scenario == "redirect" ? [302, 200] : [404, 200]))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ProtocolVersion.allCases)
    func openEventStream(version: ProtocolVersion) async {
        let runner = runner("sse", version)
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        #expect(runner.steps.last?.response?.isEventStream == true)
        #expect((runner.steps.last?.transport.duration ?? 99) < 5)
    }

    @Test func serverWithoutAuthorizationGivesAWarning() async {
        let runner = runner("open")
        runner.nextStep()
        await runner.settle()
        #expect(runner.steps.map(\.status) == [.warning])
        #expect(runner.canAdvance)
    }

    @Test func retryRewindsAndSendsTheSameRequest() async throws {
        let runner = runner("ok")
        await runAll(runner)
        let original = runner.steps
        let index = try #require(original.firstIndex { $0.kind == .registration })
        runner.retry(original[index].id)
        await runner.settle()
        #expect(runner.steps.count == index + 1)
        #expect(runner.steps[index].request == original[index].request)
        #expect(runner.state?.tokens.access == "")
        #expect(runner.upcoming.first == .authorize)
        await runAll(runner)
        #expect(runner.isComplete)
    }

    @Test func retryingTheTokenRequestFailsAndTheBrowserStepRecovers() async throws {
        let runner = runner("ok")
        await runAll(runner)
        let token = try #require(runner.steps.first { $0.kind == .token })
        runner.retry(token.id)
        await runner.settle()
        #expect(failures(runner).first?.contains("invalid_grant") == true)
        #expect(runner.upcoming.first == .toolsList)

        let callback = try #require(runner.steps.first { $0.kind == .callback })
        let url = runner.steps.first { $0.kind == .authorize }?.request?.url
        runner.retry(callback.id)
        await runner.settle()
        #expect(runner.steps.first { $0.kind == .authorize }?.request?.url == url)
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
    }

    @Test func stopWhileWaitingForTheBrowser() async throws {
        var config = runner("ok").config
        config.redirectURI = "http://127.0.0.1:18766/callback"
        let runner = FlowRunner(config: config, defaults: nil) { _ in }
        runner.runToEnd()
        while runner.steps.last?.kind != .callback { try await Task.sleep(for: .milliseconds(20)) }
        runner.stop()
        await runner.settle()
        #expect(!runner.isRunning)
        #expect(failures(runner) == ["Stopped. Use Retry to try again."])
        runner.reset()
        await runner.settle()
        #expect(runner.steps.isEmpty && runner.canAdvance)
    }

    @Test func unreachableServer() async {
        let runner = runner("ok") { $0.serverURL = "http://127.0.0.1:1/mcp" }
        await runAll(runner)
        #expect(runner.steps.count == 1 && runner.steps[0].status == .failed)
        #expect(runner.steps[0].response == nil)
    }

    // MARK: Tools

    private func toolRunner(_ scenario: String = "ok", _ version: ProtocolVersion = .v2026) async -> FlowRunner {
        let runner = runner(scenario, version)
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        return runner
    }

    /// Invokes a tool with JSON arguments and returns the finished call.
    @discardableResult
    private func call(_ runner: FlowRunner, _ name: String, _ arguments: String = "{}") async throws -> ToolCall {
        let tool = try #require(runner.tools.tools.first { $0.name == name })
        runner.tools.edit(name) {
            $0.useJSON(true)
            $0.json = arguments
        }
        runner.tools.invoke(tool)
        await runner.tools.settle()
        #expect(!runner.tools.isRunning)
        return try #require(runner.tools.calls[name])
    }

    private func problems(_ call: ToolCall) -> String {
        call.exchanges[0].outcome.checks.filter { $0.level == .failure || $0.level == .note }.map(\.text).joined(separator: " ")
    }

    @Test func toolsNeedACompleteFlow() async throws {
        let runner = runner("ok")
        #expect(runner.tools.tools.isEmpty)
        await runAll(runner)
        #expect(runner.pane == .authorization)
        #expect(runner.tools.tools.count == 15)
        runner.pane = .tools
        try await call(runner, "echo", #"{"text":"x"}"#)
        runner.retry(try #require(runner.steps.first { $0.kind == .registration }).id)
        await runner.settle()
        #expect(runner.pane == .authorization && runner.tools.tools.isEmpty && runner.tools.calls.isEmpty)
    }

    @Test func toolDefinitionsAreChecked() async throws {
        let runner = await toolRunner("unclear")
        func levels(_ name: String) -> [Check.Level] { runner.tools.checks[name]?.map(\.level) ?? [] }
        #expect(runner.tools.tools.count == 7)
        #expect(levels("tickets_search") == [.failure, .warning])
        #expect(levels("tickets_get") == [.warning, .warning])
        #expect(levels("get_data") == [.warning, .warning, .warning, .warning, .warning])
        #expect(levels("delete") == [.warning, .warning, .warning, .warning, .warning])
        #expect(levels("ticketsGet") == [.warning, .warning])
        #expect(levels("weekly report!") == [.failure])
        #expect(levels("users_find") == [.failure])
        runner.retry(runner.steps[0].id)
        await runner.settle()
        #expect(runner.tools.checks.isEmpty)
    }

    @Test(arguments: ProtocolVersion.allCases, ["ok", "sse"])
    func invokeTool(version: ProtocolVersion, scenario: String) async throws {
        let runner = await toolRunner(scenario, version)
        let result = try await call(runner, "create_ticket", #"{"title":"Zoë 😀","priority":"low","estimate":1.50}"#)
        #expect(result.exchanges.count == 1 && result.exchanges[0].status == .passed, "\(problems(result))")
        #expect(result.result?.structured?["ticket"]?["title"] == "Zoë 😀")
        #expect(result.exchanges[0].request?.body?.contains("1.50") == true)
        #expect(runner.pane == .authorization)
    }

    @Test func argumentsAsHeaders() async throws {
        let runner = await toolRunner()
        for arguments in [#"{"region":"Zürich","options":{"count":3,"force":true}}"#, #"{"region":""}"#, #"{"region":" x"}"#] {
            let result = try await call(runner, "sync_region", arguments)
            #expect(result.exchanges[0].status == .passed, "\(problems(result))")
        }
        let broken = try #require(runner.tools.tools.first { $0.name == "broken_header" })
        #expect(broken.problem != nil && !runner.tools.canInvoke(broken))
        #expect(runner.steps.last?.status == .warning)
    }

    @Test(arguments: ProtocolVersion.allCases)
    func toolProblems(version: ProtocolVersion) async throws {
        let runner = await toolRunner("ok", version)
        let toolError = try await call(runner, "tool_error")
        #expect(toolError.result?.isError == true && toolError.exchanges[0].status == .warning)
        let protocolError = try await call(runner, "protocol_error")
        #expect(protocolError.result == nil && problems(protocolError).contains("-32602"))
        let missing = try await call(runner, "missing_output")
        #expect(missing.result != nil && problems(missing).contains("structuredContent"))
        let input = try await call(runner, "needs_input")
        #expect(input.result == nil && problems(input).contains("not supported yet"))
    }

    @Test(arguments: ProtocolVersion.allCases)
    func structuredContentIsValidated(version: ProtocolVersion) async throws {
        let runner = await toolRunner("ok", version)
        let good = try await call(runner, "create_ticket", #"{"title":"Hello"}"#)
        #expect(good.exchanges[0].outcome.checks.contains { $0.level == .pass && $0.text.contains("matches the output schema") })
        let wrong = try await call(runner, "wrong_output")
        #expect(wrong.result != nil)
        #expect(wrong.exchanges[0].outcome.checks.filter { $0.level == .failure }.map(\.text) == [
            "structuredContent.owner: required, but missing",
            "structuredContent.id: expected integer, got string",
            #"structuredContent.tags[1]: must be one of ["a","b"], got "c""#,
            "structuredContent.extra: not in the schema, which allows no other properties",
        ])
        #expect(wrong.result?.mismatches.map(\.location) == ["", "id", "tags[1]", "extra"])
        #expect(runner.tools.problems("wrong_output").filter { $0.level == .failure }.count == 4)
        #expect(runner.tools.problems("create_ticket").allSatisfy { $0.level == .warning })
        let external = try await call(runner, "external_schema")
        #expect(problems(external).contains("must not fetch"))
    }

    @Test func endedSession() async throws {
        let runner = await toolRunner("ok", .v2025)
        try await call(runner, "end_session")
        let ended = try await call(runner, "echo")
        #expect(problems(ended).contains("session has ended"))
    }

    private func titles(_ call: ToolCall) -> [String] { call.exchanges.map(\.title) }

    @Test(arguments: ProtocolVersion.allCases)
    func toolCallRefreshesARejectedToken(version: ProtocolVersion) async throws {
        let runner = await toolRunner("ok", version)
        let first = try #require(runner.state?.tokens)
        #expect(first.refresh != nil && first.lifetime == 3600)
        #expect(runner.steps.first { $0.kind == .token }?.outcome.checks.contains { $0.text == "Received a refresh token" } == true)

        try await call(runner, "expire_token")
        let echo = try await call(runner, "echo", #"{"text":"again"}"#)
        #expect(titles(echo) == ["tools/call", "Refresh access token", "tools/call"])
        #expect(echo.exchanges.map(\.status) == [.warning, .passed, .passed], "\(echo.exchanges.map(\.outcome.checks))")
        #expect(echo.exchanges[0].outcome.checks.first?.text.contains("The access token is invalid") == true)
        #expect(echo.result != nil && echo.first?.id == echo.exchanges[0].id && echo.main?.id == echo.exchanges[2].id)
        // The refresh token was replaced, and the flow knows the new tokens.
        let second = try #require(runner.state?.tokens)
        #expect(second.refresh != first.refresh && second.access != first.access)
        #expect(runner.tools.session?.tokens == second)

        let plain = try await call(runner, "echo")
        #expect(titles(plain) == ["tools/call"])
    }

    @Test func failedRefreshLeadsBackToAuthorization() async throws {
        let runner = await toolRunner()
        try await call(runner, "expire_all")
        let echo = try await call(runner, "echo")
        #expect(titles(echo) == ["tools/call", "Refresh access token"])
        #expect(echo.result == nil && echo.main?.status == .failed)
        #expect(echo.main?.outcome.checks.contains { $0.text.contains("invalid_grant") } == true)
        #expect(echo.main?.outcome.checks.contains { $0.text.contains("Authorize in browser") } == true)
        // Refreshing the tool list fails too, and has to lead back to the diagram.
        runner.pane = .tools
        runner.refreshTools()
        await runner.settle()
        #expect(runner.pane == .authorization && runner.steps.last?.kind == .refresh && runner.steps.last?.status == .failed)
        #expect(runner.tools.tools.isEmpty)
    }

    @Test(arguments: ProtocolVersion.allCases)
    func flowRefreshesARejectedToken(version: ProtocolVersion) async throws {
        let runner = await toolRunner("ok", version)
        try await call(runner, "expire_token")
        runner.pane = .tools
        runner.refreshTools()
        await runner.settle()
        #expect(runner.isComplete && runner.pane == .tools, "\(failures(runner))")
        #expect(runner.steps.suffix(3).map(\.kind) == [.toolsList, .refresh, .toolsList])
        // In 2026-07-28 the list warns about broken_header.
        #expect(runner.steps.suffix(3).map(\.status) == [.warning, .passed, version == .v2026 ? .warning : .passed])
        // The tools use the token that the flow got.
        let echo = try await call(runner, "echo")
        #expect(titles(echo) == ["tools/call"] && echo.main?.status == .passed)

        // The server replaces refresh tokens, so sending the old one again fails.
        let refresh = try #require(runner.steps.last { $0.kind == .refresh })
        runner.retry(refresh.id)
        await runner.settle()
        #expect(runner.steps.last?.kind == .refresh && failures(runner).first?.contains("invalid_grant") == true)
        #expect(runner.upcoming == [.toolsList])
    }

    @Test func toolCallRefreshesATokenThatIsAboutToExpire() async throws {
        let runner = await toolRunner("shortlived")
        #expect(runner.state?.tokens.lifetime == 3)
        try await Task.sleep(for: .seconds(1.6))
        let echo = try await call(runner, "echo")
        #expect(titles(echo) == ["Refresh access token", "tools/call"])
        #expect(echo.exchanges.map(\.status) == [.passed, .passed] && echo.first?.id == echo.exchanges[1].id)
    }

    private func requestedScope(_ runner: FlowRunner) -> String? {
        let url = runner.steps.first { $0.kind == .authorize }?.request?.url
        return url.flatMap { FormEncoding.decode($0.query(percentEncoded: true) ?? "").first { $0.name == "scope" }?.value }
    }

    @Test func offlineAccessIsOnlyAddedWhenTurnedOn() async throws {
        let plain = await toolRunner()
        #expect(requestedScope(plain) == "tools:read")

        let runner = runner("ok") { $0.offlineAccess = true }
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        #expect(requestedScope(runner) == "tools:read offline_access")
        let checks = runner.steps.flatMap(\.outcome.checks).map(\.text)
        #expect(checks.contains("offline_access is supported, so it is added to the scope"))
        #expect(checks.contains("All requested scopes were granted"))
        #expect(runner.steps.first { $0.kind == .registration }?.request?.body?.contains("tools:read offline_access") == true)
    }

    @Test(arguments: ProtocolVersion.allCases)
    func serverThatListsOfflineAccess(version: ProtocolVersion) async throws {
        let runner = runner("offline", version) { $0.offlineAccess = true }
        await runAll(runner)
        #expect(runner.isComplete, "\(failures(runner))")
        let check = runner.steps.first { $0.kind == .resourceMetadata }?.outcome.checks.first { $0.text.contains("includes offline_access") }
        #expect(check?.level == (version == .v2026 ? .warning : .note))
        #expect(requestedScope(runner) == "tools:read offline_access")
    }

    @Test func withoutRefreshTokenTheUserMustAuthorizeAgain() async throws {
        let runner = await toolRunner("norefresh")
        #expect(runner.state?.tokens.refresh == nil)
        #expect(runner.steps.first { $0.kind == .token }?.outcome.checks.contains { $0.text.contains("No refresh token") } == true)
        try await call(runner, "expire_token")
        let echo = try await call(runner, "echo")
        #expect(titles(echo) == ["tools/call"] && problems(echo).contains("Authorize in browser"))
    }

    @Test func pagedListAndRefresh() async throws {
        let runner = await toolRunner("paged", .v2025)
        #expect(runner.tools.tools.count == 15)
        #expect(runner.steps.suffix(4).map(\.title) == ["tools/list with token"] + (2...4).map { "tools/list with token, page \($0)" })
        runner.pane = .tools
        try await call(runner, "echo", #"{"text":"kept"}"#)
        // The mock server rejects request IDs that were used before in the session.
        runner.refreshTools()
        await runner.settle()
        #expect(runner.isComplete, "\(failures(runner))")
        #expect(runner.pane == .tools && runner.tools.tools.count == 15)
        #expect(runner.tools.calls["echo"]?.result != nil)
        runner.tools.retry(runner.tools.tools[0])
        await runner.tools.settle()
        let again = try #require(runner.tools.calls["echo"])
        #expect(again.exchanges[0].status == .passed && again.arguments == ["text": "kept"], "\(problems(again))")
    }

    @Test(.timeLimit(.minutes(1)), arguments: ProtocolVersion.allCases)
    func stopTool(version: ProtocolVersion) async throws {
        let runner = await toolRunner("ok", version)
        runner.tools.invoke(try #require(runner.tools.tools.first { $0.name == "slow" }))
        try await Task.sleep(for: .milliseconds(300))
        #expect(runner.tools.isRunning)
        runner.tools.stop()
        await runner.tools.settle()
        let stopped = try #require(runner.tools.calls["slow"])
        #expect(!runner.tools.isRunning && problems(stopped) == "Stopped. Use Retry to try again.")
        #expect(stopped.exchanges.map(\.title) == (version == .v2025 ? ["tools/call", "notifications/cancelled"] : ["tools/call"]))
        #expect(stopped.exchanges.last?.response?.status == (version == .v2025 ? 202 : nil))
        let next = try await call(runner, "echo")
        #expect(next.result != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func resetDuringACall() async throws {
        let runner = await toolRunner()
        runner.tools.invoke(try #require(runner.tools.tools.first { $0.name == "slow" }))
        runner.reset()
        await runner.settle()
        await runner.tools.settle()
        #expect(!runner.tools.isRunning && runner.tools.calls.isEmpty && runner.tools.tools.isEmpty)
    }

    /// Nothing listens on port 1, so an answer proves that the request went to the proxy.
    /// The mock server plays the proxy and answers 404.
    @Test func localhostThroughProxy() async throws {
        let request = HTTPRequestSpec(method: "GET", url: URL(string: "http://localhost:1/")!)
        await #expect(throws: (any Error).self) { try await HTTPClient.send(request) }
        let port = try #require(URL(string: base)?.port)
        let override = ProxyOverride.localhost(request.url, system: UnitTests.systemProxy(port: port))
        var (response, transport) = try await HTTPClient.send(request, proxy: override)
        transport.proxy = await ProxyResolver.proxy(for: request.url, override: override)
        #expect(response.status == 404)
        #expect(transport.usedProxy == true)
    }

    /// The copied command must do the same as the request it came from.
    private func output(ofCurl command: String?) throws -> String {
        let curl = Process()
        curl.executableURL = URL(filePath: "/bin/sh")
        // Through stdin, because Process splits accents off letters in its arguments.
        let (input, pipe) = (Pipe(), Pipe())
        curl.standardInput = input
        curl.standardOutput = pipe
        curl.standardError = FileHandle.nullDevice
        try curl.run()
        try input.fileHandleForWriting.write(contentsOf: Data(try #require(command).utf8))
        try input.fileHandleForWriting.close()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test func copiedCurlCommandWorks() async throws {
        let runner = await toolRunner()
        let list = try output(ofCurl: runner.steps.last?.curl)
        #expect(list.contains("200 OK") && list.contains("echo"))
        for region in ["it's Zürich", ""] {
            let sync = try await call(runner, "sync_region", #"{"region":"\#(region)"}"#)
            let reply = try output(ofCurl: sync.exchanges[0].curl)
            #expect(reply.contains("200 OK") && reply.contains("region"), "\(reply)")
        }
    }
}
