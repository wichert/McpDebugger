import Foundation

/// JSON that keeps the order of keys and the exact text of numbers, so that forms follow the
/// server's order and the app shows what was really sent. JSONSerialization loses both.
indirect enum JSONValue: Equatable, Sendable {
    struct Member: Equatable, Sendable {
        var name: String
        var value: JSONValue
    }

    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([JSONValue])
    case object([Member])

    /// Nil if the text is not valid JSON.
    init?(parsing text: String) {
        var parser = Parser(text)
        guard let value = parser.document() else { return nil }
        self = value
    }

    // MARK: Access

    /// With duplicate keys the last one counts, as in most JSON parsers.
    subscript(_ name: String) -> JSONValue? { members?.last { $0.name == name }?.value }

    var members: [Member]? { if case .object(let members) = self { members } else { nil } }
    var array: [JSONValue]? { if case .array(let items) = self { items } else { nil } }
    var string: String? { if case .string(let text) = self { text } else { nil } }
    var bool: Bool? { if case .bool(let flag) = self { flag } else { nil } }
    var double: Double? { if case .number(let text) = self { Double(text) } else { nil } }
    var int: Int? {
        guard case .number(let text) = self else { return nil }
        return Int(text) ?? Double(text).flatMap(Int.init(exactly:))
    }

    /// Name of the type in JSON Schema terms.
    var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .number: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }

    /// Same content, ignoring the order of keys.
    func matches(_ other: JSONValue) -> Bool { sorted == other.sorted }

    private var sorted: JSONValue {
        switch self {
        case .array(let items): .array(items.map(\.sorted))
        case .object(let members):
            .object(members.map { Member(name: $0.name, value: $0.value.sorted) }.sorted { $0.name < $1.name })
        default: self
        }
    }

    // MARK: Paths

    /// How the app writes the place of a member, such as `owner.name` or `["first name"]`.
    static func path(_ parent: String, member name: String) -> String {
        let plain = name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" } && !name.isEmpty
        return parent + (plain ? (parent.isEmpty ? name : ".\(name)") : "[\(quote(name))]")
    }

    static func path(_ parent: String, item index: Int) -> String { "\(parent)[\(index)]" }

    // MARK: Writing

    enum Token { case key, string, number, literal, punctuation, remark }

    var compact: String {
        var text = ""
        _ = write(indent: nil) { text += $1; return true }
        return text
    }

    /// Indented and complete.
    var pretty: String {
        var text = ""
        _ = write(indent: 0) { text += $1; return true }
        return text
    }

    /// Indented, for showing on screen. Very long strings and texts are cut, with a remark saying so.
    var displayText: String { displayTokens().map(\.1).joined() }

    static let displayLimit = 50_000
    private static let stringLimit = 20_000

    /// - Parameter remarks: What to say about the values at these paths, at the end of the line where the value starts.
    func displayTokens(remarks: [String: [String]] = [:]) -> [(Token, String)] {
        var tokens: [(Token, String)] = []
        var size = 0
        var waiting: [String] = []
        func addRemarks() {
            guard !waiting.isEmpty else { return }
            let text = "  ← \(waiting.joined(separator: "; "))"
            tokens.append((.remark, text))
            size += text.utf8.count
            waiting = []
        }
        let visit: ((String) -> Void)? = remarks.isEmpty ? nil : { waiting += remarks[$0] ?? [] }
        let complete = write(indent: 0, visit: visit) { token, text in
            let count = text.utf8.count
            if token == .punctuation, !waiting.isEmpty, let end = text.firstIndex(of: "\n") {
                tokens.append((token, String(text[..<end])))
                addRemarks()
                tokens.append((token, String(text[end...])))
                size += count
                return size < Self.displayLimit
            }
            if token == .string, count > Self.stringLimit {
                tokens.append((token, "\(text.prefix(200))… (\(count.formatted()) bytes, shortened for display)\""))
                size += 250
            } else {
                tokens.append((token, text))
                size += count
            }
            return size < Self.displayLimit
        }
        addRemarks()
        if !complete { tokens.append((.punctuation, "\n… (shortened for display)")) }
        return tokens
    }

    /// Emits tokens until done, or until `emit` returns false. Calls `visit` with the path of each value before writing it.
    private func write(indent: Int?, path: String = "", visit: ((String) -> Void)? = nil, _ emit: (Token, String) -> Bool) -> Bool {
        visit?(path)
        func newline(_ level: Int) -> String { indent == nil ? "" : "\n" + String(repeating: "  ", count: level) }
        func list<T>(_ open: String, _ close: String, _ items: [T], _ item: (T, Int, Int?) -> Bool) -> Bool {
            if items.isEmpty { return emit(.punctuation, open + close) }
            let level = indent.map { $0 + 1 }
            for (index, element) in items.enumerated() {
                guard emit(.punctuation, (index == 0 ? open : ",") + newline(level ?? 0)), item(element, index, level) else { return false }
            }
            return emit(.punctuation, newline(indent ?? 0) + close)
        }
        return switch self {
        case .null: emit(.literal, "null")
        case .bool(let flag): emit(.literal, flag ? "true" : "false")
        case .number(let text): emit(.number, text)
        case .string(let text): emit(.string, Self.quote(text))
        case .array(let items):
            list("[", "]", items) { item, index, level in
                item.write(indent: level, path: visit == nil ? "" : Self.path(path, item: index), visit: visit, emit)
            }
        case .object(let members):
            list("{", "}", members) { member, _, level in
                emit(.key, Self.quote(member.name)) && emit(.punctuation, level == nil ? ":" : ": ")
                    && member.value.write(indent: level, path: visit == nil ? "" : Self.path(path, member: member.name), visit: visit, emit)
            }
        }
    }

    private static func quote(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .number("\(value)") }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(elements.map { Member(name: $0.0, value: $0.1) }) }
}

/// Strict RFC 8259 parser.
private struct Parser {
    private let bytes: [UInt8]
    private var position = 0
    private let maxDepth = 128

    init(_ text: String) {
        bytes = Array(text.utf8)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }
    }

    mutating func document() -> JSONValue? {
        guard let value = value(0) else { return nil }
        skipSpace()
        return position == bytes.count ? value : nil
    }

    private var current: UInt8? { position < bytes.count ? bytes[position] : nil }

    private mutating func skipSpace() {
        while let byte = current, byte == 0x20 || (byte >= 0x09 && byte <= 0x0D && byte != 0x0B && byte != 0x0C) { position += 1 }
    }

    private mutating func take(_ character: Unicode.Scalar) -> Bool {
        guard current == UInt8(ascii: character) else { return false }
        position += 1
        return true
    }

    private mutating func word(_ text: StaticString, _ value: JSONValue) -> JSONValue? {
        let end = position + text.utf8CodeUnitCount
        guard end <= bytes.count,
              bytes[position..<end].elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)) else { return nil }
        position = end
        return value
    }

    private mutating func value(_ depth: Int) -> JSONValue? {
        guard depth < maxDepth else { return nil }
        skipSpace()
        switch current {
        case UInt8(ascii: "{"): return object(depth)
        case UInt8(ascii: "["): return array(depth)
        case UInt8(ascii: "\""): return string().map { .string($0) }
        case UInt8(ascii: "t"): return word("true", .bool(true))
        case UInt8(ascii: "f"): return word("false", .bool(false))
        case UInt8(ascii: "n"): return word("null", .null)
        default: return number()
        }
    }

    private mutating func object(_ depth: Int) -> JSONValue? {
        position += 1
        var members: [JSONValue.Member] = []
        skipSpace()
        if take("}") { return .object([]) }
        while true {
            skipSpace()
            guard let name = string() else { return nil }
            skipSpace()
            guard take(":"), let value = value(depth + 1) else { return nil }
            members.append(.init(name: name, value: value))
            skipSpace()
            if take("}") { return .object(members) }
            guard take(",") else { return nil }
        }
    }

    private mutating func array(_ depth: Int) -> JSONValue? {
        position += 1
        var items: [JSONValue] = []
        skipSpace()
        if take("]") { return .array([]) }
        while true {
            guard let value = value(depth + 1) else { return nil }
            items.append(value)
            skipSpace()
            if take("]") { return .array(items) }
            guard take(",") else { return nil }
        }
    }

    private mutating func digits() -> Bool {
        let start = position
        while let byte = current, (0x30...0x39).contains(byte) { position += 1 }
        return position > start
    }

    private mutating func number() -> JSONValue? {
        let start = position
        _ = take("-")
        if !take("0"), !digits() { return nil }
        if take("."), !digits() { return nil }
        if take("e") || take("E") {
            if !take("+") { _ = take("-") }
            if !digits() { return nil }
        }
        return .number(String(decoding: bytes[start..<position], as: UTF8.self))
    }

    private mutating func string() -> String? {
        guard take("\"") else { return nil }
        var result: [UInt8] = []
        while true {
            let start = position
            while let byte = current, byte >= 0x20, byte != UInt8(ascii: "\""), byte != UInt8(ascii: "\\") { position += 1 }
            result.append(contentsOf: bytes[start..<position])
            if take("\"") { return String(decoding: result, as: UTF8.self) }
            guard take("\\"), let escape = current else { return nil }
            position += 1
            switch escape {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): result.append(escape)
            case UInt8(ascii: "b"): result.append(0x08)
            case UInt8(ascii: "f"): result.append(0x0C)
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "r"): result.append(0x0D)
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "u"):
                guard let scalar = unicodeEscape() else { return nil }
                result.append(contentsOf: String(Character(scalar)).utf8)
            default: return nil
            }
        }
    }

    private mutating func hex() -> UInt32? {
        guard position + 4 <= bytes.count else { return nil }
        var value: UInt32 = 0
        for byte in bytes[position..<position + 4] {
            guard let digit = Character(Unicode.Scalar(byte)).hexDigitValue else { return nil }
            value = value << 4 | UInt32(digit)
        }
        position += 4
        return value
    }

    /// Half a surrogate pair has no meaning by itself and becomes U+FFFD.
    private mutating func unicodeEscape() -> Unicode.Scalar? {
        guard let first = hex() else { return nil }
        guard (0xD800..<0xDC00).contains(first) else { return Unicode.Scalar(first) ?? "\u{FFFD}" }
        let resume = position
        if take("\\"), take("u"), let second = hex(), (0xDC00..<0xE000).contains(second) {
            return Unicode.Scalar(0x10000 + (first - 0xD800) << 10 + (second - 0xDC00))
        }
        position = resume
        return "\u{FFFD}"
    }
}
