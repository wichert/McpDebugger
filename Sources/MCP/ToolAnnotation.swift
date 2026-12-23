import Foundation

/// Something the server claims about a tool, or could have claimed. Clients must not rely on these.
struct ToolAnnotation: Equatable, Sendable {
    let name: String
    /// Nil if the server did not send it.
    let value: JSONValue?
    /// What this says about the tool. Nil for annotations that are not in the spec.
    let meaning: String?
    /// The value has another type than the spec asks for.
    var isInvalid = false
}

extension Tool {
    private struct Hint {
        var name: String
        /// What clients assume without this hint.
        var assumed: Bool
        var yes: String
        var no: String
        /// The spec gives this hint no meaning for a tool that only reads.
        var onlyForWriting = false
    }

    private static let hints = [
        Hint(name: "readOnlyHint", assumed: false, yes: "Only reads", no: "Can change things"),
        Hint(name: "destructiveHint", assumed: true, yes: "Can destroy or overwrite data", no: "Only adds things", onlyForWriting: true),
        Hint(name: "idempotentHint", assumed: false, yes: "Repeating a call has no extra effect",
             no: "Repeating a call can have an extra effect", onlyForWriting: true),
        Hint(name: "openWorldHint", assumed: true, yes: "Works with the outside world, such as the web", no: "Works in a closed domain"),
    ]

    /// Which annotations have another type than the spec asks for.
    var annotationProblems: [String] {
        if let annotations, annotations != .null, annotations.members == nil {
            return ["The annotations must be an object, not \(annotations.typeName)."]
        }
        return annotationList.filter(\.isInvalid).map { annotation in
            let expected = annotation.name == "title" ? "a string" : "true or false"
            return "The annotation \(annotation.name) must be \(expected), not \(annotation.value?.typeName ?? "null")."
        }
    }

    /// The hints from the spec, whether the server sent them or not, and then everything else it sent.
    var annotationList: [ToolAnnotation] {
        let readOnly = annotations?["readOnlyHint"]?.bool ?? false
        let hints = Self.hints.map { hint in
            let value = annotations?[hint.name]
            let invalid = value != nil && value?.bool == nil
            let meaning = readOnly && hint.onlyForWriting ? "Has no meaning for a tool that only reads"
                : value?.bool ?? hint.assumed ? hint.yes : hint.no
            return ToolAnnotation(name: hint.name, value: value, meaning: invalid ? "Must be true or false" : meaning, isInvalid: invalid)
        }
        let others = (annotations?.members ?? []).filter { member in !Self.hints.contains { $0.name == member.name } }
        return hints + others.map { member in
            guard member.name == "title" else { return ToolAnnotation(name: member.name, value: member.value, meaning: nil) }
            let invalid = member.value.string == nil
            return ToolAnnotation(name: member.name, value: member.value, meaning: invalid ? "Must be a string" : "Name to show to people", isInvalid: invalid)
        }
    }
}
