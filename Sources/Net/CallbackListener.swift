import Foundation
import Network

/// Waits for the browser to deliver the authorization response. Listens on the loopback
/// interface only, so other machines cannot reach it.
final class CallbackListener: @unchecked Sendable {
    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    static let page = """
        <!doctype html><meta charset="utf-8"><title>MCP Debugger</title>
        <body style="font: 16px system-ui; margin: 4em; color-scheme: light dark">
        <h1>Callback received</h1><p>You can close this tab and return to MCP Debugger.</p>
        """

    private let redirect: URL
    private let listener: NWListener
    // Everything below is only touched on this queue.
    private let queue = DispatchQueue(label: "callback-listener")
    private var ready: CheckedContinuation<Void, Error>?
    private var waiter: CheckedContinuation<HTTPRequestSpec, Error>?
    private var result: Result<HTTPRequestSpec, Error>?

    init(redirect: URL) throws {
        guard let port = redirect.port.flatMap(UInt16.init(exactly:)).flatMap(NWEndpoint.Port.init(rawValue:)) else {
            throw Failure(errorDescription: "The redirect URI needs a port.")
        }
        self.redirect = redirect
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port)
    }

    /// Returns once the port is open.
    func start() async throws {
        listener.stateUpdateHandler = { [weak self] in self?.stateChanged($0) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.ready = continuation
                self.listener.start(queue: self.queue)
            }
        }
    }

    /// Returns the request the browser made to the redirect URI.
    func callback() async throws -> HTTPRequestSpec {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.result { continuation.resume(with: result) } else { self.waiter = continuation }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    func stop() { listener.cancel() }

    private func stateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            ready?.resume()
            ready = nil
        case .failed(let error), .waiting(let error):
            let failure = Failure(errorDescription: "Cannot listen on port \(redirect.port ?? 0): \(error.localizedDescription)")
            ready?.resume(throwing: failure)
            ready = nil
            finish(.failure(failure))
        case .cancelled:
            ready?.resume(throwing: CancellationError())
            ready = nil
            finish(.failure(CancellationError()))
        default: break
        }
    }

    private func finish(_ value: Result<HTTPRequestSpec, Error>) {
        guard result == nil else { return }
        result = value
        waiter?.resume(with: value)
        waiter = nil
    }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return connection.cancel() }
            let buffer = received + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(connection, String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil || buffer.count > 65536 {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, _ head: String) {
        let request = Self.parse(head, redirect: redirect)
        let status = request == nil ? "404 Not Found" : "200 OK"
        let body = request == nil ? "Not found" : Self.page
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            if let request { self?.finish(.success(request)) }
        })
    }

    /// Accepts a GET for the redirect URI's path that carries an authorization response.
    static func parse(_ head: String, redirect: URL) -> HTTPRequestSpec? {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/"),
              let url = URL(string: Discovery.originString(redirect) + parts[1]),
              url.path(percentEncoded: true) == (redirect.path(percentEncoded: true).isEmpty ? "/" : redirect.path(percentEncoded: true)),
              let query = url.query(percentEncoded: true),
              FormEncoding.decode(query).contains(where: { $0.name == "code" || $0.name == "error" }) else { return nil }
        let headers = lines.dropFirst().compactMap { line -> Parameter? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return Parameter(String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return HTTPRequestSpec(method: "GET", url: url, headers: headers)
    }
}
