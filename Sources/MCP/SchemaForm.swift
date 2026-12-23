import Foundation

struct FormField: Identifiable, Equatable, Sendable {
    struct Choice: Equatable, Sendable {
        var title: String
        var value: JSONValue
    }

    enum Kind: Equatable, Sendable {
        case text, integer, number, boolean, json
        case choice([Choice])
    }

    var id: String { name }
    let name: String
    let required: Bool
    let kind: Kind
    /// The field's schema, with references resolved.
    let schema: JSONValue

    /// Turns what was typed into a value. Nil means that the argument is left out.
    func value(_ text: String) -> Result<JSONValue?, InvalidInput> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .text ? text.isEmpty : trimmed.isEmpty {
            return required ? .failure("Required") : .success(nil)
        }
        switch kind {
        case .text:
            if let limit = schema["minLength"]?.int, text.unicodeScalars.count < limit { return .failure("At least \(limit) characters") }
            if let limit = schema["maxLength"]?.int, text.unicodeScalars.count > limit { return .failure("At most \(limit) characters") }
            return .success(.string(text))
        case .integer, .number:
            guard let value = JSONValue(parsing: trimmed), let number = value.double, kind == .number || value.int != nil else {
                return .failure(kind == .number ? "Enter a number" : "Enter a whole number")
            }
            if let limit = schema["minimum"]?.double, number < limit { return .failure("At least \(limit.formatted())") }
            if let limit = schema["maximum"]?.double, number > limit { return .failure("At most \(limit.formatted())") }
            return .success(value)
        case .boolean:
            guard let value = JSONValue(parsing: text), value.bool != nil else { return .failure("Choose a value") }
            return .success(value)
        case .choice(let choices):
            guard let value = JSONValue(parsing: text), choices.contains(where: { $0.value == value }) else { return .failure("Choose a value") }
            return .success(value)
        case .json:
            guard let value = JSONValue(parsing: text) else { return .failure("Not valid JSON") }
            if let type = schema["type"]?.string, type == "array" || type == "object", value.typeName != type {
                return .failure("Enter a JSON \(type)")
            }
            return .success(value)
        }
    }

    /// The reverse of `value`.
    func text(for value: JSONValue) -> String {
        switch kind {
        case .text: value.string ?? value.compact
        case .json: value.pretty
        default: value.compact
        }
    }

    var initialText: String {
        if case .choice(let choices) = kind, required, choices.count == 1 { return text(for: choices[0].value) }
        guard let value = schema["default"], value != .null else { return "" }
        return text(for: value)
    }
}

struct InvalidInput: Error, Equatable, ExpressibleByStringLiteral, ExpressibleByStringInterpolation {
    var text: String
    init(_ text: String) { self.text = text }
    init(stringLiteral text: String) { self.text = text }
}

/// The fields for a JSON Schema object, in the server's order.
struct SchemaForm: Equatable, Sendable {
    let fields: [FormField]

    init(_ schema: JSONValue) {
        let root = Self.resolve(schema, root: schema)
        let required = Set((root["required"]?.array ?? []).compactMap(\.string))
        var seen: Set<String> = []
        fields = (root["properties"]?.members ?? []).compactMap { property in
            guard seen.insert(property.name).inserted else { return nil }
            let schema = Self.resolve(property.value, root: schema)
            return FormField(name: property.name, required: required.contains(property.name), kind: Self.kind(schema), schema: schema)
        }
    }

    var initialTexts: [String: String] { Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.initialText) }) }

    /// Arguments from the fields. Nil while a field is not valid.
    func arguments(_ texts: [String: String]) -> JSONValue? {
        var members: [JSONValue.Member] = []
        for field in fields {
            guard case .success(let value) = field.value(texts[field.name] ?? "") else { return nil }
            if let value { members.append(.init(name: field.name, value: value)) }
        }
        return .object(members)
    }

    /// As much as the fields have so far, as a start for the JSON view.
    func partialArguments(_ texts: [String: String]) -> JSONValue {
        .object(fields.compactMap { field in
            let text = texts[field.name] ?? ""
            switch field.value(text) {
            case .success(let value): return value.map { .init(name: field.name, value: $0) }
            case .failure:
                guard !text.isEmpty else { return nil }
                let number = field.kind == .integer || field.kind == .number ? JSONValue(parsing: text) : nil
                return .init(name: field.name, value: number.flatMap { $0.double == nil ? nil : $0 } ?? .string(text))
            }
        })
    }

    /// Field texts for these arguments. Nil if the form cannot represent them exactly.
    func texts(for arguments: JSONValue) -> [String: String]? {
        guard let members = arguments.members else { return nil }
        var texts: [String: String] = [:]
        for member in members {
            guard let field = fields.first(where: { $0.name == member.name }) else { return nil }
            texts[member.name] = field.text(for: member.value)
        }
        return partialArguments(texts).matches(arguments) ? texts : nil
    }

    // MARK: Schemas

    /// Follows local references and unwraps "X or null", keeping the description and default
    /// that stand next to them.
    private static func resolve(_ schema: JSONValue, root: JSONValue, depth: Int = 0) -> JSONValue {
        guard depth < 16, let members = schema.members else { return schema }
        func merge(_ target: JSONValue, without key: String) -> JSONValue {
            let own = members.filter { $0.name != key }
            let names = Set(own.map(\.name))
            let inherited = (target.members ?? []).filter { !names.contains($0.name) }
            return resolve(.object(own + inherited), root: root, depth: depth + 1)
        }
        if let reference = schema["$ref"]?.string {
            return lookup(reference, root).map { merge($0, without: "$ref") } ?? schema
        }
        for key in ["anyOf", "oneOf", "allOf"] {
            guard let options = schema[key]?.array else { continue }
            let real = options.filter { $0["type"]?.string != "null" }
            if real.count == 1 { return merge(real[0], without: key) }
        }
        return schema
    }

    /// Finds what a reference within the same document points to.
    static func lookup(_ reference: String, _ root: JSONValue) -> JSONValue? {
        guard reference.hasPrefix("#") else { return nil }
        let path = reference.dropFirst().split(separator: "/").map {
            (String($0).removingPercentEncoding ?? String($0)).replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
        return path.reduce(Optional(root)) { $0?[$1] }
    }

    private static func kind(_ schema: JSONValue) -> FormField.Kind {
        if let values = schema["enum"]?.array {
            let names = schema["enumNames"]?.array
            let choices = values.enumerated().filter { $0.element != .null }.map { index, value in
                let name = names.flatMap { index < $0.count ? $0[index].string : nil }
                return FormField.Choice(title: name ?? value.string ?? value.compact, value: value)
            }
            return choices.isEmpty ? .json : .choice(choices)
        }
        if let value = schema["const"] { return .choice([.init(title: value.string ?? value.compact, value: value)]) }
        if let options = (schema["oneOf"] ?? schema["anyOf"])?.array {
            let choices = options.compactMap { option in
                option["const"].map { FormField.Choice(title: option["title"]?.string ?? $0.string ?? $0.compact, value: $0) }
            }
            if !choices.isEmpty, choices.count == options.count { return .choice(choices) }
        }
        let types = (schema["type"]?.array ?? schema["type"].map { [$0] } ?? []).compactMap(\.string).filter { $0 != "null" }
        guard types.count == 1 else { return .json }
        return switch types[0] {
        case "string": .text
        case "integer": .integer
        case "number": .number
        case "boolean": .boolean
        default: .json
        }
    }
}

/// What the user has entered for a tool so far.
struct ToolDraft: Equatable, Sendable {
    let form: SchemaForm
    var texts: [String: String]
    var json = "{}"
    private(set) var usesJSON = false

    init(schema: JSONValue) {
        form = SchemaForm(schema)
        texts = form.initialTexts
    }

    /// Nil while the input is not complete.
    var arguments: JSONValue? {
        guard usesJSON else { return form.arguments(texts) }
        return JSONValue(parsing: json).flatMap { $0.members == nil ? nil : $0 }
    }

    /// Whether the form can show what is in the JSON view.
    var fitsForm: Bool { !usesJSON || JSONValue(parsing: json).flatMap(form.texts) != nil }

    mutating func useJSON(_ flag: Bool) {
        guard flag != usesJSON else { return }
        if flag {
            json = form.partialArguments(texts).pretty
        } else {
            guard let converted = JSONValue(parsing: json).flatMap(form.texts) else { return }
            texts = converted
        }
        usesJSON = flag
    }
}
