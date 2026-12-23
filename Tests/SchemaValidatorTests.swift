import Foundation
import Testing
@testable import McpDebugger

/// The validator was also run against the official JSON Schema test suite, which is not included here.
struct SchemaValidatorTests {
    private func problems(_ value: String, _ schema: String, budget: Duration = .seconds(5)) throws -> [String] {
        let (value, schema) = (try #require(JSONValue(parsing: value)), try #require(JSONValue(parsing: schema)))
        return try SchemaValidator.problems(with: value, schema: schema, budget: budget).map { "\($0.path): \($0.text)" }
    }

    @Test(arguments: [
        ("1.0", #"{"type": "integer"}"#, true), ("1.5", #"{"type": "integer"}"#, false),
        ("0.3", #"{"multipleOf": 0.1}"#, true), ("1", #"{"enum": [1.0]}"#, true), ("\"1\"", #"{"const": 1}"#, false),
        ("9007199254740993", #"{"maximum": 9007199254740992}"#, false),
        ("null", #"{"anyOf": [{"type": "string"}, {"type": "null"}]}"#, true),
        (#""😀""#, #"{"maxLength": 1}"#, true),
        ("[1, 1.0]", #"{"uniqueItems": true}"#, false), (#"[{"a":1,"b":2},{"b":2,"a":1}]"#, #"{"uniqueItems": true}"#, false),
        (#""é""#, #"{"const": "é"}"#, false),
        (#"{"a": 1, "b": 2}"#, #"{"allOf": [{"properties": {"a": true}}], "unevaluatedProperties": false}"#, false),
        (#"{"next": {"next": 5}}"#, ##"{"properties": {"next": {"$ref": "#"}}, "type": "object"}"##, false),
        ("[1, \"x\"]", #"{"$schema": "http://json-schema.org/draft-07/schema#", "items": [{"type": "integer"}], "additionalItems": false}"#, false),
    ])
    func values(value: String, schema: String, valid: Bool) throws {
        #expect(try problems(value, schema).isEmpty == valid)
    }

    /// JavaScript rules, where they differ from those of macOS.
    @Test(arguments: [
        ("^a$", "a\n", false), (#"^\d$"#, "٣", false), (#"^\w$"#, "é", false), (#"^\D\W$"#, "é!", true), (#"^[\d&&a]+$"#, "&a1", true),
        ("^[[a]$", "[", true), (#"^\u{1F600}$"#, "😀", true), ("b", "abc", true), (#"^[^\s]+$"#, "a\u{FEFF}", false), (#"^[$]$"#, "$", true),
    ])
    func patterns(pattern: String, text: String, matches: Bool) throws {
        #expect(try SchemaValidator.problems(with: .string(text), schema: ["pattern": .string(pattern)]).isEmpty == matches)
    }

    @Test func alternativesShowTheClosestOne() throws {
        let schema = #"{"anyOf": [{"type": "null"}, {"type": "object", "required": ["id"]}]}"#
        #expect(try problems("{}", schema) == ["id: required, but missing"])
        #expect(try problems("5", schema) == [": matches none of the 2 alternatives in anyOf"])
        #expect(try problems(#"{"a b": {"c": [5]}}"#, #"{"additionalProperties": {"properties": {"c": {"items": {"type": "null"}}}}}"#)
            == [#"["a b"].c[0]: expected null, got number"#])
    }

    @Test(arguments: [#"{"type": "text"}"#, #"{"type": 5}"#, #"{"required": true}"#, #"{"items": [{}]}"#, ##"{"$ref": "#/$defs/x"}"##,
                      #"{"$ref": "https://a.example/x.json"}"#, "5"])
    func wrongSchemas(schema: String) {
        #expect { try problems(#"[{}]"#, schema == #"{"required": true}"# ? #"{"prefixItems": [\#(schema)]}"# : schema) } throws: {
            if case SchemaValidator.Failure.invalidSchema = $0 { true } else { false }
        }
    }

    /// None of these may hang or crash the app.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("5", ##"{"$ref": "#"}"##),
        ("5", ##"{"allOf": [{"$ref": "#"}, {"$ref": "#"}]}"##),
        (#""aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!""#, #"{"pattern": "^(a+)+$"}"#),
        ("5", "{\"$defs\": {" + (0..<40).map { ##""d\##($0)": {"allOf": [{"$ref": "#/$defs/d\##($0 + 1)"}, {"$ref": "#/$defs/d\##($0 + 1)"}]}"## }.joined(separator: ",")
            + ##", "d40": {}}, "$ref": "#/$defs/d0"}"##),
        ("5", #"{"$schema": "http://json-schema.org/draft-04/schema#"}"#),
    ])
    func limits(value: String, schema: String) {
        #expect { try problems(value, schema, budget: .seconds(1)) } throws: {
            if case SchemaValidator.Failure.unsupported = $0 { true } else { false }
        }
    }

    @Test func missingPropertiesAreShownAtTheirObject() throws {
        let value: JSONValue = ["owner": [:], "id": "1"]
        let schema = try #require(JSONValue(parsing: #"{"required": ["name"], "properties": {"owner": {"required": ["e mail", "name"]}, "id": {"type": "integer"}}}"#))
        let found = try SchemaValidator.problems(with: value, schema: schema)
        #expect(found.map(\.location) == ["", "owner", "owner", "id"])
        #expect(found.map(\.remark) == ["name: required, but missing", #"["e mail"]: required, but missing"#, "name: required, but missing", "expected integer, got string"])
    }

    @Test func everyMismatchIsReported() throws {
        let items = (0..<300).map { JSONValue.object([.init(name: "id", value: $0 % 2 == 0 ? .string("\($0)") : .number("\($0)"))]) }
        let schema = try #require(JSONValue(parsing: ##"{"type": "object", "properties": {"rows": {"items": {"allOf": [{"$ref": "#/$defs/Row"}, {"$ref": "#/$defs/Row"}]}}}, "$defs": {"Row": {"properties": {"id": {"type": "integer"}}}}}"##))
        let tool = try #require(Tool(["name": "t", "inputSchema": ["type": "object"], "outputSchema": schema], version: .v2025))
        var config = FlowConfig()
        config.serverURL = "https://mcp.example.com/mcp"
        config.version = .v2025
        let state = try #require(FlowState(config: config))
        let reply: JSONValue = ["jsonrpc": "2.0", "id": 1, "result": ["content": [], "structuredContent": ["rows": .array(items)]]]
        let response = HTTPResponseRecord(status: 200, headers: [Parameter("Content-Type", "application/json")], body: reply.compact)
        let (outcome, result) = ToolResult.read(response, id: 1, tool: tool, state: state)
        let expected = stride(from: 0, to: 300, by: 2).map { "rows[\($0)].id" }
        #expect(result?.mismatches.map(\.path) == expected)
        #expect(outcome.checks.filter { $0.level == .failure }.map(\.text) == expected.map { "structuredContent.\($0): expected integer, got string" })
    }

    @Test func largeResult() throws {
        let item: JSONValue = ["id": 1, "name": "x", "tags": ["a", "b"], "score": .number("1.5")]
        let schema = #"{"items": {"type": "object", "required": ["id"], "properties": {"id": {"type": "integer"}, "name": {"type": "string"}, "tags": {"items": {"type": "string"}}, "score": {"minimum": 0}}}}"#
        #expect(try problems(JSONValue.array(Array(repeating: item, count: 5000)).compact, schema) == [])
    }
}
