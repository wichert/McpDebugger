import Foundation

struct HTTPRequestSpec: Equatable, Sendable {
    var method: String
    var url: URL
    var headers: [Parameter] = []
    var body: String?
    /// Set for JSON-RPC requests, so an SSE stream can be closed once the reply is in.
    var rpcID: Int?
    var limits = Limits()

    struct Limits: Equatable, Sendable {
        /// Seconds without any data.
        var idle: TimeInterval = 30
        var total: TimeInterval? = 60
        var bodySize = 2_000_000

        /// Tools can take long, and can return images. The user can always press Stop.
        static let toolCall = Limits(idle: 600, total: nil, bodySize: 20_000_000)
    }

    var isForm: Bool {
        headers.contains { $0.name == "Content-Type" && $0.value == "application/x-www-form-urlencoded" }
    }
}

struct HTTPResponseRecord: Equatable, Sendable {
    var status: Int
    var headers: [Parameter] = []
    var body = ""
    var truncated = false
    /// The body with indented JSON, if it is JSON or an event stream with JSON in it. Shortened for display.
    var formattedBody: String?

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var isEventStream: Bool {
        header("Content-Type")?.lowercased().hasPrefix("text/event-stream") ?? false
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(body.utf8))
    }
}

/// What is known about the transport of an exchange, beyond the messages themselves.
struct TransportInfo: Equatable, Sendable {
    /// Proxy that the settings select for this URL.
    var proxy: ProxyChoice = .direct
    /// URLSession only sets this for HTTPS through a proxy, not for plain HTTP.
    var tunnelled = false
    /// Port that was really connected to: the proxy's, or the server's. Nil without a connection.
    var remotePort: Int?
    /// Headers as sent, including those added by URLSession.
    var sentHeaders: [Parameter]?
    var duration: TimeInterval?

    /// Whether the request really went through the proxy. Nil if that is not known.
    var usedProxy: Bool? {
        guard let remotePort else { return nil }
        if tunnelled { return true }
        return switch proxy {
        case .direct: false
        case .http(_, let port): remotePort == port
        case .socks(_, let port): remotePort == port ? true : nil
        }
    }
}

/// Splits an event stream into the `data` payloads of its events, as the bytes come in.
struct ServerSentEvents {
    private var line: [UInt8] = []
    private var data: [String] = []
    private var skipLineFeed = false

    mutating func append(_ bytes: Data) -> [String] {
        var events: [String] = []
        for byte in bytes {
            if byte == 0x0A, skipLineFeed {
                skipLineFeed = false
                continue
            }
            skipLineFeed = byte == 0x0D
            if byte == 0x0A || byte == 0x0D {
                if let event = endLine() { events.append(event) }
            } else {
                line.append(byte)
            }
        }
        return events
    }

    /// Returns the event that this line completes, if any.
    private mutating func endLine() -> String? {
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            defer { data = [] }
            return data.isEmpty ? nil : data.joined(separator: "\n")
        }
        if line.starts(with: Array("data:".utf8)) {
            let value = line.dropFirst(5)
            data.append(String(decoding: value.first == 0x20 ? value.dropFirst() : value, as: UTF8.self))
        }
        return nil
    }

    /// Payloads of a whole stream. Also accepts a last event without the closing blank line.
    static func payloads(in text: String) -> [String] {
        var stream = ServerSentEvents()
        return stream.append(Data(text.utf8)) + stream.append(Data("\r\r".utf8))
    }

    /// The stream with the JSON in each event's `data` indented and everything else as received.
    /// Nil if no event has JSON. Stops once there is more than the screen will show.
    static func formatted(_ text: String) -> String? {
        var output: [String] = []
        var size = 0
        var foundJSON = false
        var event: [String] = []

        func endEvent() {
            let isData = { (line: String) in line.hasPrefix("data:") }
            if let first = event.firstIndex(where: isData),
               let json = payloads(in: event.joined(separator: "\n")).first.flatMap({ JSONValue(parsing: $0) }) {
                foundJSON = true
                event[first] = "data: " + json.displayText
                event = event.enumerated().filter { $0.offset == first || !isData($0.element) }.map(\.element)
            }
            size += event.reduce(0) { $0 + $1.utf8.count + 1 }
            output += event
            event = []
        }

        let unix = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for line in unix.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            if line.isEmpty {
                endEvent()
                output.append("")
            } else if event.isEmpty, size > JSONValue.displayLimit {
                output.append("… (shortened for display)")
                break
            } else {
                event.append(String(decoding: line, as: UTF8.self))
            }
        }
        endEvent()
        while output.last?.isEmpty == true { output.removeLast() }
        return foundJSON ? output.joined(separator: "\n") : nil
    }
}

/// A JSON-RPC reply, reduced to the parts the checks look at.
struct RPCReply {
    var result: JSONValue?
    var error: JSONValue?

    /// Finds the reply with this ID in a JSON body or an event stream. Errors without an
    /// ID count too: servers send those when they reject a request before reading it.
    static func find(id: Int, in response: HTTPResponseRecord) -> RPCReply? {
        let candidates = response.isEventStream ? ServerSentEvents.payloads(in: response.body) : [response.body]
        return candidates.lazy.compactMap { parse($0, id: id) }.first
    }

    static func parse(_ text: String, id: Int) -> RPCReply? {
        guard let message = JSONValue(parsing: text), message.members != nil else { return nil }
        let replyID = message["id"] ?? .null
        let error = message["error"].flatMap { $0.members == nil ? nil : $0 }
        if replyID.int == id, message["result"] != nil || error != nil {
            return RPCReply(result: message["result"], error: error)
        }
        if replyID == .null, let error { return RPCReply(error: error) }
        return nil
    }

    var errorSummary: String? {
        guard let error else { return nil }
        var text = "JSON-RPC error \(error["code"]?.int ?? 0): \(error["message"]?.string ?? "no message")"
        if let supported = error["data"]?["supported"]?.array?.compactMap(\.string) {
            text += ". Server supports \(supported.joined(separator: ", "))"
        }
        return text
    }
}
