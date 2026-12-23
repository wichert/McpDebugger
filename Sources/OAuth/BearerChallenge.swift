import Foundation

/// One challenge from a `WWW-Authenticate` header (RFC 9110 section 11.6.1).
struct AuthChallenge: Equatable, Sendable {
    var scheme: String
    /// Parameter names are lowercased.
    var parameters: [String: String] = [:]

    /// Parses a header value. URLSession joins repeated headers with commas, so one
    /// value can hold several challenges.
    static func parse(_ header: String) -> [AuthChallenge] {
        var challenges: [AuthChallenge] = []
        let chars = Array(header)
        var i = 0

        func skip(_ set: Set<Character>) {
            while i < chars.count, set.contains(chars[i]) { i += 1 }
        }
        func token() -> String {
            let start = i
            while i < chars.count, !" \t,=\"".contains(chars[i]) { i += 1 }
            return String(chars[start..<i])
        }
        func quotedString() -> String {
            var value = ""
            i += 1
            while i < chars.count, chars[i] != "\"" {
                if chars[i] == "\\", i + 1 < chars.count { i += 1 }
                value.append(chars[i])
                i += 1
            }
            i += 1
            return value
        }

        while true {
            skip([" ", "\t", ","])
            guard i < chars.count else { break }
            let name = token()
            guard !name.isEmpty else { i += 1; continue }
            let afterName = i
            skip([" ", "\t"])
            if i < chars.count, chars[i] == "=", !challenges.isEmpty {
                i += 1
                skip([" ", "\t"])
                let value = i < chars.count && chars[i] == "\"" ? quotedString() : token()
                challenges[challenges.count - 1].parameters[name.lowercased()] = value
            } else {
                i = afterName
                challenges.append(AuthChallenge(scheme: name))
            }
        }
        return challenges
    }

    static func bearer(in header: String) -> AuthChallenge? {
        parse(header).first { $0.scheme.lowercased() == "bearer" }
    }
}
