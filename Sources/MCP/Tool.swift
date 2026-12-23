import Foundation

struct Tool: Identifiable, Equatable, Sendable {
    /// An argument that is also sent as an HTTP header (`x-mcp-header`, 2026-07-28 only).
    struct HeaderArgument: Equatable, Sendable {
        var name: String
        /// Property names from the root of the arguments to the value.
        var path: [String]
    }

    var id: String { name }
    let name: String
    let title: String?
    let description: String?
    let inputSchema: JSONValue
    let outputSchema: JSONValue?
    let annotations: JSONValue?
    let requiresTask: Bool
    let headerArguments: [HeaderArgument]
    /// Why the spec forbids offering this tool. Nil for a usable tool.
    let problem: String?

    /// Nil if the definition has no name, so that it cannot be called.
    init?(_ definition: JSONValue, version: ProtocolVersion) {
        guard let name = definition["name"]?.string, !name.isEmpty else { return nil }
        self.name = name
        title = definition["title"]?.string ?? definition["annotations"]?["title"]?.string
        description = definition["description"]?.string
        inputSchema = definition["inputSchema"] ?? .null
        outputSchema = definition["outputSchema"]
        annotations = definition["annotations"]
        requiresTask = version == .v2025 && definition["execution"]?["taskSupport"]?.string == "required"
        var scan = HeaderScan()
        if version == .v2026 { scan.visit(inputSchema, path: []) }
        headerArguments = scan.found
        problem = scan.problem
    }

    /// What the server claims about the tool. Clients must not rely on these.
    var hints: [String] {
        let names = [("readOnlyHint", "read-only"), ("destructiveHint", "destructive"),
                     ("idempotentHint", "idempotent"), ("openWorldHint", "open world")]
        return names.compactMap { key, label in annotations?[key]?.bool.map { $0 ? label : "not \(label)" } }
    }

    /// The `Mcp-Param-*` headers for these arguments. Absent and null values have no header.
    func headers(for arguments: JSONValue) -> [Parameter] {
        headerArguments.compactMap { argument in
            let value = argument.path.reduce(Optional(arguments)) { $0?[$1] }
            let text: String? = switch value {
            case .string(let text): text
            case .bool(let flag): flag ? "true" : "false"
            case .number(let text): value?.int.map(String.init) ?? text
            default: nil
            }
            return text.map { Parameter("Mcp-Param-\(argument.name)", Self.headerValue($0)) }
        }
    }

    /// Base64 for anything that is not safe as a plain header value, in the spec's notation.
    static func headerValue(_ text: String) -> String {
        let plain = text.utf8.allSatisfy { (0x20...0x7E).contains($0) } && !text.hasPrefix(" ") && !text.hasSuffix(" ")
        let looksEncoded = text.hasPrefix("=?base64?") && text.hasSuffix("?=")
        return plain && !looksEncoded ? text : "=?base64?\(Data(text.utf8).base64EncodedString())?="
    }
}

/// Finds `x-mcp-header` in a schema and checks the spec's rules for it.
private struct HeaderScan {
    private static let key = "x-mcp-header"
    /// These hold example data, not schemas.
    private static let data: Set = ["default", "const", "enum", "examples"]
    private static let tokenCharacters = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    var found: [Tool.HeaderArgument] = []
    var problem: String?

    /// `path` is nil once the schema was reached through anything but `properties`.
    mutating func visit(_ schema: JSONValue, path: [String]?) {
        for item in schema.array ?? [] { visit(item, path: nil) }
        for member in schema.members ?? [] {
            if member.name == Self.key {
                add(member.value, schema, path)
            } else if member.name == "properties" {
                for property in member.value.members ?? [] { visit(property.value, path: path.map { $0 + [property.name] }) }
            } else if !Self.data.contains(member.name) {
                visit(member.value, path: nil)
            }
        }
    }

    private mutating func add(_ value: JSONValue, _ schema: JSONValue, _ path: [String]?) {
        func reject(_ reason: String) { problem = problem ?? "Invalid \(Self.key) \(value.compact): \(reason)" }
        guard let name = value.string, !name.isEmpty, name.allSatisfy(Self.tokenCharacters.contains) else {
            return reject("not a valid HTTP header name.")
        }
        guard let path, !path.isEmpty else {
            return reject("only allowed on properties that are reached through nothing but \"properties\".")
        }
        let types = Self.types(schema).subtracting(["null"])
        guard !types.isEmpty, types.isSubset(of: ["string", "integer", "boolean"]) else {
            return reject("only allowed on string, integer and boolean arguments.")
        }
        guard !found.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
            return reject("used more than once.")
        }
        found.append(.init(name: name, path: path))
    }

    private static func types(_ schema: JSONValue) -> Set<String> {
        if let type = schema["type"] { return Set((type.array ?? [type]).compactMap(\.string)) }
        if let options = (schema["anyOf"] ?? schema["oneOf"])?.array { return options.reduce(into: []) { $0.formUnion(types($1)) } }
        let values = schema["enum"]?.array ?? schema["const"].map { [$0] } ?? []
        return Set(values.map { $0.typeName == "number" && $0.int != nil ? "integer" : $0.typeName })
    }
}
