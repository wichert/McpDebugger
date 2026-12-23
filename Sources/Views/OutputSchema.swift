import SwiftUI

/// Describes what a tool returns, as a table of fields or as the JSON Schema itself.
struct OutputSchemaView: View {
    let schema: JSONValue
    @State private var isExpanded = true
    @State private var showJSON = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Group {
                if showJSON { CodeBlock(schema) } else { SchemaTable(outline: SchemaOutline(schema)) }
            }
            .padding(.top, 12)
        } label: {
            Text("Output schema").font(.headline)
        }
        .overlay(alignment: .topTrailing) {
            if isExpanded {
                Picker("Output schema as", selection: $showJSON) {
                    Text("Fields").tag(false)
                    Text("JSON").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}

private struct SchemaTable: View {
    let outline: SchemaOutline
    /// Too narrow for three columns.
    @State private var isNarrow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if outline.root.type != "object" { Text("Type: \(outline.root.type)") }
            if let description = outline.root.description { Text(description) }
            if !outline.root.details.isEmpty { details(outline.root) }
            if !outline.rows.isEmpty {
                Group { if isNarrow { list } else { table } }
                    .padding(10)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            } else if outline.root.type == "object" {
                Text("The schema does not name any fields.").foregroundStyle(.secondary)
            }
            if outline.isShortened {
                Text("The schema is too large to show completely. See the JSON for the rest.").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < 420 } action: { isNarrow = $0 }
    }

    private var table: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                Text("Field")
                Text("Type")
                Text("Description").frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(.secondary)
            ForEach(Array(outline.rows.enumerated()), id: \.offset) { _, row in
                Divider()
                GridRow {
                    name(row).padding(.leading, indent(row))
                    Text(row.type).foregroundStyle(.secondary)
                    explanation(row)
                }
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(outline.rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Divider() }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        name(row)
                        Text(row.type).foregroundStyle(.secondary)
                    }
                    explanation(row)
                }
                .padding(.leading, indent(row))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func explanation(_ row: SchemaOutline.Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let description = row.description { Text(description) }
            if !row.details.isEmpty { details(row) }
        }
    }

    private func indent(_ row: SchemaOutline.Row) -> CGFloat { CGFloat(min(row.depth, 8)) * 16 }

    private func name(_ row: SchemaOutline.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if row.kind == .property {
                Text(row.name).font(.callout.monospaced().weight(.medium))
            } else {
                Text(row.name).italic()
            }
            if row.required { Text("*").foregroundStyle(.red).accessibilityLabel("required").help("Always present") }
        }
    }

    private func details(_ row: SchemaOutline.Row) -> some View {
        Text(row.details.joined(separator: " · ")).foregroundStyle(.secondary)
    }
}
