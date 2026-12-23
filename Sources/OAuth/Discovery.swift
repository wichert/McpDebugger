import Foundation

enum Discovery {
    /// Protected resource metadata locations, in the order the MCP spec requires.
    static func resourceMetadataURLs(for server: URL) -> [URL] {
        let name = "oauth-protected-resource"
        return unique([wellKnown(name, inserting: path(of: server), into: server),
                       wellKnown(name, inserting: "", into: server)])
    }

    /// Authorization server metadata locations, in the order the MCP spec requires.
    static func authServerMetadataURLs(for issuer: URL) -> [URL] {
        let path = path(of: issuer)
        var urls = [wellKnown("oauth-authorization-server", inserting: path, into: issuer),
                    wellKnown("openid-configuration", inserting: path, into: issuer)]
        if !path.isEmpty {
            urls.append(replacingPath(of: issuer, with: path + "/.well-known/openid-configuration"))
        }
        return unique(urls)
    }

    /// Canonical resource URI (RFC 8707): lowercase scheme and host, no fragment, and no
    /// trailing slash on a bare host.
    static func canonicalResource(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url.absoluteString }
        parts.scheme = parts.scheme?.lowercased()
        parts.encodedHost = parts.encodedHost?.lowercased()
        parts.fragment = nil
        if parts.percentEncodedPath == "/" { parts.percentEncodedPath = "" }
        return parts.string ?? url.absoluteString
    }

    enum ResourceMatch { case exact, parent, mismatch }

    /// How the `resource` a server advertises relates to the URL we are talking to.
    static func match(resource: String, server: URL) -> ResourceMatch {
        guard let url = httpURL(resource) else { return .mismatch }
        if canonicalResource(url) == canonicalResource(server) { return .exact }
        guard origin(url) == origin(server), url.query == nil else { return .mismatch }
        let parent = path(of: url), child = path(of: server)
        if parent == child { return .parent }
        return child.hasPrefix(parent + "/") ? .parent : .mismatch
    }

    static func httpURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host()?.isEmpty == false else { return nil }
        return url
    }

    static func origin(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(url.host()?.lowercased() ?? ""):\(port)"
    }

    /// Scheme, host and port exactly as written in the URL.
    static func originString(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)!
        parts.percentEncodedPath = ""
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? ""
    }

    static func isLoopback(_ url: URL) -> Bool {
        let host = (url.host() ?? "").lowercased().trimmingCharacters(in: ["[", "]"])
        return ["localhost", "127.0.0.1", "::1"].contains(host) || host.hasSuffix(".localhost")
    }

    /// HTTPS, or plain HTTP to this machine.
    static func isSecure(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" || isLoopback(url)
    }

    private static func path(of url: URL) -> String {
        var path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func wellKnown(_ name: String, inserting path: String, into url: URL) -> URL {
        replacingPath(of: url, with: "/.well-known/\(name)\(path)")
    }

    private static func replacingPath(of url: URL, with path: String) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)!
        parts.percentEncodedPath = path
        parts.query = nil
        parts.fragment = nil
        return parts.url!
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        urls.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}
