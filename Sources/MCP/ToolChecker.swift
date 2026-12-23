import Foundation

/// Checks whether tool definitions follow the spec, and whether they help a model to pick and call the right tool.
///
/// These are the checks from https://modelcontextprotocol.info/docs/tutorials/writing-effective-tools/. A failure
/// breaks a rule of the spec. A warning is a rule of thumb, with limits and word lists that have no official source.
enum ToolChecker {
    private static let shortDescription = 8
    private static let duplicateOverlap = 0.5

    private static let nameCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.".unicodeScalars)
    private static let stopWords = words("""
        a an the of to in on for and or is are be it this that with by from as at when you your use used using into any \
        all not no if then than can will which what who whom i me my we our
        """)
    private static let genericWords = words("""
        get fetch query run do execute data info information tool process handle search find list update delete create \
        read write call action item thing stuff object result record manage
        """)
    private static let writeVerbs = words("""
        create update delete remove drop send write set add post put patch cancel close publish deploy insert upload \
        reset clear edit rename move run execute
        """)
    private static let readVerbs = words("get list search find read fetch query lookup show view describe check")

    private static func words(_ text: String) -> Set<String> { Set(text.split(separator: " ").map(String.init)) }

    /// The failures and warnings of each tool, failures first. Tools without any are left out.
    /// - Parameter repeatedNames: Names that the server listed more than once.
    static func check(_ tools: [Tool], repeatedNames: Set<String> = []) -> [Tool.ID: [Check]] {
        var found: [Tool.ID: [Check]] = [:]
        func fail(_ tool: Tool, _ text: String) { found[tool.id, default: []].append(Check(level: .failure, text: text)) }
        func warn(_ tool: Tool, _ text: String) { found[tool.id, default: []].append(Check(level: .warning, text: text)) }

        let sameName = Dictionary(grouping: tools) { tokens($0.name).joined() }
        let styles = Dictionary(grouping: tools.compactMap { style($0.name) }) { $0 }.mapValues(\.count)
        let overlaps = overlaps(tools)

        for tool in tools {
            if let problem = tool.problem { fail(tool, "\(problem) The MCP spec does not allow clients to use such a tool.") }
            if tool.name.unicodeScalars.count > 128 { fail(tool, "The name is longer than 128 characters.") }
            if !tool.name.unicodeScalars.allSatisfy(nameCharacters.contains) {
                fail(tool, "The name may only contain the letters A to Z, digits, \"_\", \"-\" and \".\".")
            }
            if repeatedNames.contains(tool.name) {
                fail(tool, "The server lists more than one tool with this name. Only the first one is shown.")
            }
            if tool.inputSchema.members == nil {
                fail(tool, tool.inputSchema == .null ? "inputSchema is missing." : "inputSchema must be an object, not \(tool.inputSchema.typeName).")
            } else if tool.inputSchema["type"]?.string != "object" {
                fail(tool, "inputSchema must have type \"object\".")
            }
            tool.annotationProblems.forEach { fail(tool, $0) }

            let parts = tokens(tool.name)
            let similar = parts.isEmpty ? [] : (sameName[parts.joined()] ?? []).map(\.name).filter { $0 != tool.name }
            if !similar.isEmpty { warn(tool, "The name is almost the same as \(list(similar)).") }
            if let own = style(tool.name), let other = styles.filter({ $0.key != own }).max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
               other.value >= styles[own] ?? 0 {
                warn(tool, "The name is in \(own), but other tools use \(other.key).")
            }
            if !parts.isEmpty, genericWords.isSuperset(of: parts) {
                warn(tool, "The name does not say what the tool works on. Add the object, as in \"tickets_search\".")
            }

            let length = wordCount(tool.description ?? "")
            if length == 0 {
                warn(tool, "There is no description. Say what the tool does and when to use it.")
            } else if length < shortDescription {
                warn(tool, "The description has only \(length) word\(length == 1 ? "" : "s"). Say what the tool does and when to use it.")
            }
            if let others = overlaps[tool.id] {
                warn(tool, "The description shares most of its words with \(list(others)). Say when to use which tool.")
            }

            if tool.inputSchema.members != nil { parameterProblems(tool.inputSchema).forEach { warn(tool, $0) } }
            if let problem = hintProblem(tool, parts) { warn(tool, problem) }
        }
        return found
    }

    private static func parameterProblems(_ schema: JSONValue) -> [String] {
        let fields = SchemaForm(schema).fields
        let root = SchemaForm.resolve(schema, root: schema)
        guard !fields.isEmpty else {
            return root["additionalProperties"] == false ? [] : ["The tool has no arguments. Set additionalProperties to false in inputSchema to say so."]
        }
        var problems: [String] = []
        let unexplained = fields.filter { field in
            if case .choice = field.kind { return false }
            return field.schema["description"]?.string?.isEmpty ?? true
        }
        if !unexplained.isEmpty { problems.append("Arguments without a description or a list of values: \(list(unexplained.map(\.name))).") }
        if root["required"] == nil {
            problems.append("inputSchema does not say which arguments are required. Use an empty list if all are optional.")
        }
        let opaque = fields.filter { field in
            let types = field.schema["type"].map { $0.array ?? [$0] } ?? []
            return types.filter { $0 != "null" } == ["object"] && field.schema["properties"]?.members?.isEmpty ?? true
        }
        if !opaque.isEmpty { problems.append("Object arguments that do not list their properties: \(list(opaque.map(\.name))).") }
        return problems
    }

    /// The first verb in the name decides which hints are expected.
    private static func hintProblem(_ tool: Tool, _ nameParts: [String]) -> String? {
        guard let verb = nameParts.first(where: { writeVerbs.contains($0) || readVerbs.contains($0) }) else { return nil }
        guard tool.annotations?["readOnlyHint"] == nil else { return nil }
        if readVerbs.contains(verb) {
            return "\"\(verb)\" suggests that the tool only reads, but readOnlyHint is not set. Clients then assume that it can change things."
        }
        guard tool.annotations?["destructiveHint"] == nil else { return nil }
        return "\"\(verb)\" suggests that the tool changes something, but destructiveHint and readOnlyHint are not set. Clients then assume that it can destroy data."
    }

    /// For each tool the others with a description that has at least half of its words in common.
    private static func overlaps(_ tools: [Tool]) -> [Tool.ID: [String]] {
        // Numbers instead of words, because comparing all pairs of long descriptions is slow otherwise.
        var numbers: [String: Int] = [:]
        let contents = tools.map { tool in
            Set(tokens(tool.description ?? "").filter { !stopWords.contains($0) }.map { word in
                numbers[word] ?? { numbers[word] = numbers.count; return numbers.count - 1 }()
            })
        }
        var found: [Tool.ID: [String]] = [:]
        for (index, first) in contents.enumerated() where !first.isEmpty {
            for other in contents.indices.dropFirst(index + 1) {
                let second = contents[other]
                let (small, large) = first.count < second.count ? (first, second) : (second, first)
                // Too different in size to share enough words.
                guard Double(small.count) >= duplicateOverlap * Double(large.count) else { continue }
                let shared = small.count { large.contains($0) }
                guard Double(shared) >= duplicateOverlap * Double(small.count + large.count - shared) else { continue }
                found[tools[index].id, default: []].append(tools[other].name)
                found[tools[other].id, default: []].append(tools[index].name)
            }
        }
        return found
    }

    // MARK: Words

    /// Lowercase words, split at separators, digits and camelCase. A plural "s" is dropped.
    static func tokens(_ text: String) -> [String] {
        text.matches(of: /[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+/).map { match in
            let word = match.output.lowercased()
            let isPlural = word.count > 3 && word.hasSuffix("s") && !word.hasSuffix("ss") && !stopWords.contains(word)
            return isPlural ? String(word.dropLast()) : word
        }
    }

    private static func wordCount(_ text: String) -> Int {
        // `tokens` only knows A to Z. This also finds words in languages that do not put spaces between them.
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return max(count, tokens(text).count)
    }

    private static func style(_ name: String) -> String? {
        if name.contains("_") { return "snake_case" }
        if name.contains("-") { return "kebab-case" }
        if name.contains(".") { return "dotted.case" }
        return name.contains(/[a-z][A-Z]/) ? "camelCase" : nil
    }

    private static func list(_ names: [String]) -> String {
        let shown = names.prefix(5).joined(separator: ", ")
        return names.count > 5 ? "\(shown) and \(names.count - 5) more" : shown
    }
}
