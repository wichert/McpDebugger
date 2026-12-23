import Foundation

/// The only place in the app that sends HTTP requests.
///
/// URLSession follows the macOS proxy settings by itself, and checks certificates against
/// the system trust store. An override is only passed for "Use proxy for localhost".
enum HTTPClient {
    static func send(_ spec: HTTPRequestSpec, proxy: ProxyOverride? = nil) async throws -> (HTTPResponseRecord, TransportInfo) {
        var request = URLRequest(url: spec.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: spec.limits.idle)
        request.httpMethod = spec.method
        request.httpBody = spec.body.map { Data($0.utf8) }
        for header in spec.headers { request.setValue(header.value, forHTTPHeaderField: header.name) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        if let proxy { configuration.connectionProxyDictionary = proxy.settings }
        if let total = spec.limits.total { configuration.timeoutIntervalForResource = total }

        let exchange = Exchange(rpcID: spec.rpcID, maxBodySize: spec.limits.bodySize)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        // A session per request, so that every request sees the current proxy settings.
        let session = URLSession(configuration: configuration, delegate: exchange, delegateQueue: queue)
        let task = session.dataTask(with: request)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    exchange.wait(continuation)
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Collects one response. All state is only touched on the session's serial delegate queue.
    private final class Exchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        typealias Value = (HTTPResponseRecord, TransportInfo)
        private var continuation: CheckedContinuation<Value, Error>?
        private var result: Result<Value, Error>?
        private let rpcID: Int?
        private let maxBodySize: Int
        private var events = ServerSentEvents()
        private var record: HTTPResponseRecord?
        private var body = Data()
        private var transport = TransportInfo()
        private var finishedEarly = false

        init(rpcID: Int?, maxBodySize: Int) {
            self.rpcID = rpcID
            self.maxBodySize = maxBodySize
        }

        /// A task that is cancelled before it starts can complete before anyone waits for it.
        func wait(_ continuation: CheckedContinuation<Value, Error>) {
            if let result { continuation.resume(with: result) } else { self.continuation = continuation }
        }

        /// Redirects are never followed here: the flow shows each hop as its own step.
        func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                        newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        /// Proxy logins and TLS are left to macOS. Server logins are not answered, so a 401
        /// is shown as is.
        func urlSession(_: URLSession, task _: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            let system = [NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodClientCertificate]
            let useDefault = space.isProxy() || system.contains(space.authenticationMethod)
            completionHandler(useDefault ? .performDefaultHandling : .rejectProtectionSpace, nil)
        }

        func urlSession(_: URLSession, dataTask _: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse {
                record = HTTPResponseRecord(status: http.statusCode, headers: Self.parameters(http.allHeaderFields))
            }
            completionHandler(.allow)
        }

        func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !finishedEarly else { return }
            body.append(data)
            if body.count > maxBodySize {
                record?.truncated = true
                finishedEarly = true
            } else if let rpcID, record?.isEventStream == true {
                // Servers may keep the stream open, so stop once a complete reply is in.
                finishedEarly = events.append(data).contains { RPCReply.parse($0, id: rpcID) != nil }
            }
            if finishedEarly { dataTask.cancel() }
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            transport.duration = metrics.taskInterval.duration
            guard let last = metrics.transactionMetrics.last else { return }
            transport.tunnelled = last.isProxyConnection
            transport.remotePort = last.remotePort
            transport.sentHeaders = Self.parameters(last.request.allHTTPHeaderFields ?? [:])
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
            if var received = record {
                received.body = String(decoding: body, as: UTF8.self)
                // Done here because formatting a large body would hold up the window.
                received.formattedBody = received.isEventStream
                    ? ServerSentEvents.formatted(received.body) : JSONValue(parsing: received.body)?.displayText
                record = received
            }
            let value: Result<Value, Error>
            if let record, error == nil || finishedEarly {
                value = .success((record, transport))
            } else {
                value = .failure(HTTPFailure(underlying: error ?? URLError(.badServerResponse), partial: record, transport: transport))
            }
            result = value
            continuation?.resume(with: value)
            continuation = nil
        }

        private static func parameters(_ headers: [AnyHashable: Any]) -> [Parameter] {
            headers.map { Parameter("\($0.key)", "\($0.value)") }.sorted { $0.name.lowercased() < $1.name.lowercased() }
        }
    }
}
