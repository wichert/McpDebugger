import SwiftUI

/// Asks for the arguments of a tool, as a form or as JSON.
struct ToolForm: View {
    let draft: ToolDraft
    let edit: ((inout ToolDraft) -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Arguments").font(.headline)
                Spacer()
                Picker("Arguments as", selection: Binding { draft.usesJSON } set: { flag in edit { $0.useJSON(flag) } }) {
                    Text("Form").tag(false)
                    Text("JSON").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!draft.fitsForm)
                .help("JSON is sent as typed, without checking it against the tool's schema.")
            }
            if draft.usesJSON {
                json
            } else if draft.form.fields.isEmpty {
                Text("This tool has no arguments.").foregroundStyle(.secondary)
            } else {
                ForEach(draft.form.fields) { field in
                    FieldRow(field: field, text: Binding { draft.texts[field.name] ?? "" } set: { text in
                        edit { $0.texts[field.name] = text }
                    })
                }
            }
        }
    }

    @ViewBuilder private var json: some View {
        TextEditor(text: Binding { draft.json } set: { text in edit { $0.json = text } })
            .font(.callout.monospaced())
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: 180)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            .accessibilityLabel("Arguments as JSON")
        if draft.arguments == nil {
            Text("Enter a JSON object.").font(.callout).foregroundStyle(.red)
        } else if !draft.fitsForm {
            Text("The form cannot show these arguments.").font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct FieldRow: View {
    let field: FormField
    @Binding var text: String

    private var problem: String? {
        guard !text.isEmpty, case .failure(let problem) = field.value(text) else { return nil }
        return problem.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(field.name).fontWeight(.medium)
                if field.required { Text("*").foregroundStyle(.red).accessibilityLabel("required") }
                Text(typeLabel).font(.callout).foregroundStyle(.secondary)
            }
            control.labelsHidden()
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
            if let description = field.schema["description"]?.string {
                Text(description).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private var typeLabel: String {
        switch field.kind {
        case .text: field.schema["format"]?.string ?? "text"
        case .integer: "whole number"
        case .number: "number"
        case .boolean: "true or false"
        case .choice: "choice"
        case .json: field.schema["type"]?.string.map { "JSON \($0)" } ?? "JSON"
        }
    }

    @ViewBuilder private var control: some View {
        switch field.kind {
        case .boolean:
            picker([("true", "true"), ("false", "false")])
        case .choice(let choices):
            picker(choices.map { ($0.title, field.text(for: $0.value)) })
        case .text, .json:
            TextField(field.name, text: $text, prompt: Text(prompt), axis: .vertical)
                .lineLimit(1...10)
                .textFieldStyle(.roundedBorder)
                .font(field.kind == .json ? .callout.monospaced() : .body)
        case .integer, .number:
            TextField(field.name, text: $text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 200)
        }
    }

    private var prompt: String {
        if field.required { return "Required" }
        return "Not set"
    }

    private func picker(_ options: [(title: String, text: String)]) -> some View {
        Picker(field.name, selection: $text) {
            Text(field.required ? "Choose…" : "Not set").tag("")
            ForEach(options, id: \.text) { Text(verbatim: $0.title).tag($0.text) }
        }
        .fixedSize()
    }
}
