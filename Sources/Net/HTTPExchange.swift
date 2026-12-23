import Foundation

/// One request with its response and what was found when checking it.
struct HTTPExchange: Identifiable, Sendable {
    enum Status { case running, passed, warning, failed }

    let id = UUID()
    let title: String
    var request: HTTPRequestSpec?
    var response: HTTPResponseRecord?
    var transport = TransportInfo()
    var outcome = Outcome()
    var running = true

    var status: Status {
        if running { return .running }
        if outcome.failed { return .failed }
        return outcome.checks.contains { $0.level == .warning } ? .warning : .passed
    }

    var curl: String? { request.map { CurlCommand.make($0, proxy: transport.proxy) } }

    /// Sends a request with the macOS proxy settings. `update` stores what is known so far.
    @MainActor
    static func perform(_ request: HTTPRequestSpec, proxyLocalhost: Bool,
                        update: ((inout HTTPExchange) -> Void) -> Void) async throws -> HTTPResponseRecord {
        let override = proxyLocalhost ? ProxyOverride.localhost(request.url) : nil
        let proxy = await ProxyResolver.proxy(for: request.url, override: override)
        update { $0.transport.proxy = proxy }
        func store(_ response: HTTPResponseRecord?, _ transport: TransportInfo) {
            update {
                $0.response = response
                $0.transport = transport
                $0.transport.proxy = proxy
            }
        }
        do {
            let (response, transport) = try await HTTPClient.send(request, proxy: override)
            try Task.checkCancellation()
            store(response, transport)
            return response
        } catch let failure as HTTPFailure {
            store(failure.partial, failure.transport)
            throw failure
        }
    }

    static func failure(_ error: Error) -> Outcome {
        let stopped = Task.isCancelled || error is CancellationError
        return Outcome().stopped(stopped ? "Stopped. Use Retry to try again." : error.localizedDescription)
    }
}

/// A request that failed, with whatever did arrive before that.
struct HTTPFailure: LocalizedError {
    let underlying: Error
    let partial: HTTPResponseRecord?
    let transport: TransportInfo

    var errorDescription: String? { underlying.localizedDescription }
}
