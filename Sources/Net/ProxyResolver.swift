import CFNetwork
import Foundation

enum ProxyChoice: Equatable, Sendable {
    case direct
    case http(host: String, port: Int)
    case socks(host: String, port: Int)

    /// Proxy URL for curl, which does not read the macOS settings itself.
    var curlURL: String? {
        switch self {
        case .direct: nil
        case .http(let host, let port): "http://\(Self.bracketed(host)):\(port)"
        // socks5h: let the proxy resolve host names, like macOS does.
        case .socks(let host, let port): "socks5h://\(Self.bracketed(host)):\(port)"
        }
    }

    private static func bracketed(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }
}

/// Proxy settings that replace the system's for one request. Holds only immutable plist values.
struct ProxyOverride: @unchecked Sendable {
    let settings: [String: Any]

    /// The macOS proxy without its exceptions, for a URL on this Mac. macOS never uses the
    /// proxy from System Settings for those. Nil if there is nothing to override.
    static func localhost(_ url: URL, system: [String: Any] = systemSettings()) -> ProxyOverride? {
        guard Discovery.isLoopback(url) else { return nil }
        let keys = ["HTTPEnable", "HTTPProxy", "HTTPPort", "HTTPSEnable", "HTTPSProxy", "HTTPSPort",
                    "SOCKSEnable", "SOCKSProxy", "SOCKSPort",
                    "ProxyAutoConfigEnable", "ProxyAutoConfigURLString", "ProxyAutoConfigJavaScript"]
        let settings = system.filter { keys.contains($0.key) }
        let enabled = settings.contains { $0.key.hasSuffix("Enable") && $0.value as? Int == 1 }
        return enabled ? ProxyOverride(settings: settings) : nil
    }

    static func systemSettings() -> [String: Any] {
        CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
    }
}

/// Looks up which proxy a request will use. Only used to show it and to build curl
/// commands: URLSession applies the same settings by itself.
enum ProxyResolver {
    static func proxy(for url: URL, override: ProxyOverride? = nil) async -> ProxyChoice {
        await withCheckedContinuation { continuation in
            // PAC evaluation blocks and needs a run loop, so it gets its own thread.
            let thread = Thread { continuation.resume(returning: resolve(url, override)) }
            thread.start()
        }
    }

    private static func resolve(_ url: URL, _ override: ProxyOverride?) -> ProxyChoice {
        let settings = override?.settings ?? ProxyOverride.systemSettings()
        return choose(from: CFNetworkCopyProxiesForURL(url as CFURL, settings as CFDictionary).takeRetainedValue(), url: url)
    }

    static func choose(from proxies: CFArray, url: URL, allowPAC: Bool = true) -> ProxyChoice {
        guard let first = (proxies as? [[String: Any]])?.first,
              let type = first[kCFProxyTypeKey as String] as? String else { return .direct }
        let host = first[kCFProxyHostNameKey as String] as? String
        let port = first[kCFProxyPortNumberKey as String] as? Int

        if type == kCFProxyTypeAutoConfigurationURL as String, allowPAC,
           let script = first[kCFProxyAutoConfigurationURLKey as String] as? URL {
            return runPAC(script, for: url).map { choose(from: $0, url: url, allowPAC: false) } ?? .direct
        }
        if type == kCFProxyTypeAutoConfigurationJavaScript as String, allowPAC,
           let script = first[kCFProxyAutoConfigurationJavaScriptKey as String] as? String {
            let list = CFNetworkCopyProxiesForAutoConfigurationScript(script as CFString, url as CFURL, nil)
            return list.map { choose(from: $0.takeRetainedValue(), url: url, allowPAC: false) } ?? .direct
        }
        guard let host, let port else { return .direct }
        if type == kCFProxyTypeSOCKS as String { return .socks(host: host, port: port) }
        // "HTTPS" means an HTTP proxy that is used for HTTPS URLs.
        if type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String {
            return .http(host: host, port: port)
        }
        return .direct
    }

    private final class PACResult { var proxies: CFArray? }

    private static func runPAC(_ script: URL, for url: URL) -> CFArray? {
        let result = PACResult()
        return withExtendedLifetime(result) {
            var context = CFStreamClientContext(
                version: 0, info: Unmanaged.passUnretained(result).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let source = CFNetworkExecuteProxyAutoConfigurationURL(script as CFURL, url as CFURL, { info, proxies, _ in
                Unmanaged<PACResult>.fromOpaque(info).takeUnretainedValue().proxies = proxies
                CFRunLoopStop(CFRunLoopGetCurrent())
            }, &context)
            let mode = CFRunLoopMode("biz.simplon.McpDebugger.pac" as CFString)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, mode)
            CFRunLoopRunInMode(mode, 5, false)
            CFRunLoopSourceInvalidate(source)
            return result.proxies
        }
    }
}
