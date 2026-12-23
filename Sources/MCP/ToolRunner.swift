import Foundation
import Observation

/// Invokes tools with the token and session that the flow ended with.
@MainActor @Observable
final class ToolRunner {
    /// The finished flow. Nil while there is none.
    private(set) var session: FlowState?
    var selection: Tool.ID?
    private(set) var drafts: [Tool.ID: ToolDraft] = [:]
    /// What is wrong with the definitions. Tools without problems are not in here.
    private(set) var checks: [Tool.ID: [Check]] = [:]
    /// The last call of each tool.
    private(set) var calls: [Tool.ID: ToolCall] = [:]
    private(set) var nextID = 1
    private(set) var runningTool: Tool.ID?

    /// Called when a refresh replaced the tokens, so the flow can use them too.
    var tokensChanged: (@MainActor (Tokens) -> Void)?

    private var task: Task<Void, Never>?
    private var stopRequested = false

    var tools: [Tool] { session?.tools ?? [] }
    var isRunning: Bool { runningTool != nil }
    var selectedTool: Tool? { tools.first { $0.id == selection } }

    /// What is wrong with the definition of a tool, and with the result of its last call.
    func problems(_ id: Tool.ID) -> [Check] {
        let call = calls[id]
        let broken = call?.result == nil ? [] : call?.main?.outcome.checks.filter { $0.level == .failure } ?? []
        return broken + (checks[id] ?? [])
    }

    /// Takes over a finished flow. Input and results stay for tools that did not change.
    func load(_ state: FlowState) {
        let old = Dictionary(uniqueKeysWithValues: tools.map { ($0.id, $0) })
        session = state
        checks = ToolChecker.check(state.tools, repeatedNames: state.repeatedToolNames)
        nextID = max(nextID, state.listID + 1)
        let unchanged = Set(state.tools.filter { old[$0.id]?.inputSchema == $0.inputSchema }.map(\.id))
        drafts = Dictionary(uniqueKeysWithValues: state.tools.map { tool in
            (tool.id, (unchanged.contains(tool.id) ? drafts[tool.id] : nil) ?? ToolDraft(schema: tool.inputSchema))
        })
        // A result was checked against the output schema of that moment.
        let sameOutput = Set(state.tools.filter { old[$0.id]?.outputSchema == $0.outputSchema }.map(\.id))
        calls = calls.filter { unchanged.contains($0.key) && sameOutput.contains($0.key) }
        if selectedTool == nil { selection = tools.first?.id }
    }

    func clear() {
        task?.cancel()
        session = nil
        checks = [:]
        drafts = [:]
        calls = [:]
        runningTool = nil
    }

    func edit(_ id: Tool.ID, _ change: (inout ToolDraft) -> Void) {
        guard var draft = drafts[id] else { return }
        change(&draft)
        drafts[id] = draft
    }

    func canInvoke(_ tool: Tool) -> Bool { !isRunning && tool.problem == nil && drafts[tool.id]?.arguments != nil }

    func invoke(_ tool: Tool) {
        guard canInvoke(tool), let arguments = drafts[tool.id]?.arguments else { return }
        call(tool, arguments)
    }

    /// Runs the tool again with the arguments of its last call.
    func retry(_ tool: Tool) {
        guard !isRunning, let arguments = calls[tool.id]?.arguments else { return }
        call(tool, arguments)
    }

    func stop() {
        stopRequested = true
        task?.cancel()
    }

    /// Waits for the current call to finish. Used by the tests.
    func settle() async { await task?.value }

    private func call(_ tool: Tool, _ arguments: JSONValue) {
        guard session != nil else { return }
        stopRequested = false
        runningTool = tool.id
        let call = ToolCall(arguments: arguments)
        calls[tool.id] = call
        task = Task {
            await run(tool, arguments, call.id)
            // After clear() a newer call may be running already.
            if calls[tool.id]?.id == call.id { runningTool = nil }
        }
    }

    /// Refreshes the access token first if it is about to expire, and once more if the server
    /// rejects it.
    private func run(_ tool: Tool, _ arguments: JSONValue, _ callID: UUID) async {
        var refreshed = false
        if session?.tokens.expiresSoon() == true {
            guard await refresh(tool, callID) else { return }
            refreshed = true
        }
        while let session, calls[tool.id]?.id == callID {
            let id = nextID
            nextID += 1
            let request = FlowRequests.toolCall(tool, arguments, id: id, session)
            let exchange = add(HTTPExchange(title: ToolCall.title, request: request), to: tool)
            do {
                let response = try await perform(request, exchange, tool, session)
                if response.status == 401, !refreshed, session.tokens.refresh != nil, let problem = FlowMachine.accessProblem(response) {
                    var outcome = Outcome()
                    outcome.warn("\(problem) Refreshing it and trying again.")
                    finish(exchange, tool, outcome)
                    guard await refresh(tool, callID) else { return }
                    refreshed = true
                    continue
                }
                // Parsing a large result takes a moment, so that happens off the main thread.
                let (outcome, result) = await Task.detached { ToolResult.read(response, id: id, tool: tool, state: session) }.value
                finish(exchange, tool, outcome)
                if calls[tool.id]?.id == callID { calls[tool.id]?.result = result }
            } catch {
                finish(exchange, tool, HTTPExchange.failure(error))
                guard Task.isCancelled, stopRequested, session.config.version == .v2025 else { return }
                // This task is cancelled, so the notice needs a task of its own.
                await Task { await sendCancelled(tool, id, session) }.value
            }
            return
        }
    }

    /// Gets a new access token. Returns whether that worked.
    private func refresh(_ tool: Tool, _ callID: UUID) async -> Bool {
        guard var current = session else { return false }
        current.next = .refresh
        current.resumeAfterRefresh = nil
        let request = FlowRequests.request(for: .refresh, current)
        let exchange = add(HTTPExchange(title: StepKind.refresh.title(current.config.version), request: request), to: tool)
        guard let request else {
            finish(exchange, tool, Outcome().stopped("The refresh request cannot be built."))
            return false
        }
        let outcome: Outcome
        do {
            outcome = FlowMachine.refresh(try await perform(request, exchange, tool, current), current)
        } catch {
            outcome = HTTPExchange.failure(error)
        }
        finish(exchange, tool, outcome)
        guard !outcome.failed, let tokens = outcome.next?.tokens, calls[tool.id]?.id == callID, session != nil else { return false }
        session?.tokens = tokens
        tokensChanged?(tokens)
        return true
    }

    private func add(_ exchange: HTTPExchange, to tool: Tool) -> HTTPExchange.ID {
        calls[tool.id]?.exchanges.append(exchange)
        return exchange.id
    }

    /// Since closing the connection does not stop a call in 2025-11-25, the server has to be told.
    private func sendCancelled(_ tool: Tool, _ id: Int, _ session: FlowState) async {
        let request = FlowRequests.cancelled(id: id, session)
        let exchange = HTTPExchange(title: "notifications/cancelled", request: request)
        calls[tool.id]?.exchanges.append(exchange)
        do {
            let response = try await perform(request, exchange.id, tool, session)
            var outcome = Outcome()
            if (200..<300).contains(response.status) {
                outcome.pass("The server accepted the cancellation")
            } else {
                outcome.warn("The server answered the cancellation with status \(response.status).")
            }
            finish(exchange.id, tool, outcome)
        } catch {
            finish(exchange.id, tool, HTTPExchange.failure(error))
        }
    }

    private func perform(_ request: HTTPRequestSpec, _ id: HTTPExchange.ID, _ tool: Tool, _ session: FlowState) async throws -> HTTPResponseRecord {
        try await HTTPExchange.perform(request, proxyLocalhost: session.config.proxyLocalhost) { update(id, tool, $0) }
    }

    private func finish(_ id: HTTPExchange.ID, _ tool: Tool, _ outcome: Outcome) {
        update(id, tool) {
            $0.outcome = outcome
            $0.running = false
        }
    }

    private func update(_ id: HTTPExchange.ID, _ tool: Tool, _ change: (inout HTTPExchange) -> Void) {
        if let index = calls[tool.id]?.exchanges.firstIndex(where: { $0.id == id }) { change(&calls[tool.id]!.exchanges[index]) }
    }
}
