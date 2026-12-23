import CryptoKit
import Foundation

struct ResourceMetadata: Decodable, Equatable, Sendable {
    var resource: String?
    var authorizationServers: [String]?
    var scopesSupported: [String]?
}

struct AuthServerMetadata: Decodable, Equatable, Sendable {
    var issuer: String?
    var authorizationEndpoint: String?
    var tokenEndpoint: String?
    var registrationEndpoint: String?
    var codeChallengeMethodsSupported: [String]?
    var tokenEndpointAuthMethodsSupported: [String]?
    var authorizationResponseIssParameterSupported: Bool?
    var scopesSupported: [String]?
}

struct RegistrationResponse: Decodable, Sendable {
    var clientId: String?
    var clientSecret: String?
    var tokenEndpointAuthMethod: String?
    var redirectUris: [String]?
    var grantTypes: [String]?
}

struct TokenResponse: Decodable, Sendable {
    var accessToken: String?
    var tokenType: String?
    var scope: String?
    var refreshToken: String?
}

/// The tokens the client holds.
struct Tokens: Equatable, Sendable {
    var access = ""
    var refresh: String?
    /// When the access token expires, if the server said.
    var expiry: Date?
    var lifetime: TimeInterval?

    /// Whether to refresh before the next request: in the last half of the token's life,
    /// and at most 30 seconds before it expires.
    func expiresSoon(at now: Date = Date()) -> Bool {
        guard refresh != nil, let expiry, let lifetime else { return false }
        return expiry.timeIntervalSince(now) < min(30, lifetime / 2)
    }
}

struct OAuthErrorResponse: Decodable, Sendable {
    var error: String
    var errorDescription: String?
    var summary: String { errorDescription.map { "\(error): \($0)" } ?? error }
}

enum TokenAuthMethod: String, CaseIterable, Codable, Sendable {
    case none
    case basic = "client_secret_basic"
    case post = "client_secret_post"
}

struct ClientCredentials: Equatable, Sendable {
    var id: String
    var secret: String?
    var authMethod: TokenAuthMethod
}

struct PKCE: Equatable, Sendable {
    var verifier: String
    var challenge: String { Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    static func random() -> PKCE { PKCE(verifier: randomString()) }

    /// 32 random bytes as 43 URL-safe characters. `SymmetricKey` uses the system CSPRNG.
    static func randomString() -> String {
        base64URL(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// RFC 9207 issuer check, following the table in the 2026-07-28 spec.
enum IssuerVerdict: Equatable {
    case match, mismatch, missing, notProvided

    static func evaluate(received: String?, recorded: String?, advertised: Bool) -> IssuerVerdict {
        guard let received else { return advertised ? .missing : .notProvided }
        // Plain comparison without any URL normalization, as the spec demands.
        return received == recorded ? .match : .mismatch
    }
}

enum FormEncoding {
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func escape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    static func encode(_ parameters: [Parameter]) -> String {
        parameters.map { "\(escape($0.name))=\(escape($0.value))" }.joined(separator: "&")
    }

    static func decode(_ string: String) -> [Parameter] {
        string.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map {
                let text = $0.replacingOccurrences(of: "+", with: " ")
                return text.removingPercentEncoding ?? text
            }
            return Parameter(parts[0], parts.count > 1 ? parts[1] : "")
        }
    }
}

struct Parameter: Equatable, Sendable {
    var name: String
    var value: String
    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }

    /// Short form of a header that holds secrets: text to show as is, then text that stands in for
    /// the value. Nil if there is nothing to hide.
    var headerSummary: (shown: String, standIn: String)? {
        let names: [String]
        switch name.lowercased() {
        case _ where value.isEmpty:
            return nil
        case "authorization":
            guard let space = value.firstIndex(of: " ") else { return ("", "secret") }
            let end = value.index(after: space)
            return end == value.endIndex ? nil : (String(value[..<end]), "secret")
        case "cookie":
            // Without "=", the text is the value of a cookie that has no name.
            names = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                .map { $0.contains("=") ? String($0.prefix { $0 != "=" }) : "" }
        case "set-cookie":
            // URLSession joins several headers with commas. The comma in an Expires date is not followed by "name=".
            names = value.matches(of: /(?:^|,)\s*([^=;,\s]+)\s*=/).map { String($0.1) }
        default:
            return nil
        }
        return ("", names.isEmpty ? "unnamed" : names.map { $0.isEmpty ? "unnamed" : $0 }.joined(separator: ", "))
    }
}
