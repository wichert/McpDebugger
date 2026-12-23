import Foundation

struct ToolCall: Sendable {
    static let title = "tools/call"

    let id = UUID()
    let arguments: JSONValue
    /// The call itself, plus any token refresh, the call again with the new token, and the
    /// cancellation notice if it was stopped.
    var exchanges: [HTTPExchange] = []
    /// Nil until the server has returned a result.
    var result: ToolResult?

    /// The exchange that decides how the call went: the last one, apart from a cancellation notice.
    var main: HTTPExchange? { exchanges.last { $0.title != "notifications/cancelled" } }
    /// The first attempt, which Retry belongs to.
    var first: HTTPExchange? { exchanges.first { $0.title == Self.title } }
}

struct ToolResult: Equatable, Sendable {
    let raw: JSONValue
    /// The raw result as text, cut to what fits on screen.
    let rawText: String
    var isError: Bool { raw["isError"]?.bool ?? false }
    var content: [JSONValue] { raw["content"]?.array ?? [] }
    var structured: JSONValue? { raw["structuredContent"] }

    /// Where the structured content differs from the tool's output schema.
    let mismatches: [SchemaValidator.Problem]

    init(_ raw: JSONValue, mismatches: [SchemaValidator.Problem] = []) {
        self.raw = raw
        self.mismatches = mismatches
        rawText = raw.displayText
    }

    /// Checks the reply to a tool call. A result can be there even if a check failed.
    static func read(_ response: HTTPResponseRecord, id: Int, tool: Tool, state: FlowState) -> (Outcome, ToolResult?) {
        var outcome = Outcome()
        if let problem = FlowMachine.accessProblem(response) {
            return (outcome.stopped("\(problem) Go to Authorization and retry \"Authorize in browser\"."), nil)
        }
        if [301, 302, 303, 307, 308].contains(response.status) {
            return (outcome.stopped("The server redirected the call. That is not followed, because the token could end up at another server."), nil)
        }
        let reply = RPCReply.find(id: id, in: response)
        if response.status == 404, state.sessionID != nil {
            return (outcome.stopped("The session has ended. Go to Authorization and retry \"initialize with token\"."), nil)
        }
        if let error = reply?.errorSummary {
            outcome.fail(error)
            switch reply?.error?["code"]?.int {
            case -32020: outcome.note("The tool may have changed. Refresh the tool list, then try again.")
            case -32021, -32042: outcome.note(needsInput)
            default: break
            }
            return (outcome, nil)
        }
        guard response.status == 200 else { return (outcome.stopped("Expected status 200, got \(response.status)."), nil) }
        if response.truncated, reply == nil { return (outcome.stopped("The response is larger than this app can handle."), nil) }
        guard let result = reply?.result else { return (outcome.stopped("The response has no matching JSON-RPC result."), nil) }

        if state.config.version == .v2026 {
            switch result["resultType"]?.string {
            case "complete": break
            case "input_required": return (outcome.stopped(needsInput), nil)
            case nil: outcome.warn("resultType is missing. Treating the result as complete.")
            case let type?: return (outcome.stopped("Unknown resultType: \(type)"), nil)
            }
        }
        outcome.pass("The server returned a result")
        if result["content"]?.array == nil { outcome.fail("The result has no content list.") }
        var mismatches: [SchemaValidator.Problem] = []
        let isError = result["isError"]?.bool ?? false
        if isError { outcome.warn("The tool reports an error (isError).") }
        if let structured = result["structuredContent"] {
            if state.config.version == .v2025, structured.members == nil {
                outcome.fail("structuredContent must be an object in 2025-11-25.")
            }
            if let schema = tool.outputSchema, !isError { mismatches = validate(structured, schema, &outcome) }
        } else if tool.outputSchema != nil, !isError {
            outcome.fail("The tool has an output schema, but the result has no structuredContent.")
        }
        return (outcome, ToolResult(result, mismatches: mismatches))
    }

    /// Returns every difference. The outcome only has the first ones if there are extremely many.
    private static func validate(_ value: JSONValue, _ schema: JSONValue, _ outcome: inout Outcome) -> [SchemaValidator.Problem] {
        do {
            // Different parts of a schema can find the same problem.
            var seen: Set<SchemaValidator.Problem> = []
            let problems = try SchemaValidator.problems(with: value, schema: schema).filter { seen.insert($0).inserted }
            if problems.isEmpty { outcome.pass("structuredContent matches the output schema") }
            let limit = 1000
            for problem in problems.prefix(limit) {
                let separator = problem.path.isEmpty || problem.path.hasPrefix("[") ? "" : "."
                outcome.fail("structuredContent\(separator)\(problem.path): \(problem.text)")
            }
            if problems.count > limit { outcome.fail("… and \(problems.count - limit) more differences from the output schema") }
            return problems
        } catch SchemaValidator.Failure.invalidSchema(let reason) {
            outcome.fail("The output schema cannot be used. \(reason)")
        } catch SchemaValidator.Failure.unsupported(let reason) {
            outcome.warn("structuredContent was not checked. \(reason)")
        } catch {
            outcome.warn("structuredContent was not checked. \(error.localizedDescription)")
        }
        return []
    }

    private static let needsInput = "This tool needs input during the call, which is not supported yet."
}
