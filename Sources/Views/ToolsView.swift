import SwiftUI

struct ToolsView: View {
    let flow: FlowRunner
    @Bindable var runner: ToolRunner
    @State private var filter = ""

    private var visible: [Tool] {
        filter.isEmpty ? runner.tools : runner.tools.filter {
            $0.name.localizedStandardContains(filter) || ($0.title?.localizedStandardContains(filter) ?? false)
        }
    }

    var body: some View {
        // Not an HSplitView: that resizes the list whenever another tool is selected.
        HStack(spacing: 0) {
            list.frame(width: 220)
            Divider()
            Group {
                if let tool = runner.selectedTool {
                    ToolDetail(tool: tool, runner: runner, busy: runner.isRunning || flow.isRunning).id(tool.id)
                } else {
                    ContentUnavailableView(runner.tools.isEmpty ? "The server has no tools" : "No tool selected", systemImage: "hammer")
                }
            }
            .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Tools (\(runner.tools.count))").font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { flow.refreshTools() }
                    .labelStyle(.iconOnly)
                    .disabled(flow.isRunning || runner.isRunning)
                    .help("Fetch the tool list again")
            }
            .padding([.horizontal, .top], 10)
            TextField("Filter", text: $filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List(visible, selection: $runner.selection) { tool in
                HStack {
                    VStack(alignment: .leading) {
                        Text(tool.name)
                        if let title = tool.title, title != tool.name {
                            Text(title).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(2)
                    Spacer(minLength: 0)
                    if runner.runningTool == tool.id {
                        ProgressView().controlSize(.small)
                    } else {
                        CheckBadge(checks: runner.problems(tool.id))
                    }
                }
                .help(tool.name)
            }
        }
    }
}

/// The number of problems of a tool, in the colour of the worst one.
private struct CheckBadge: View {
    let checks: [Check]

    var body: some View {
        if let worst = checks.first(where: { $0.level == .failure }) ?? checks.first {
            HStack(spacing: 3) {
                Text(checks.count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Image(systemName: worst.symbol).foregroundStyle(worst.color)
            }
            .help(summary)
            .accessibilityElement()
            .accessibilityLabel(label)
        }
    }

    private var summary: String {
        let limit = 10
        let lines = checks.prefix(limit).map { "• \($0.text)" } + (checks.count > limit ? ["… and \(checks.count - limit) more"] : [])
        return lines.joined(separator: "\n")
    }

    private var label: String {
        let failures = checks.count { $0.level == .failure }
        let counts = [(failures, "failure"), (checks.count - failures, "warning")]
        return counts.filter { $0.0 > 0 }.map { "\($0) \($1)\($0 == 1 ? "" : "s")" }.joined(separator: ", ")
    }
}

private struct ToolDetail: View {
    let tool: Tool
    let runner: ToolRunner
    let busy: Bool
    @State private var showRaw = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let draft = runner.drafts[tool.id] {
                        ToolForm(draft: draft) { runner.edit(tool.id, $0) }
                    }
                    if let schema = tool.outputSchema { OutputSchemaView(schema: schema) }
                    if let call = runner.calls[tool.id] { result(call).id("result") }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A long form would otherwise hide the result.
            .onChange(of: runner.runningTool) { old, new in
                if old == tool.id, new == nil { withAnimation { proxy.scrollTo("result", anchor: .top) } }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading) {
                    Text(tool.title ?? tool.name).font(.title3.weight(.semibold))
                    if tool.title != nil { Text(tool.name).font(.callout.monospaced()).foregroundStyle(.secondary) }
                }
                .textSelection(.enabled)
                Spacer()
                Button("Invoke", systemImage: "play.fill") { runner.invoke(tool) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(busy || !runner.canInvoke(tool))
                    .help(tool.problem ?? "Call this tool with the arguments below (⌘↩)")
            }
            if let description = tool.description { MarkdownText(description) }
            if !tool.hints.isEmpty {
                Text("Server hints: \(tool.hints.joined(separator: ", "))").font(.callout).foregroundStyle(.secondary)
                    .help("These come from the server and may be wrong.")
            }
            if let checks = runner.checks[tool.id] { CheckList(checks: checks) }
            if tool.requiresTask {
                Label("This tool only works as an MCP task, which this app does not support. Expect an error.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func result(_ call: ToolCall) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Result").font(.headline)
                Spacer()
                if call.result != nil {
                    Picker("Result format", selection: $showRaw) {
                        Text("Formatted").tag(false)
                        Text("Raw").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if let result = call.result {
                if result.isError {
                    Label("Tool error", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                } else if call.main?.outcome.failed == true {
                    Label("The tool returned a result that breaks the rules", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Label("Success", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            if let exchange = call.main {
                if exchange.running {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Running…").foregroundStyle(.secondary)
                    }
                }
                CheckList(checks: exchange.outcome.checks.filter { $0.level == .failure || (call.result == nil && $0.level == .note) })
                    .id(call.id)
            }
            if let result = call.result {
                if showRaw { CodeBlock(result.rawText) } else { ToolResultView(result: result).id(call.id) }
            }
        }
    }
}
