import Foundation
import Testing
@testable import McpDebugger

struct SchemaOutlineTests {
    private func outline(_ text: String) throws -> SchemaOutline { SchemaOutline(try #require(JSONValue(parsing: text))) }

    /// One line for each row: indented name, * if required, and type.
    private func lines(_ outline: SchemaOutline) -> [String] {
        outline.rows.map { String(repeating: "  ", count: $0.depth) + $0.name + ($0.required ? "*" : "") + ": " + $0.type }
    }

    @Test func nestedObjectsAndArrays() throws {
        let result = try outline(#"""
            {"type": "object", "required": ["id", "extra"], "description": "All of it", "properties": {
              "id": {"type": "integer", "minimum": 1, "description": "Number"},
              "created": {"type": "string", "format": "date-time"},
              "owner": {"type": "object", "required": ["name"], "properties": {"name": {"type": "string"}}},
              "items": {"type": "array", "minItems": 1, "items": {"type": "object", "properties": {"sku": {"type": "string"}}}},
              "tags": {"type": "array", "items": {"enum": ["a", "b"]}},
              "grid": {"type": "array", "items": {"type": "array", "items": {"type": ["number", "null"]}}},
              "lists": {"type": "array", "items": {"type": ["array", "null"], "items": {"type": "string"}}}}}
            """#)
        #expect(result.root.type == "object" && result.root.description == "All of it" && !result.isShortened)
        #expect(lines(result) == [
            "id*: integer", "created: string (date-time)", "owner: object", "  name*: string", "items: array of object", "  sku: string",
            "tags: array of string", "grid: array of array of (number or null)",
            "lists: array of (array of string or null)", "extra*: any",
        ])
        #expect(result.rows[0].description == "Number" && result.rows[0].details == ["At least 1"])
        #expect(result.rows[4].details == ["At least 1 item"])
        #expect(result.rows[6].details == [#"Each item: one of "a", "b""#])
    }

    @Test func referencesAndNull() throws {
        let result = try outline(##"""
            {"type": "object", "$defs": {"P": {"type": "string", "enum": ["x"], "description": "General"}}, "properties": {
              "a": {"$ref": "#/$defs/P", "description": "Own"},
              "b": {"anyOf": [{"$ref": "#/$defs/P"}, {"type": "null"}], "default": null},
              "c": {"$ref": "https://example.com/s.json"}}}
            """##)
        #expect(lines(result) == ["a: string", "b: string or null", "c: any"])
        #expect(result.rows.map(\.description) == ["Own", "General", nil])
        #expect(result.rows[1].details == [#"One of "x""#, "Default: null"])
        #expect(result.rows[2].details == ["Refers to https://example.com/s.json, which is not shown here"])
    }

    @Test func recursionStops() throws {
        let tree = try outline(##"""
            {"$ref": "#/$defs/Node", "$defs": {"Node": {"type": "object", "properties": {
              "children": {"type": "array", "items": {"$ref": "#/$defs/Node"}}}}}}
            """##)
        #expect(lines(tree) == ["children: array of object"])
        #expect(tree.rows[0].details == ["Each item: same structure as “Node”"])
        #expect(try outline(##"{"type": "object", "properties": {"next": {"$ref": "#"}}}"##).rows[0].details == ["Same structure as the whole output"])
        #expect(try outline(##"{"$ref": "#/$defs/a", "$defs": {"a": {"$ref": "#/$defs/a"}}}"##).rows.isEmpty)
    }

    @Test func options() throws {
        let result = try outline(#"""
            {"type": "object", "properties": {
              "id": {"anyOf": [{"type": "string"}, {"type": "integer"}, {"type": "null"}]},
              "level": {"oneOf": [{"const": 1, "title": "Low"}, {"const": 2}]},
              "shape": {"oneOf": [{"title": "Circle", "type": "object", "properties": {"r": {"type": "number"}}}, {"type": "string", "maxLength": 3}]}}}
            """#)
        #expect(lines(result) == [
            "id: string or integer or null", "level: integer", "shape: object or string", "  Circle: object", "    r: number", "  option 2: string",
        ])
        #expect(result.rows[1].details == ["One of 1 (Low), 2"])
        #expect(result.rows[2].details == ["Exactly one of the options below"])
        #expect(result.rows[3].kind == .placeholder && result.rows[4].kind == .property)
    }

    @Test func allOfIsCombined() throws {
        let result = try outline(#"""
            {"allOf": [{"type": "object", "properties": {"a": {"type": "string"}}, "required": ["a"]},
                       {"properties": {"a": {"minLength": 2}, "b": {"type": "boolean"}}, "required": ["b"]}]}
            """#)
        #expect(result.root.type == "object" && lines(result) == ["a*: string", "b*: boolean"])
        #expect(result.rows[0].details == ["At least 2 characters"])
        #expect(try outline(#"{"allOf": [{"minimum": 1}, {"minimum": 2}]}"#).root.details == ["More rules in the JSON", "At least 1"])
    }

    @Test func mapsAndTuples() throws {
        let result = try outline(#"""
            {"type": "object", "additionalProperties": {"type": "integer"}, "patternProperties": {"^x-": true}, "properties": {
              "pair": {"type": "array", "prefixItems": [{"type": "string"}, {"type": "number"}], "items": false},
              "closed": {"type": "object", "additionalProperties": false, "not": {"required": ["z"]}}}}
            """#)
        #expect(lines(result) == [
            "pair: array", "  item 1: string", "  item 2: number", "closed: object", "names matching ^x-: any", "any other name: integer",
        ])
        #expect(result.rows[3].details == ["No fields other than these", "More rules in the JSON: not"])
    }

    @Test func otherRoots() throws {
        #expect(try outline(#"{"type": "array", "items": {"type": "object", "properties": {"a": {}}}}"#).root.type == "array of object")
        #expect(try outline("{}").root.type == "any")
        #expect(try outline("true").root.type == "any")
        #expect(try outline("false").root.type == "not allowed")
        #expect(try outline(#"{"type": "null"}"#).root.type == "null")
    }

    /// Each definition uses the next one twice, so written out this would have 2^40 fields.
    @Test(arguments: ["properties", "allOf", "anyOf"]) func hugeSchemasAreShortened(keyword: String) throws {
        let definitions = (0..<40).map { index in
            let next = ##"{"$ref": "#/$defs/d\##(index + 1)"}"##
            return #""d\#(index)": {"\#(keyword)": \#(keyword == "properties" ? #"{"a": \#(next), "b": \#(next)}"# : "[\(next), \(next)]")}"#
        }
        let result = try outline(##"{"$ref": "#/$defs/d0", "$defs": {\##(definitions.joined(separator: ", ")), "d40": {"type": "string"}}}"##)
        #expect(result.isShortened && result.rows.count <= 500)
    }
}
