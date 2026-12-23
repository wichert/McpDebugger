import Foundation

/// Checks a value against a JSON Schema: 2020-12 (the MCP default), 2019-09, draft-07 and draft-06.
///
/// References to other documents are never fetched, as MCP requires. `format` is not checked,
/// because JSON Schema treats it as information only.
final class SchemaValidator {
    struct Problem: Hashable, Sendable {
        var path: String
        var text: String
        /// The path of the object, if this is about a property that it lacks.
        var absentFrom: String?

        /// The value to show the problem at.
        var location: String { absentFrom ?? path }
        /// What to say there.
        var remark: String {
            guard let absentFrom else { return text }
            return "\(path.dropFirst(absentFrom.count).trimmingPrefix(".")): \(text)"
        }
    }

    /// Why a value could not be checked at all.
    enum Failure: Error, Equatable {
        /// The schema itself is wrong.
        case invalidSchema(String)
        /// The schema may be fine, but is too much for this validator.
        case unsupported(String)
    }

    private enum Dialect { case draft7, draft2019, draft2020 }

    /// What one schema says about one value.
    private struct Verdict {
        var problems: [Problem] = []
        /// Properties and items that some keyword has looked at, for the unevaluated… keywords.
        var properties: Set<String> = []
        var items: Set<Int> = []

        mutating func merge(_ other: Verdict) {
            problems += other.problems
            properties.formUnion(other.properties)
            items.formUnion(other.items)
        }
    }

    /// The place that is being checked.
    private struct Place {
        var path = ""
        var base: String
        /// Schema resources on the way here, outermost first. Needed for $dynamicRef.
        var scope: [String] = []
        var depth = 0

        func member(_ name: String) -> Place {
            var copy = self
            copy.path = JSONValue.path(path, member: name)
            return copy
        }

        func item(_ index: Int) -> Place {
            var copy = self
            copy.path = JSONValue.path(path, item: index)
            return copy
        }
    }

    private static let maxDepth = 200
    private let dialect: Dialect
    private let deadline: ContinuousClock.Instant
    private var resources: [String: JSONValue] = [:]
    private var anchors: [String: JSONValue] = [:]
    private var dynamicAnchors: [String: JSONValue] = [:]
    private var expressions: [String: SchemaPattern] = [:]

    /// Returns what is wrong with the value. Empty if it matches.
    static func problems(with value: JSONValue, schema: JSONValue, budget: Duration = .seconds(5)) throws -> [Problem] {
        // Nested schemas need more stack than the threads for Swift tasks have.
        nonisolated(unsafe) var result: Result<[Problem], Error> = .success([])
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            result = Result {
                let validator = try SchemaValidator(schema, budget: budget)
                return try validator.check(value, schema, Place(base: "https://schema.invalid/")).problems
            }
            done.signal()
        }
        thread.stackSize = 16 << 20
        thread.qualityOfService = .userInteractive
        thread.start()
        done.wait()
        return try result.get()
    }

    private init(_ schema: JSONValue, budget: Duration) throws {
        deadline = .now + budget
        let name = schema["$schema"]?.string ?? ""
        if name.isEmpty || name.contains("/draft/2020-12/") {
            dialect = .draft2020
        } else if name.contains("/draft/2019-09/") {
            dialect = .draft2019
        } else if name.contains("/draft-07/") || name.contains("/draft-06/") {
            dialect = .draft7
        } else {
            throw Failure.unsupported("The schema dialect \(name) is not supported.")
        }
        resources["https://schema.invalid/"] = schema
        try index(schema, base: "https://schema.invalid/", depth: 0)
    }

    // MARK: References

    private static let single = ["additionalProperties", "unevaluatedProperties", "items", "additionalItems", "unevaluatedItems",
                                 "contains", "propertyNames", "not", "if", "then", "else"]
    private static let lists = ["allOf", "anyOf", "oneOf", "prefixItems", "items"]
    private static let maps = ["properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies"]

    /// Collects everything that a reference can point to by name.
    private func index(_ schema: JSONValue, base: String, depth: Int) throws {
        guard schema.members != nil else { return }
        try tick(depth)
        var base = base
        if let id = identifier(schema, base) {
            base = id
            if resources[id] == nil { resources[id] = schema }
        }
        if dialect == .draft7, schema["$ref"] == nil, let id = schema["$id"]?.string, id.hasPrefix("#") { anchors[base + id] = schema }
        if dialect != .draft7 {
            if let anchor = schema["$anchor"]?.string { anchors["\(base)#\(anchor)"] = schema }
            if let anchor = schema["$dynamicAnchor"]?.string {
                anchors["\(base)#\(anchor)"] = schema
                dynamicAnchors["\(base)#\(anchor)"] = schema
            }
        }
        for key in Self.single { if let child = schema[key] { try index(child, base: base, depth: depth + 1) } }
        for key in Self.lists { for child in schema[key]?.array ?? [] { try index(child, base: base, depth: depth + 1) } }
        for key in Self.maps { for child in schema[key]?.members ?? [] { try index(child.value, base: base, depth: depth + 1) } }
    }

    /// The base URI that this schema starts, if it starts one.
    private func identifier(_ schema: JSONValue, _ base: String) -> String? {
        guard let id = schema["$id"]?.string, !id.hasPrefix("#"), dialect != .draft7 || schema["$ref"] == nil else { return nil }
        return Self.resolve(id, base).document
    }

    private static func resolve(_ reference: String, _ base: String) -> (document: String, fragment: String) {
        let parts = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let fragment = parts.count > 1 ? parts[1].removingPercentEncoding ?? parts[1] : ""
        if parts[0].isEmpty { return (base, fragment) }
        return (URL(string: parts[0], relativeTo: URL(string: base))?.absoluteString ?? parts[0], fragment)
    }

    private func lookup(_ reference: String, _ base: String) throws -> (schema: JSONValue, base: String, fragment: String) {
        let (document, fragment) = Self.resolve(reference, base)
        guard let resource = resources[document] else {
            throw Failure.invalidSchema("It refers to another document, which clients must not fetch: \(reference)")
        }
        if fragment.isEmpty { return (resource, document, fragment) }
        guard fragment.hasPrefix("/") else {
            guard let target = anchors["\(document)#\(fragment)"] else { throw Failure.invalidSchema("It refers to something that does not exist: \(reference)") }
            return (target, document, fragment)
        }
        var (target, base, atStart) = (resource, document, true)
        for part in fragment.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            if !atStart, let id = identifier(target, base) { base = id }
            atStart = false
            let key = part.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            let next = target.array.flatMap { list in Int(key).flatMap { list.indices.contains($0) ? list[$0] : nil } } ?? target[key]
            guard let next else { throw Failure.invalidSchema("It refers to something that does not exist: \(reference)") }
            target = next
        }
        return (target, base, fragment)
    }

    // MARK: Checking

    /// The spec asks for limits, because a schema can be made to take forever.
    private func tick(_ depth: Int) throws {
        guard depth < Self.maxDepth else { throw Failure.unsupported("The schema is nested too deeply, or refers to itself without end.") }
        guard ContinuousClock.now < deadline else { throw Failure.unsupported("Checking took too long.") }
    }

    private func check(_ value: JSONValue, _ schema: JSONValue, _ outer: Place) throws -> Verdict {
        try tick(outer.depth)
        if let allowed = schema.bool { return Verdict(problems: allowed ? [] : [Problem(path: outer.path, text: "not allowed here")]) }
        guard let members = schema.members else { throw Failure.invalidSchema("A schema must be an object, true or false, not \(schema.compact.prefix(60)).") }
        let keywords = Dictionary(members.map { ($0.name, $0.value) }) { $1 }
        var place = outer
        place.depth += 1
        if let id = identifier(schema, place.base) { place.base = id }
        if place.scope.last != place.base { place.scope.append(place.base) }

        var verdict = Verdict()
        if let reference = keywords["$ref"]?.string {
            let target = try lookup(reference, place.base)
            var there = place
            there.base = target.base
            verdict.merge(try check(value, target.schema, there))
            // Draft-07 ignores everything next to a reference.
            if dialect == .draft7 { return verdict }
        }
        if dialect == .draft2020, let reference = keywords["$dynamicRef"]?.string {
            var (target, base, fragment) = try lookup(reference, place.base)
            if target["$dynamicAnchor"]?.string == fragment,
               let outermost = place.scope.first(where: { dynamicAnchors["\($0)#\(fragment)"] != nil }) {
                (target, base) = (dynamicAnchors["\(outermost)#\(fragment)"]!, outermost)
            }
            var there = place
            there.base = base
            verdict.merge(try check(value, target, there))
        }
        if keywords["$recursiveRef"] != nil, dialect == .draft2019 { throw Failure.unsupported("$recursiveRef is not supported.") }

        if let problem = try typeProblem(value, keywords) {
            verdict.problems.append(Problem(path: place.path, text: problem))
            return verdict
        }
        try checkValue(value, keywords, place, &verdict)
        try combine(value, keywords, place, &verdict)
        switch value {
        case .object(let members): try checkObject(value, members, keywords, place, &verdict)
        case .array(let items): try checkArray(items, keywords, place, &verdict)
        default: break
        }
        return verdict
    }

    private func typeProblem(_ value: JSONValue, _ keywords: [String: JSONValue]) throws -> String? {
        guard let type = keywords["type"] else { return nil }
        let names = (type.array ?? [type]).compactMap(\.string)
        let known = ["null", "boolean", "number", "integer", "string", "array", "object"]
        guard !names.isEmpty, names.count == type.array?.count ?? 1, names.allSatisfy(known.contains) else {
            throw Failure.invalidSchema("Unknown type \(type.compact).")
        }
        if names.contains(value.typeName) || (names.contains("integer") && SchemaNumber(value)?.isInteger == true) { return nil }
        let actual = value.typeName == "number" && names.contains("integer") ? value.compact : value.typeName
        return "expected \(names.joined(separator: " or ")), got \(actual)"
    }

    /// Keywords about a single value: enum, const, numbers and strings.
    private func checkValue(_ value: JSONValue, _ keywords: [String: JSONValue], _ place: Place, _ verdict: inout Verdict) throws {
        func fail(_ text: String) { verdict.problems.append(Problem(path: place.path, text: text)) }
        if let options = keywords["enum"] {
            guard let list = options.array else { throw Failure.invalidSchema("enum must be a list.") }
            let key = value.identity
            if !list.contains(where: { $0.identity == key }) { fail("must be one of \(options.compact.prefix(200)), got \(value.compact.prefix(60))") }
        }
        if let constant = keywords["const"], constant.identity != value.identity {
            fail("must be \(constant.compact.prefix(200)), got \(value.compact.prefix(60))")
        }
        if let number = SchemaNumber(value) {
            func limit(_ key: String, _ text: String, _ allowed: (ComparisonResult) -> Bool) throws {
                guard let bound = keywords[key] else { return }
                guard let other = SchemaNumber(bound) else { throw Failure.invalidSchema("\(key) must be a number.") }
                if !allowed(number.compare(other)) { fail("must be \(text) \(bound.compact), got \(value.compact)") }
            }
            try limit("minimum", "at least") { $0 != .orderedAscending }
            try limit("maximum", "at most") { $0 != .orderedDescending }
            try limit("exclusiveMinimum", "more than") { $0 == .orderedDescending }
            try limit("exclusiveMaximum", "less than") { $0 == .orderedAscending }
            if let step = keywords["multipleOf"], let divisor = SchemaNumber(step), !number.isMultiple(of: divisor) {
                fail("must be a multiple of \(step.compact), got \(value.compact)")
            }
        }
        if let text = value.string {
            try checkCount(text.unicodeScalars.count, "characters", "minLength", "maxLength", keywords, place, &verdict)
            if let pattern = keywords["pattern"]?.string, try !matches(text, pattern) { fail("does not match the pattern \(pattern)") }
        }
    }

    private func checkCount(_ count: Int, _ unit: String, _ minimum: String, _ maximum: String, _ keywords: [String: JSONValue],
                            _ place: Place, _ verdict: inout Verdict) throws {
        for (key, word) in [(minimum, "at least"), (maximum, "at most")] {
            guard let bound = keywords[key] else { continue }
            guard let limit = bound.double else { throw Failure.invalidSchema("\(key) must be a number.") }
            if key == minimum ? Double(count) < limit : Double(count) > limit {
                verdict.problems.append(Problem(path: place.path, text: "must have \(word) \(bound.compact) \(unit), got \(count)"))
            }
        }
    }

    private func matches(_ text: String, _ pattern: String) throws -> Bool {
        if expressions[pattern] == nil {
            guard let expression = SchemaPattern(pattern) else { throw Failure.unsupported("The pattern \(pattern) cannot be read.") }
            expressions[pattern] = expression
        }
        guard let found = expressions[pattern]!.matches(text, until: deadline) else { throw Failure.unsupported("The pattern \(pattern) took too long.") }
        return found
    }

    /// allOf, anyOf, oneOf, not and if.
    private func combine(_ value: JSONValue, _ keywords: [String: JSONValue], _ place: Place, _ verdict: inout Verdict) throws {
        func fail(_ text: String) { verdict.problems.append(Problem(path: place.path, text: text)) }
        func results(_ key: String) throws -> [Verdict]? {
            guard let schemas = keywords[key] else { return nil }
            guard let list = schemas.array else { throw Failure.invalidSchema("\(key) must be a list.") }
            return try list.map { try check(value, $0, place) }
        }
        for result in try results("allOf") ?? [] { verdict.merge(result) }
        for key in ["anyOf", "oneOf"] {
            guard let all = try results(key) else { continue }
            let matching = all.filter(\.problems.isEmpty)
            matching.forEach { verdict.merge($0) }
            if matching.isEmpty {
                // If only one alternative comes close, its problems say more than a general remark.
                let close = all.filter { result in !result.problems.contains { $0.path == place.path && $0.text.hasPrefix("expected ") } }
                if close.count == 1 { verdict.merge(close[0]) } else { fail("matches none of the \(all.count) alternatives in \(key)") }
            } else if key == "oneOf", matching.count > 1 {
                fail("matches \(matching.count) alternatives in oneOf, but only one is allowed")
            }
        }
        if let schema = keywords["not"], try check(value, schema, place).problems.isEmpty { fail("matches a schema that is excluded with \"not\"") }
        if let condition = keywords["if"] {
            let result = try check(value, condition, place)
            if result.problems.isEmpty { verdict.merge(result) }
            if let branch = keywords[result.problems.isEmpty ? "then" : "else"] { verdict.merge(try check(value, branch, place)) }
        }
    }

    private func checkObject(_ value: JSONValue, _ members: [JSONValue.Member], _ keywords: [String: JSONValue], _ place: Place,
                             _ verdict: inout Verdict) throws {
        let object = Dictionary(members.map { ($0.name, $0.value) }) { $1 }
        func require(_ names: JSONValue, _ key: String, _ reason: String = "") throws {
            guard let list = names.array else { throw Failure.invalidSchema("\(key) must be a list of property names.") }
            for name in list.compactMap(\.string) where object[name] == nil {
                verdict.problems.append(Problem(path: place.member(name).path, text: "required\(reason), but missing", absentFrom: place.path))
            }
        }
        func map(_ key: String) throws -> [JSONValue.Member] {
            guard let schemas = keywords[key] else { return [] }
            guard let members = schemas.members else { throw Failure.invalidSchema("\(key) must be an object.") }
            return members
        }
        if let required = keywords["required"] { try require(required, "required") }
        try checkCount(object.count, "properties", "minProperties", "maxProperties", keywords, place, &verdict)

        var known: Set<String> = []
        for property in try map("properties") {
            guard let item = object[property.name] else { continue }
            known.insert(property.name)
            verdict.problems += try check(item, property.value, place.member(property.name)).problems
        }
        for pattern in try map("patternProperties") {
            for (name, item) in object where try matches(name, pattern.name) {
                known.insert(name)
                verdict.problems += try check(item, pattern.value, place.member(name)).problems
            }
        }
        /// Applies a schema to the properties that nothing else covered.
        func rest(_ key: String, except covered: Set<String>) throws -> Set<String> {
            guard let schema = keywords[key] else { return [] }
            let names = Set(object.keys).subtracting(covered)
            for name in names.sorted() {
                if schema.bool == false {
                    verdict.problems.append(Problem(path: place.member(name).path, text: "not in the schema, which allows no other properties"))
                } else {
                    verdict.problems += try check(object[name]!, schema, place.member(name)).problems
                }
            }
            return names
        }
        known.formUnion(try rest("additionalProperties", except: known))
        verdict.properties.formUnion(known)

        if let schema = keywords["propertyNames"] {
            for name in object.keys.sorted() {
                for problem in try check(.string(name), schema, place).problems {
                    verdict.problems.append(Problem(path: place.member(name).path, text: "property name not allowed: \(problem.text)"))
                }
            }
        }
        if dialect == .draft7 {
            for dependency in try map("dependencies") where object[dependency.name] != nil {
                if dependency.value.array != nil {
                    try require(dependency.value, "dependencies", " together with \(dependency.name)")
                } else {
                    verdict.merge(try check(value, dependency.value, place))
                }
            }
        } else {
            for dependency in try map("dependentRequired") where object[dependency.name] != nil {
                try require(dependency.value, "dependentRequired", " together with \(dependency.name)")
            }
            for dependency in try map("dependentSchemas") where object[dependency.name] != nil {
                verdict.merge(try check(value, dependency.value, place))
            }
            verdict.properties.formUnion(try rest("unevaluatedProperties", except: verdict.properties))
        }
    }

    private func checkArray(_ items: [JSONValue], _ keywords: [String: JSONValue], _ place: Place, _ verdict: inout Verdict) throws {
        try checkCount(items.count, "items", "minItems", "maxItems", keywords, place, &verdict)
        if keywords["uniqueItems"]?.bool == true, Set(items.map(\.identity)).count < items.count {
            verdict.problems.append(Problem(path: place.path, text: "has the same item more than once"))
        }

        // Older dialects write a fixed start of the list as a list in "items".
        var start = keywords["prefixItems"]
        var rest = keywords["items"]
        if dialect == .draft2020 {
            if rest?.array != nil { throw Failure.invalidSchema("items cannot be a list in 2020-12. Use prefixItems, or declare an older $schema.") }
        } else {
            start = rest?.array == nil ? nil : rest
            if start != nil { rest = keywords["additionalItems"] }
        }
        let schemas = start?.array ?? []
        for (index, (item, schema)) in zip(items, schemas).enumerated() {
            verdict.problems += try check(item, schema, place.item(index)).problems
            verdict.items.insert(index)
        }
        func others(_ schema: JSONValue?, _ indices: [Int]) throws {
            guard let schema else { return }
            for index in indices {
                verdict.problems += try check(items[index], schema, place.item(index)).problems
                verdict.items.insert(index)
            }
        }
        if items.count > schemas.count { try others(rest, Array(schemas.count..<items.count)) }

        if let schema = keywords["contains"] {
            let found = try items.indices.filter { try check(items[$0], schema, place.item($0)).problems.isEmpty }
            let minimum = dialect == .draft7 ? 1 : keywords["minContains"]?.double ?? 1
            let maximum = dialect == .draft7 ? nil : keywords["maxContains"]?.double
            if Double(found.count) < minimum {
                verdict.problems.append(Problem(path: place.path, text: "must contain at least \(Int(minimum)) matching item\(minimum == 1 ? "" : "s"), got \(found.count)"))
            }
            if let maximum, Double(found.count) > maximum {
                verdict.problems.append(Problem(path: place.path, text: "must contain at most \(Int(maximum)) matching items, got \(found.count)"))
            }
            if dialect == .draft2020 { verdict.items.formUnion(found) }
        }
        if dialect != .draft7 { try others(keywords["unevaluatedItems"], items.indices.filter { !verdict.items.contains($0) }) }
    }
}

/// A JSON number. Exact up to 38 digits, so 0.3 is a multiple of 0.1.
private struct SchemaNumber {
    private let decimal: Decimal?
    private let double: Double

    init?(_ value: JSONValue) {
        guard case .number(let text) = value, let double = Double(text) else { return nil }
        self.double = double
        let parsed = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        // Outside its range, Decimal gives up or quietly returns zero.
        decimal = parsed.flatMap { $0.isNaN || ($0.isZero && double != 0) ? nil : $0 }
    }

    /// The same for 1, 1.0 and 1e0.
    var normalized: String { decimal.map { $0.isZero ? "0" : "\($0)" } ?? "\(double)" }

    var isInteger: Bool { decimal.map { Self.round($0) == $0 } ?? (double.rounded() == double) }

    func compare(_ other: SchemaNumber) -> ComparisonResult {
        if let decimal, let second = other.decimal { return decimal < second ? .orderedAscending : decimal > second ? .orderedDescending : .orderedSame }
        return double < other.double ? .orderedAscending : double > other.double ? .orderedDescending : .orderedSame
    }

    func isMultiple(of divisor: SchemaNumber) -> Bool {
        if let decimal, let step = divisor.decimal, !step.isZero {
            let quotient = decimal / step
            if !quotient.isNaN { return Self.round(quotient) * step == decimal }
        }
        return double.truncatingRemainder(dividingBy: divisor.double) == 0
    }

    private static func round(_ value: Decimal) -> Decimal {
        var (input, result) = (value, Decimal())
        NSDecimalRound(&result, &input, 0, .plain)
        return result
    }
}

private extension JSONValue {
    /// Equal for values that JSON Schema considers equal. Bytes, because Swift treats
    /// different ways to write an accented letter as the same text.
    var identity: [UInt8] { Array(normalized.compact.utf8) }

    private var normalized: JSONValue {
        switch self {
        case .number: .number(SchemaNumber(self)?.normalized ?? compact)
        case .array(let items): .array(items.map(\.normalized))
        case .object(let members):
            .object(members.map { Member(name: $0.name, value: $0.value.normalized) }.sorted { $0.name < $1.name })
        default: self
        }
    }
}

/// A JavaScript regular expression, translated to the dialect that macOS understands.
private struct SchemaPattern {
    private let expression: NSRegularExpression

    init?(_ pattern: String) {
        guard let expression = try? NSRegularExpression(pattern: Self.translate(pattern)) else { return nil }
        self.expression = expression
    }

    /// Nil if time ran out: some patterns take practically forever on some texts.
    func matches(_ text: String, until deadline: ContinuousClock.Instant) -> Bool? {
        var result: Bool? = false
        expression.enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            if match != nil {
                result = true
                stop.pointee = true
            } else if ContinuousClock.now > deadline {
                result = nil
                stop.pointee = true
            }
        }
        return result
    }

    private static func translate(_ pattern: String) -> String {
        let classes: [Character: String] = ["d": "0-9", "w": "A-Za-z0-9_", "s": "\\t\\n\\u000B\\f\\r\\uFEFF\\p{Z}"]
        var result = ""
        var inSet = false
        var characters = Array(pattern)[...]
        while let character = characters.popFirst() {
            switch character {
            case "\\":
                guard let next = characters.popFirst() else { return pattern }
                if let set = classes[next] {
                    result += inSet ? set : "[\(set)]"
                } else if let lower = next.lowercased().first, next.isUppercase, let set = classes[lower] {
                    result += "[^\(set)]"
                } else if next == "v" {
                    result += "\\u000B"
                } else if next == "u", characters.first == "{" {
                    result += "\\x"
                } else {
                    result += "\\\(next)"
                }
            case "$" where !inSet: result += "\\z"
            case "[" where !inSet:
                inSet = true
                result += "["
                if characters.first == "^" { result.append(characters.removeFirst()) }
            case "]":
                inSet = false
                result += "]"
            // These have a special meaning inside a set on macOS, but not in JavaScript.
            case "[", "&": result += "\\\(character)"
            default: result.append(character)
            }
        }
        return result
    }
}
