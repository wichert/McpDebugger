import SwiftUI

/// Request and response of the selected step in the diagram.
struct StepInspector: View {
    let runner: FlowRunner

    var body: some View {
        if let step = runner.selectedStep {
            ScrollView {
                ExchangeDetail(
                    exchange: step.exchange, sentByBrowser: step.kind == .authorize,
                    waiting: step.kind == .callback ? "Waiting for you to finish in the browser…" : "Waiting for a response…",
                    retryHelp: retryHelp(step.kind), retry: { runner.retry(step.id) }
                ) {
                    if step.canContinueAnyway {
                        Button("Continue Anyway") { runner.continueAnyway(step.id) }
                            .buttonStyle(.borderedProminent)
                            .help("Go on as if this check had passed.")
                    } else if step.overridden {
                        Text("You continued despite this failure.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding()
            }
            .id(step.id)
        } else {
            ContentUnavailableView("No step selected", systemImage: "arrow.left.arrow.right",
                                   description: Text("Run the flow, then select a step to see its request and response."))
        }
    }

    private func retryHelp(_ kind: StepKind) -> String {
        switch kind {
        case .authorize, .callback: "Opens the same authorization URL again and clears all later steps."
        case .token: "Sends the same code again and clears all later steps. Codes work once, so expect invalid_grant. The server may also revoke the earlier token."
        case .refresh: "Sends the same refresh token again and clears all later steps. If the server replaces refresh tokens, expect invalid_grant."
        default: "Sends the same request again and clears all later steps."
        }
    }
}

/// HTTP traffic of the selected tool's last call.
struct ToolCallInspector: View {
    let runner: ToolRunner

    var body: some View {
        if let tool = runner.selectedTool, let call = runner.calls[tool.id] {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(call.exchanges) { exchange in
                        if exchange.id != call.exchanges.first?.id { Divider() }
                        ExchangeDetail(
                            exchange: exchange,
                            retryHelp: "Runs the tool again with the same arguments. If the tool changes something, that may then happen twice.",
                            retry: exchange.id == call.first?.id ? { runner.retry(tool) } : nil,
                            retryDisabled: runner.isRunning)
                    }
                }
                .padding()
            }
            .id(call.id)
        } else {
            ContentUnavailableView("No call yet", systemImage: "arrow.left.arrow.right",
                                   description: Text("Invoke the tool to see its request and response."))
        }
    }
}

struct ExchangeDetail<Extra: View>: View {
    let exchange: HTTPExchange
    var sentByBrowser = false
    var waiting = "Waiting for a response…"
    let retryHelp: String
    /// Nil hides the button.
    let retry: (() -> Void)?
    var retryDisabled = false
    /// Shown below the checks.
    @ViewBuilder var extra: Extra
    /// Stored, so the choice holds for every step.
    @AppStorage("showRawResponses") private var showRaw = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if !exchange.outcome.checks.isEmpty { checks }
            if let request = exchange.request { requestSection(request) }
            if let response = exchange.response { responseSection(response) }
            if exchange.running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(waiting).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(exchange.title)
            } icon: {
                Image(systemName: exchange.status.symbol).foregroundStyle(exchange.status.color)
            }
            .font(.title3.weight(.semibold))
            if let summary {
                Text(summary).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                if let retry {
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        .disabled(retryDisabled)
                        .help(retryHelp)
                }
                Button("Copy as curl", systemImage: "doc.on.doc") {
                    guard let curl = exchange.curl else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(curl, forType: .string)
                }
                .disabled(exchange.curl == nil)
                .help("The command includes any token or secret in this request.")
            }
        }
    }

    private var summary: String? {
        var parts: [String] = []
        if let status = exchange.response?.status { parts.append("Status \(status)") }
        if let duration = exchange.transport.duration { parts.append("\(Int((duration * 1000).rounded())) ms") }
        if sentByBrowser {
            parts.append("Sent by your browser, with its own proxy settings")
        } else if let used = exchange.transport.usedProxy {
            parts.append(used ? "via proxy \(exchange.transport.proxy.curlURL ?? "")" : "no proxy")
        } else if let proxy = exchange.transport.proxy.curlURL {
            parts.append("proxy \(proxy)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Checks").font(.headline)
            CheckList(checks: exchange.outcome.checks)
            extra
        }
    }

    private func requestSection(_ request: HTTPRequestSpec) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Request").font(.headline)
            CodeBlock("\(request.method) \(request.url.absoluteString)")
            ParameterList(title: "Query", parameters: FormEncoding.decode(request.url.query(percentEncoded: true) ?? ""))
            ParameterList(title: "Headers", parameters: exchange.transport.sentHeaders ?? request.headers, areHeaders: true)
            if let body = request.body {
                if request.isForm {
                    ParameterList(title: "Form", parameters: FormEncoding.decode(body))
                } else {
                    CodeBlock(JSONValue(parsing: body)?.displayText ?? body)
                }
            }
        }
    }

    private func responseSection(_ response: HTTPResponseRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Response").font(.headline)
                Spacer()
                if response.formattedBody != nil {
                    Picker("Response format", selection: $showRaw) {
                        Text("Formatted").tag(false)
                        Text("Raw").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            CodeBlock("HTTP status \(response.status)")
            ParameterList(title: "Headers", parameters: response.headers, areHeaders: true)
            if !response.body.isEmpty { CodeBlock(showRaw ? response.body : response.formattedBody ?? response.body) }
            if response.truncated {
                Text("The response was cut off because it is too large.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

extension ExchangeDetail where Extra == EmptyView {
    init(exchange: HTTPExchange, retryHelp: String, retry: (() -> Void)?, retryDisabled: Bool) {
        self.init(exchange: exchange, retryHelp: retryHelp, retry: retry, retryDisabled: retryDisabled) { EmptyView() }
    }
}

/// Checks below each other. Starts with the first ones if there are many.
struct CheckList: View {
    let checks: [Check]
    @State private var showAll = false
    private let limit = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array((showAll ? checks : Array(checks.prefix(limit))).enumerated()), id: \.offset) { _, check in
                Label {
                    Text(check.text).textSelection(.enabled)
                } icon: {
                    Image(systemName: check.symbol).foregroundStyle(check.color)
                }
                .labelStyle(.titleAndIcon)
            }
            if checks.count > limit {
                Button(showAll ? "Show fewer" : "Show all \(checks.count.formatted())") { showAll.toggle() }
            }
        }
    }
}

extension Check {
    var symbol: String {
        switch level {
        case .pass: "checkmark.circle.fill"
        case .note: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch level {
        case .pass: .green
        case .note: .secondary
        case .warning: .orange
        case .failure: .red
        }
    }
}

struct CodeBlock: View {
    private let text: Text

    init(_ text: String) {
        let limit = JSONValue.displayLimit + 1000
        // Does not count all characters, because a raw response can be 20 MB.
        let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        self.text = Text(verbatim: end < text.endIndex ? text[..<end] + "\n… (shortened for display)" : text)
    }

    /// JSON with colours, and remarks about the values at some paths.
    init(_ json: JSONValue, remarks: [String: [String]] = [:]) {
        var result = AttributedString()
        for (token, part) in json.displayTokens(remarks: remarks) {
            var piece = AttributedString(part)
            if token == .remark { piece.font = .callout.weight(.medium) }
            piece.foregroundColor = token.color
            result += piece
        }
        text = Text(result)
    }

    var body: some View {
        text
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }
}

private extension JSONValue.Token {
    var color: Color {
        switch self {
        case .key: .blue
        case .string: .green.mix(with: .primary, by: 0.35)
        case .number: .orange.mix(with: .primary, by: 0.25)
        case .literal: .purple
        case .punctuation: .secondary
        case .remark: .red
        }
    }
}

private struct ParameterList: View {
    let title: String
    let parameters: [Parameter]
    /// Shortens headers that hold secrets.
    var areHeaders = false

    var body: some View {
        if !parameters.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout).foregroundStyle(.secondary)
                ForEach(Array(parameters.enumerated()), id: \.offset) { _, parameter in
                    if areHeaders, let summary = parameter.headerSummary {
                        // Not selectable, because selectable text can swallow the tooltip.
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            Text(verbatim: parameter.name + ": ").foregroundStyle(.secondary).fixedSize()
                            Text("\(Text(verbatim: summary.shown))\(Text(verbatim: summary.standIn).italic())")
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .contentShape(.rect)
                                .help(Text(verbatim: parameter.value))
                        }
                        .font(.callout.monospaced())
                    } else {
                        Text("\(Text(verbatim: parameter.name + ":").foregroundStyle(.secondary)) \(Text(verbatim: parameter.value))")
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}
