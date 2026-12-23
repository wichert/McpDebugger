import Foundation
import Testing
@testable import McpDebugger

struct ToolCheckerTests {
    /// A definition without problems, to change one thing at a time.
    private let good = #"""
        {"name": "tickets_search", "description": "Search support tickets by text. Use tickets_get when you know the number.",
         "inputSchema": {"type": "object", "required": ["text"], "properties": {"text": {"type": "string", "description": "Words to find"}}},
         "annotations": {"readOnlyHint": true}}
        """#

    private func tool(_ changes: String = "{}") throws -> Tool {
        let changes = try #require(JSONValue(parsing: changes)?.members)
        let members = try #require(JSONValue(parsing: good)?.members).filter { member in !changes.contains { $0.name == member.name } }
        return try #require(Tool(.object(members + changes), version: .v2026))
    }

    /// The problems of the first tool, as "fail" or "warn" and the text.
    private func problems(_ tools: Tool..., repeated: Set<String> = []) -> [String] {
        (ToolChecker.check(tools, repeatedNames: repeated)[tools[0].id] ?? []).map { "\($0.level == .failure ? "fail" : "warn"): \($0.text)" }
    }

    private func named(_ name: String) throws -> Tool {
        try tool(#"{"name": "\#(name)", "description": "\#(name) one\#(name) two\#(name) three\#(name) four\#(name) five\#(name) six\#(name) seven\#(name)"}"#)
    }

    @Test func goodToolHasNoProblems() throws { #expect(problems(try tool()) == []) }

    @Test(arguments: [
        (#"{"name": "tickets/search"}"#, "fail: The name may only contain"),
        (#"{"name": "zoë_tickets"}"#, "fail: The name may only contain"),
        (#"{"inputSchema": null}"#, "fail: inputSchema is missing."),
        (#"{"inputSchema": []}"#, "fail: inputSchema must be an object, not array."),
        (#"{"inputSchema": {"additionalProperties": false}}"#, "fail: inputSchema must have type"),
        (#"{"annotations": {"readOnlyHint": "true"}}"#, "fail: The annotation readOnlyHint must be true or false, not string."),
        (#"{"annotations": {"readOnlyHint": true, "openWorldHint": null}}"#, "fail: The annotation openWorldHint must be true or false, not null."),
        (#"{"annotations": {"readOnlyHint": true, "title": 5}}"#, "fail: The annotation title must be a string, not number."),
        (#"{"name": "echo", "annotations": []}"#, "fail: The annotations must be an object, not array."),
        (#"{"name": "get_data"}"#, "warn: The name does not say"),
        (#"{"name": "search"}"#, "warn: The name does not say"),
        (#"{"description": null}"#, "warn: There is no description"),
        (#"{"description": " "}"#, "warn: There is no description"),
        (#"{"description": "Search the tickets by text or number."}"#, "warn: The description has only 7 words"),
        (#"{"inputSchema": {"type": "object"}}"#, "warn: The tool has no arguments"),
        (#"{"inputSchema": {"type": "object", "properties": {}, "additionalProperties": true}}"#, "warn: The tool has no arguments"),
        (#"{"inputSchema": {"type": "object", "required": [], "properties": {"a": {"type": "string"}, "b": true, "c": {"description": ""}}}}"#,
         "warn: Arguments without a description or a list of values: a, b, c."),
        (#"{"inputSchema": {"type": "object", "properties": {"a": {"enum": ["x"]}}}}"#, "warn: inputSchema does not say which arguments are required"),
        (#"{"inputSchema": {"type": "object", "required": [], "properties": {"a": {"type": ["object", "null"], "description": "x"}}}}"#,
         "warn: Object arguments that do not list their properties: a."),
        (#"{"annotations": null}"#, "warn: \"search\" suggests that the tool only reads"),
        (#"{"annotations": {"destructiveHint": false}}"#, "warn: \"search\" suggests that the tool only reads"),
        (#"{"name": "ticketsDelete", "annotations": {}}"#, "warn: \"delete\" suggests that the tool changes something"),
    ])
    func problem(changes: String, expected: String) throws {
        let found = problems(try tool(changes))
        #expect(found.count == 1 && found[0].hasPrefix(expected), "\(found)")
    }

    @Test func everyInvalidAnnotationCounts() throws {
        #expect(problems(try tool(#"{"annotations": {"readOnlyHint": 1, "idempotentHint": "no", "vendor": 5}}"#)).count == 2)
    }

    @Test(arguments: [
        #"{"name": "tickets_delete", "annotations": {"destructiveHint": true}}"#,
        #"{"name": "echo", "annotations": null}"#,
        #"{"inputSchema": {"type": "object", "additionalProperties": false}}"#,
        #"{"description": "この道具はチケットを検索します。番号がわかる場合は別の道具を使ってください。"}"#,
        ##"{"inputSchema": {"type": "object", "required": [], "properties": {"a": {"$ref": "#/$defs/A"}, "b": {"anyOf": [{"$ref": "#/$defs/B"}, {"type": "null"}]}, "c": {"oneOf": [{"const": 1}, {"const": 2}]}}, "$defs": {"A": {"enum": ["x"]}, "B": {"type": "object", "description": "x", "properties": {"y": {}}}}}}"##,
    ])
    func noProblem(changes: String) throws { #expect(problems(try tool(changes)) == []) }

    @Test func nameLength() throws {
        #expect(problems(try tool(#"{"name": "\#(String(repeating: "x", count: 128))"}"#)) == [])
        #expect(problems(try tool(#"{"name": "\#(String(repeating: "x", count: 129))"}"#)) == ["fail: The name is longer than 128 characters."])
    }

    @Test func unusableToolFails() throws {
        let found = problems(try tool(#"""
            {"inputSchema": {"type": "object", "required": [], "properties": {"a": {"type": "number", "description": "x", "x-mcp-header": "A"}}}}
            """#))
        #expect(found.count == 1 && found[0].hasPrefix("fail: Invalid x-mcp-header"), "\(found)")
    }

    @Test func similarNames() throws {
        #expect(problems(try named("TicketsOpen"), try named("ticketsOpen")) == ["warn: The name is almost the same as ticketsOpen."])
        #expect(problems(try named("alpha_one"), try named("beta_two")) == [])
        #expect(problems(try tool(), repeated: ["tickets_search"]).map { $0.prefix(36) } == ["fail: The server lists more than one"])
    }

    @Test func mixedNameStyles() throws {
        let (snake, other, kebab) = (try named("a_b"), try named("c_d"), try named("e-f"))
        #expect(problems(kebab, snake, other) == ["warn: The name is in kebab-case, but other tools use snake_case."])
        #expect(problems(snake, other, kebab) == [])
        // Without a majority all of them are mentioned.
        #expect(problems(snake, kebab) == ["warn: The name is in snake_case, but other tools use kebab-case."])
        #expect(problems(kebab, snake) == ["warn: The name is in kebab-case, but other tools use snake_case."])
        #expect(problems(try named("word"), snake) == [])
    }

    @Test func similarDescriptions() throws {
        func described(_ name: String, _ words: String) throws -> Tool { try tool(#"{"name": "\#(name)", "description": "\#(words) the of to in"}"#) }
        let first = try described("a", "red green blue pink")
        #expect(problems(first, try described("b", "red green gold gray")) == [])
        #expect(problems(first, try described("b", "Red greens")) == ["warn: The description shares most of its words with b. Say when to use which tool."])
        #expect(problems(try described("a", ""), try described("b", "")).allSatisfy { !$0.contains("shares") })
    }

    @Test func words() {
        #expect(ToolChecker.tokens("HTTPServer getTickets_v2 this class-IDs") == ["http", "server", "get", "ticket", "v", "2", "this", "class", "i", "ds"])
    }

    @Test func manyLongDescriptionsAreFast() throws {
        let tools = try (0..<300).map { index in
            let text = (0..<300).map { "word\(String(UnicodeScalar(UInt8(97 + $0 % 26))))\(($0 * index) % 997)" }.joined(separator: " ")
            return try tool(#"{"name": "tool_\#(index)", "description": "\#(text)"}"#)
        }
        let duration = ContinuousClock().measure { _ = ToolChecker.check(tools) }
        print("ToolChecker took \(duration)")
        #expect(duration < .seconds(5))
    }
}
