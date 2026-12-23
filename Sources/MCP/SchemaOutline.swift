import Foundation

/// A JSON Schema as a list of fields, for reading. Rules that do not fit are named, not hidden.
struct SchemaOutline: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case property
            /// Stands for something without a name of its own, such as one of several options.
            case placeholder
        }

        var name: String
        var kind = Kind.property
        var depth = 0
        var required = false
        var type = "any"
        var description: String?
        /// Rules such as limits and allowed values.
        var details: [String] = []
    }

    /// The schema as a whole. Its name is empty.
    let root: Row
    let rows: [Row]
    /// Whether rows were left out because the schema is too large.
    let isShortened: Bool

    init(_ schema: JSONValue) {
        var builder = Builder(root: schema)
        let field = builder.field(.init(name: ""), schema, refs: [], level: 0)
        root = Self.finish(field.row, depth: 0)
        rows = field.children.flatMap { Self.flatten($0, depth: 0) }
        isShortened = builder.isShortened
    }

    private static func flatten(_ field: Field, depth: Int) -> [Row] {
        [finish(field.row, depth: depth)] + field.children.flatMap { flatten($0, depth: depth + 1) }
    }

    private static func finish(_ row: Row, depth: Int) -> Row {
        var row = row
        row.depth = depth
        row.details = row.details.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return row
    }
}

private struct Field {
    var row: SchemaOutline.Row
    var children: [Field] = []
    /// Whether the type lists several types.
    var hasSeveralTypes = false
}

private struct Builder {
    /// A schema with references and simple combinations worked out.
    private struct Expanded {
        var schema: JSONValue
        var nullable = false
        /// References on the way here, to recognise recursion.
        var refs: Set<String>
        var notes: [String] = []
    }

    private static let maxLevel = 24
    private static let unions = ["anyOf", "oneOf"]
    private static let annotations: Set = ["title", "description", "default", "examples", "$comment", "deprecated"]
    /// Rules that are only shown by name.
    private static let otherRules = [
        "not", "if", "then", "else", "contains", "minContains", "maxContains", "propertyNames", "dependencies", "dependentRequired",
        "dependentSchemas", "unevaluatedItems", "$dynamicRef", "$recursiveRef",
    ]

    let root: JSONValue
    private(set) var isShortened = false
    /// Small schemas can refer to themselves in ways that would take forever to write out.
    private var budget = 1000

    init(root: JSONValue) { self.root = root }

    private mutating func spend() -> Bool {
        budget -= 1
        if budget < 0 { isShortened = true }
        return budget >= 0
    }

    // MARK: Fields

    mutating func field(_ start: SchemaOutline.Row, _ schema: JSONValue, refs: Set<String>, level: Int) -> Field {
        var field = Field(row: start)
        if schema.bool == false { field.row.type = "not allowed" }
        guard schema.members != nil else { return field }
        guard level < Self.maxLevel, spend() else {
            isShortened = true
            return field
        }
        let expanded = expand(schema, refs)
        let schema = expanded.schema
        let types = Self.types(schema)
        var labels = types.filter { $0 != "null" && $0 != "array" }
        if let format = schema["format"]?.string, let index = labels.firstIndex(of: "string") { labels[index] = "string (\(format))" }
        field.row.description = schema["description"]?.string
        field.row.details = expanded.notes + Self.details(schema)

        field.children = properties(schema, refs: expanded.refs, level: level)
        if types.contains("array") { labels.append(addItems(schema, to: &field, refs: expanded.refs, level: level)) }
        for key in Self.unions {
            if let options = schema[key]?.array {
                labels += addOptions(options, key, to: &field, typed: !labels.isEmpty, refs: expanded.refs, level: level)
            }
        }

        labels = Self.unique(labels)
        if labels.isEmpty, !types.contains("null") { labels = ["any"] }
        if expanded.nullable || types.contains("null"), labels != ["any"] { labels.append("null") }
        field.hasSeveralTypes = labels.count > 1
        field.row.type = labels.joined(separator: " or ")
        return field
    }

    private mutating func properties(_ schema: JSONValue, refs: Set<String>, level: Int) -> [Field] {
        let required = Self.unique((schema["required"]?.array ?? []).compactMap(\.string))
        var fields: [Field] = []
        var seen: Set<String> = []
        for member in schema["properties"]?.members ?? [] where seen.insert(member.name).inserted {
            guard budget > 0 else { isShortened = true; break }
            fields.append(field(.init(name: member.name, required: required.contains(member.name)),
                                schema["properties"]?[member.name] ?? member.value, refs: refs, level: level + 1))
        }
        // The server promises these without saying what they are.
        for name in required where !seen.contains(name) { fields.append(Field(row: .init(name: name, required: true))) }
        for member in schema["patternProperties"]?.members ?? [] {
            fields.append(field(.init(name: "names matching \(member.name)", kind: .placeholder), member.value, refs: refs, level: level + 1))
        }
        for key in ["additionalProperties", "unevaluatedProperties"] {
            if let other = schema[key], other.members?.isEmpty == false {
                fields.append(field(.init(name: "any other name", kind: .placeholder), other, refs: refs, level: level + 1))
            }
        }
        return fields
    }

    /// Adds what is known about the items and returns the type of the array.
    private mutating func addItems(_ schema: JSONValue, to field: inout Field, refs: Set<String>, level: Int) -> String {
        // Before 2020-12 a list of schemas in "items" had the meaning of "prefixItems".
        let positions = schema["prefixItems"]?.array ?? schema["items"]?.array ?? []
        for (index, item) in positions.enumerated() {
            field.children.append(self.field(.init(name: "item \(index + 1)", kind: .placeholder), item, refs: refs, level: level + 1))
        }
        let items = schema["items"]?.array == nil ? schema["items"] : schema["additionalItems"]
        guard let items, items.members?.isEmpty == false else { return "array" }
        if !positions.isEmpty {
            field.children.append(self.field(.init(name: "other items", kind: .placeholder), items, refs: refs, level: level + 1))
            return "array"
        }
        let item = self.field(.init(name: ""), items, refs: refs, level: level + 1)
        field.children += item.children
        field.row.details += ([item.row.description].compactMap(\.self) + item.row.details).map { "each item: \($0)" }
        return item.hasSeveralTypes ? "array of (\(item.row.type))" : "array of \(item.row.type)"
    }

    /// Adds the options of anyOf or oneOf and returns their types.
    private mutating func addOptions(_ options: [JSONValue], _ key: String, to field: inout Field, typed: Bool,
                                     refs: Set<String>, level: Int) -> [String] {
        let constants = options.compactMap { option in
            option["const"].map { value in (option["title"]?.string).map { "\(Self.text(value)) (\($0))" } ?? Self.text(value) }
        }
        if !constants.isEmpty, constants.count == options.count {
            field.row.details.append("one of \(Self.list(constants))")
            return typed ? [] : options.flatMap(Self.types)
        }
        var choices: [Field] = []
        for (index, option) in options.enumerated() {
            guard budget > 0 else { isShortened = true; break }
            let name = option["title"]?.string ?? option["$ref"]?.string.flatMap(Self.name) ?? "option \(index + 1)"
            choices.append(self.field(.init(name: name, kind: .placeholder), option, refs: refs, level: level + 1))
        }
        let types = typed ? [] : choices.map(\.row.type)
        if !typed, choices.allSatisfy({ $0.children.isEmpty && $0.row.details.isEmpty && $0.row.description == nil }) { return types }
        field.row.details.append(key == "oneOf" ? "exactly one of the options below" : "at least one of the options below")
        field.children += choices
        return types
    }

    // MARK: Combining schemas

    private mutating func expand(_ schema: JSONValue, _ refs: Set<String>) -> Expanded {
        guard let members = schema.members, spend() else { return Expanded(schema: schema, refs: refs) }
        func without(_ key: String) -> JSONValue { .object(members.filter { $0.name != key }) }

        if let reference = schema["$ref"]?.string {
            let own = without("$ref")
            let target = SchemaForm.lookup(reference, root)
            if refs.contains(reference) || reference == "#" {
                var result = expand(own, refs)
                if let type = target?["type"], result.schema["type"] == nil { result.schema = Self.adding("type", type, to: result.schema) }
                result.notes.append("same structure as \(Self.name(reference).map { "“\($0)”" } ?? "the whole output")")
                return result
            }
            guard let target else {
                var result = expand(own, refs)
                result.notes.append("refers to \(reference), which is not shown here")
                return result
            }
            return combine(expand(own, refs), expand(target, refs.union([reference])))
        }
        if let parts = schema["allOf"]?.array {
            var result = expand(without("allOf"), refs)
            for part in parts { result = combine(result, expand(part, refs)) }
            return result
        }
        for key in Self.unions {
            guard let options = schema[key]?.array else { continue }
            let real = options.filter { $0["type"]?.string != "null" }
            guard !real.isEmpty, real.count == 1 || real.count < options.count else { continue }
            var result = real.count == 1
                ? combine(expand(without(key), refs), expand(real[0], refs))
                : expand(Self.adding(key, .array(real), to: without(key)), refs)
            if real.count < options.count { result.nullable = true }
            return result
        }
        return Expanded(schema: schema, refs: refs)
    }

    /// Both schemas apply. The first one wins where they cannot be combined.
    private func combine(_ first: Expanded, _ second: Expanded) -> Expanded {
        var members = first.schema.members ?? []
        var result = first
        var conflict = false
        for member in second.schema.members ?? [] {
            guard let index = members.firstIndex(where: { $0.name == member.name }) else {
                members.append(member)
                continue
            }
            let own = members[index].value
            if member.name == "properties", var properties = own.members {
                for property in member.value.members ?? [] {
                    if let index = properties.firstIndex(where: { $0.name == property.name }) {
                        if properties[index].value != property.value { properties[index].value = ["allOf": [properties[index].value, property.value]] }
                    } else {
                        properties.append(property)
                    }
                }
                members[index].value = .object(properties)
            } else if member.name == "required", let names = own.array {
                members[index].value = .array(names + (member.value.array ?? []))
            } else if own != member.value, !Self.annotations.contains(member.name), !member.name.hasPrefix("$") {
                conflict = true
            }
        }
        result.schema = .object(members)
        result.refs.formUnion(second.refs)
        result.nullable = first.nullable || second.nullable
        result.notes = Self.unique(first.notes + second.notes + (conflict ? ["more rules in the JSON"] : []))
        return result
    }

    private static func adding(_ name: String, _ value: JSONValue, to schema: JSONValue) -> JSONValue {
        .object((schema.members ?? []) + [.init(name: name, value: value)])
    }

    // MARK: Texts

    private static func types(_ schema: JSONValue) -> [String] {
        if let type = schema["type"] { return unique((type.array ?? [type]).compactMap(\.string)) }
        if let values = schema["enum"]?.array ?? schema["const"].map({ [$0] }) {
            return unique(values.map { $0.int != nil ? "integer" : $0.typeName })
        }
        if ["properties", "required", "additionalProperties", "patternProperties"].contains(where: { schema[$0] != nil }) { return ["object"] }
        return schema["items"] != nil || schema["prefixItems"] != nil ? ["array"] : []
    }

    private static func details(_ schema: JSONValue) -> [String] {
        var details: [String] = []
        func add(_ key: String, _ text: (String) -> String) {
            if let value = schema[key], value.typeName == "number" { details.append(text(value.compact)) }
        }
        func count(_ number: String, _ unit: String) -> String { "\(number) \(unit)\(number == "1" ? "" : "s")" }
        func size(_ low: String, _ high: String, _ unit: String) {
            if let low = schema[low], low == schema[high] { return details.append("exactly \(count(low.compact, unit))") }
            add(low) { "at least \(count($0, unit))" }
            add(high) { "at most \(count($0, unit))" }
        }
        if schema["deprecated"]?.bool == true { details.append("deprecated") }
        if let value = schema["const"] { details.append("always \(text(value))") }
        if let values = schema["enum"]?.array { details.append("one of \(list(values.map(text)))") }
        add("minimum") { "at least \($0)" }
        add("exclusiveMinimum") { "more than \($0)" }
        add("maximum") { "at most \($0)" }
        add("exclusiveMaximum") { "less than \($0)" }
        add("multipleOf") { "a multiple of \($0)" }
        size("minLength", "maxLength", "character")
        if let pattern = schema["pattern"]?.string { details.append("matches \(pattern)") }
        size("minItems", "maxItems", "item")
        if schema["uniqueItems"]?.bool == true { details.append("no duplicates") }
        size("minProperties", "maxProperties", "field")
        if schema["additionalProperties"]?.bool == false || schema["unevaluatedProperties"]?.bool == false { details.append("no fields other than these") }
        if let value = schema["default"] { details.append("default: \(text(value))") }
        if let example = schema["examples"]?.array?.first { details.append("example: \(text(example))") }
        let others = otherRules.filter { schema[$0] != nil }
        if !others.isEmpty { details.append("more rules in the JSON: \(others.joined(separator: ", "))") }
        return details
    }

    private static func text(_ value: JSONValue) -> String {
        let text = value.compact
        return text.count > 200 ? "\(text.prefix(200))…" : text
    }

    private static func list(_ texts: [String]) -> String {
        let limit = 30
        return texts.prefix(limit).joined(separator: ", ") + (texts.count > limit ? " and \(texts.count - limit) more" : "")
    }

    /// The last part of a reference. Nil for the schema as a whole.
    private static func name(_ reference: String) -> String? {
        reference.split(separator: "/").last.map(String.init).flatMap { $0 == "#" ? nil : $0 }
    }

    private static func unique(_ texts: [String]) -> [String] {
        var seen: Set<String> = []
        return texts.filter { seen.insert($0).inserted }
    }
}
