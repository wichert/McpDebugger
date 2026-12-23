import Foundation

enum CurlCommand {
    static func make(_ request: HTTPRequestSpec, proxy: ProxyChoice) -> String {
        var lines = ["curl -i"]
        if let proxy = proxy.curlURL { lines.append("--proxy \(quote(proxy))") }
        if request.method != "GET" { lines.append("-X \(request.method)") }
        // curl drops a header without a value, unless it is written with a semicolon.
        lines += request.headers.map { "-H \(quote($0.value.isEmpty ? "\($0.name);" : "\($0.name): \($0.value)"))" }
        if let body = request.body { lines.append("--data-raw \(quote(body))") }
        // --url keeps a URL from being read as an option; -g stops curl expanding [] and {}.
        lines.append("-g --url \(quote(request.url.absoluteString))")
        return lines.joined(separator: " \\\n  ")
    }

    /// Single quotes protect everything in a POSIX shell except the single quote itself.
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
