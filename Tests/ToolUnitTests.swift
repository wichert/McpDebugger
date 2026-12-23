import Foundation
import Testing
@testable import McpDebugger

struct ToolUnitTests {
    private func json(_ text: String) throws -> JSONValue { try #require(JSONValue(parsing: text)) }

    // MARK: JSON

    @Test func jsonKeepsOrderAndNumbers() throws {
        let text = #"{"z":1.0,"a":[1e5,-0,12345678901234567890,0.1],"m":{"b":null,"a":true}}"#
        #expect(try json(text).compact == text)
        #expect(try json(#"{"a":[1,{}],"b":[]}"#).pretty == "{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": []\n}")
    }

    @Test func jsonStrings() throws {
        #expect(try json(#""a\u00e9\ud83d\ude00\n\/\"""#).string == "aé😀\n/\"")
        #expect(try json(#""\ud83dx""#).string == "\u{FFFD}x")
        let nasty = "quote \" backslash \\ tab \t null \0 é 😀"
        #expect(try json(JSONValue.string(nasty).compact).string == nasty)
        let check = try JSONSerialization.jsonObject(with: Data("[\(JSONValue.string(nasty).compact)]".utf8)) as? [String]
        #expect(check == [nasty])
    }

    @Test(arguments: ["", "{", "[1,]", "{\"a\":1,}", "01", "1.", "+1", "nul", "'a'", "\"\n\"", "[1] 2", "\"\\x\"", "\"\\u12\"", "{a:1}", "-"])
    func invalidJSON(text: String) { #expect(JSONValue(parsing: text) == nil) }

    @Test func deepJSONDoesNotCrash() { #expect(JSONValue(parsing: String(repeating: "[", count: 100_000)) == nil) }

    @Test func longStringsAreShortenedForDisplayOnly() throws {
        let value: JSONValue = ["image": .string(String(repeating: "A", count: 100_000)), "after": "visible"]
        #expect(value.displayText.count < 1000 && value.displayText.contains("visible"))
        #expect(value.compact.count > 100_000)
    }

    @Test func remarksAreAtTheEndOfTheLine() throws {
        let value = try json(#"{"id":"1","tags":["a","b"],"a b":{},"o":{"x":1},"last":2}"#)
        let remarks = ["": ["root"], "id": ["one", "two"], "tags[1]": ["b"], "tags": ["list"], #"["a b"]"#: ["empty"], "o.x": ["x"], "last": ["end"], "none": ["?"]]
        #expect(value.displayTokens(remarks: remarks).map(\.1).joined() == """
            {  ← root
              "id": "1",  ← one; two
              "tags": [  ← list
                "a",
                "b"  ← b
              ],
              "a b": {},  ← empty
              "o": {
                "x": 1  ← x
              },
              "last": 2  ← end
            }
            """)
        #expect(JSONValue.number("5").displayTokens(remarks: ["": ["bad"]]).map(\.1).joined() == "5  ← bad")
    }

    /// Splits in the middle of characters, lines and line endings.
    @Test func eventStreamInPieces() {
        let stream = Data(": hi\r\ndata: é\r\ndata: b\r\n\r\nid: 1\rdata:c\r\rdata: d\n\ndata: unfinished".utf8)
        for size in 1...7 {
            var events = ServerSentEvents()
            var found: [String] = []
            for start in stride(from: 0, to: stream.count, by: size) {
                found += events.append(stream[start..<min(start + size, stream.count)])
            }
            #expect(found == ["é\nb", "c", "d"])
        }
    }

    // MARK: Forms

    private let schema = #"""
        {"type": "object", "required": ["title", "kind", "flag"], "properties": {
          "title": {"type": "string", "minLength": 2},
          "kind": {"$ref": "#/$defs/Kind", "description": "own"},
          "age": {"anyOf": [{"type": "integer", "minimum": 18}, {"type": "null"}], "default": null},
          "size": {"type": ["number", "null"], "default": 1.50},
          "flag": {"type": "boolean"},
          "level": {"oneOf": [{"const": 1, "title": "One"}, {"const": 2, "title": "Two"}]},
          "nested": {"type": "object", "properties": {"x": {"type": "string"}}},
          "any": {}
        }, "$defs": {"Kind": {"type": "string", "enum": ["a", "b"], "description": "other"}}}
        """#

    @Test func formFromSchema() throws {
        let form = SchemaForm(try json(schema))
        #expect(form.fields.map(\.name) == ["title", "kind", "age", "size", "flag", "level", "nested", "any"])
        #expect(form.fields.map(\.kind) == [
            .text, .choice([.init(title: "a", value: "a"), .init(title: "b", value: "b")]), .integer, .number, .boolean,
            .choice([.init(title: "One", value: 1), .init(title: "Two", value: 2)]), .json, .json,
        ])
        #expect(form.fields.filter(\.required).map(\.name) == ["title", "kind", "flag"])
        #expect(form.fields[1].schema["description"] == "own")
        #expect(form.initialTexts["size"] == "1.50" && form.initialTexts["age"] == "")
    }

    @Test func argumentsFromForm() throws {
        let form = SchemaForm(try json(schema))
        var texts = ["title": "Hi", "kind": "\"b\"", "flag": "false"]
        #expect(form.arguments(texts)?.compact == #"{"title":"Hi","kind":"b","flag":false}"#)
        texts.merge(["age": "20", "size": "2.50", "level": "2", "nested": #"{"x": "y"}"#, "any": "[1]"]) { $1 }
        let complete = try #require(form.arguments(texts))
        #expect(complete.compact == #"{"title":"Hi","kind":"b","age":20,"size":2.50,"flag":false,"level":2,"nested":{"x":"y"},"any":[1]}"#)
        #expect(form.texts(for: complete).flatMap(form.arguments) == complete)
        for (name, wrong) in [("title", ""), ("title", "H"), ("age", "17"), ("age", "20.5"), ("age", "x"), ("nested", "[]"), ("any", "x"), ("kind", "")] {
            #expect(form.arguments(texts.merging([name: wrong]) { $1 }) == nil, "\(name) = \(wrong)")
        }
    }

    @Test func draftSwitchesBetweenFormAndJSON() throws {
        var draft = ToolDraft(schema: try json(schema))
        #expect(draft.arguments == nil)
        draft.texts["title"] = "Hi"
        draft.useJSON(true)
        #expect(try json(draft.json).compact == #"{"title":"Hi","size":1.50}"#)
        draft.json = #"{"title": 5, "unknown": true}"#
        #expect(draft.arguments?.compact == #"{"title":5,"unknown":true}"#)
        #expect(!draft.fitsForm)
        draft.useJSON(false)
        #expect(draft.usesJSON)
        draft.json = #"{"flag": true, "title": "Yo", "kind": "a"}"#
        draft.useJSON(false)
        #expect(draft.arguments?.compact == #"{"title":"Yo","kind":"a","flag":true}"#)
    }

    @Test(arguments: ["null", "{}", "true", #"{"properties": []}"#, ##"{"properties": {"a": {"$ref": "#/properties/a"}, "b": {"$ref": "https://x.example/"}}}"##])
    func oddSchemasDoNotCrash(schema: String) throws {
        var draft = ToolDraft(schema: try json(schema))
        draft.useJSON(true)
        #expect(draft.arguments == [:])
    }

    // MARK: Headers

    /// Examples from the 2026-07-28 spec.
    @Test func headerValues() {
        #expect(Tool.headerValue("us-west1") == "us-west1")
        #expect(Tool.headerValue("Hello, 世界") == "=?base64?SGVsbG8sIOS4lueVjA==?=")
        #expect(Tool.headerValue(" padded ") == "=?base64?IHBhZGRlZCA=?=")
        #expect(Tool.headerValue("line1\nline2") == "=?base64?bGluZTEKbGluZTI=?=")
        #expect(Tool.headerValue("=?base64?literal?=") == "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=")
    }

    // MARK: Annotations

    /// Each annotation as `name=value: meaning`.
    private func annotations(_ text: String) throws -> [String] {
        let tool = try #require(Tool(["name": "t", "annotations": try json(text)], version: .v2026))
        return tool.annotationList.map { "\($0.name)=\($0.value?.compact ?? "-"): \($0.meaning ?? "-")\($0.isInvalid ? " (invalid)" : "")" }
    }

    @Test(arguments: ["null", "{}", "[]"])
    func missingAnnotationsShowTheDefaults(text: String) throws {
        #expect(try annotations(text) == [
            "readOnlyHint=-: Can change things",
            "destructiveHint=-: Can destroy or overwrite data",
            "idempotentHint=-: Repeating a call can have an extra effect",
            "openWorldHint=-: Works with the outside world, such as the web",
        ])
    }

    @Test func annotationsOfAReadOnlyTool() throws {
        #expect(try annotations(#"{"title": "T", "x": [1], "openWorldHint": false, "destructiveHint": true, "readOnlyHint": true}"#) == [
            "readOnlyHint=true: Only reads",
            "destructiveHint=true: Has no meaning for a tool that only reads",
            "idempotentHint=-: Has no meaning for a tool that only reads",
            "openWorldHint=false: Works in a closed domain",
            "title=\"T\": Name to show to people",
            "x=[1]: -",
        ])
    }

    @Test func invalidAnnotations() throws {
        let list = try annotations(#"{"readOnlyHint": "true", "idempotentHint": null, "title": 5}"#)
        #expect(list.filter { $0.hasSuffix("(invalid)") } == [
            "readOnlyHint=\"true\": Should be true or false (invalid)",
            "idempotentHint=null: Should be true or false (invalid)",
            "title=5: Should be a string (invalid)",
        ])
    }

    private func tool(_ properties: String, _ version: ProtocolVersion = .v2026) throws -> Tool {
        try #require(Tool(try json(#"{"name": "t", "inputSchema": {"type": "object", "properties": \#(properties)}}"#), version: version))
    }

    @Test func headersFromArguments() throws {
        let tool = try tool(#"""
            {"a": {"type": "string", "x-mcp-header": "A"}, "n": {"type": ["integer", "null"], "x-mcp-header": "N"},
             "o": {"type": "object", "properties": {"b": {"type": "boolean", "x-mcp-header": "B"}}}, "x-mcp-header": {"type": "number"},
             "d": {"type": "object", "default": {"x-mcp-header": 1}}}
            """#)
        #expect(tool.problem == nil)
        func headers(_ text: String) throws -> [String] { tool.headers(for: try json(text)).map { "\($0.name)=\($0.value)" } }
        #expect(try headers(#"{"a": "x", "n": 42.0, "o": {"b": false}}"#) == ["Mcp-Param-A=x", "Mcp-Param-N=42", "Mcp-Param-B=false"])
        #expect(try headers(#"{"n": null, "o": {}}"#) == [])
    }

    @Test(arguments: [
        #"{"a": {"type": "number", "x-mcp-header": "A"}}"#,
        #"{"a": {"type": "string", "x-mcp-header": ""}}"#,
        #"{"a": {"type": "string", "x-mcp-header": "A B"}}"#,
        #"{"a": {"type": "string", "x-mcp-header": "A\r\nB"}}"#,
        #"{"a": {"type": "string", "x-mcp-header": 5}}"#,
        #"{"a": {"type": "string", "x-mcp-header": "X"}, "b": {"type": "string", "x-mcp-header": "x"}}"#,
        #"{"a": {"type": "array", "items": {"type": "string", "x-mcp-header": "A"}}}"#,
        #"{"a": {"anyOf": [{"type": "string", "x-mcp-header": "A"}]}}"#,
        #"{"a": {"type": "array", "items": {"properties": {"b": {"type": "string", "x-mcp-header": "A"}}}}}"#,
    ])
    func invalidHeaderDeclarations(properties: String) throws {
        #expect(try tool(properties).problem != nil)
        #expect(try tool(properties, .v2025).problem == nil)
    }

    // MARK: Markdown

    @Test func markdownBlocks() {
        let blocks = MarkdownBlock.parse("""
            # Title
            one
            two [web](https://a.example) [bad](file:///etc/passwd)

            1. first
            2. second

            | A | B | C |
            | - | - | - |
            | 1 |   | 3 |

            ```
            code
            ```
            """)
        func text(_ block: MarkdownBlock) -> String { String(block.text.characters) }
        #expect(blocks.map(\.marker) == ["", "", "1.", "2.", "", ""])
        #expect(blocks[0].kind == .heading(1) && text(blocks[0]) == "Title")
        #expect(text(blocks[1]) == "one\ntwo web bad")
        #expect(blocks[1].text.runs.compactMap(\.link?.absoluteString) == ["https://a.example"])
        if case .table(let rows) = blocks[4].kind {
            #expect(rows.map { $0.map { String($0.characters) } } == [["A", "B", "C"], ["1", "", "3"]])
        } else {
            Issue.record("Expected a table, got \(blocks[4].kind)")
        }
        #expect(blocks[5].kind == .code)
    }

    @Test func curlKeepsEmptyHeaders() {
        let request = HTTPRequestSpec(method: "GET", url: URL(string: "https://a.example/")!, headers: [Parameter("Mcp-Param-A", "")])
        #expect(CurlCommand.make(request, proxy: .direct).contains("-H 'Mcp-Param-A;'"))
    }
}
