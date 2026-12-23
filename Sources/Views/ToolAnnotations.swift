import SwiftUI

/// Lists the annotations of a tool, and what clients assume for the hints that are missing.
struct ToolAnnotationsView: View {
    let tool: Tool
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let annotations = tool.annotations, annotations.members == nil, annotations != .null {
                    Label("The annotations should be an object, not \(annotations.typeName).", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                table
                    .padding(10)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            }
            .font(.callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
        } label: {
            Text("Annotations").font(.headline).help("These come from the server and may be wrong.")
        }
    }

    private var table: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                Text("Name")
                Text("Value")
                Text("Meaning").frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(.secondary)
            ForEach(Array(tool.annotationList.enumerated()), id: \.offset) { _, annotation in
                Divider()
                GridRow {
                    Text(annotation.name).font(.callout.monospaced().weight(.medium))
                    value(annotation)
                    Text(annotation.meaning ?? "Not in the MCP specification")
                        .foregroundStyle(annotation.isInvalid ? AnyShapeStyle(.orange)
                            : annotation.value == nil || annotation.meaning == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                }
            }
        }
    }

    @ViewBuilder private func value(_ annotation: ToolAnnotation) -> some View {
        if let value = annotation.value {
            // With quotes if a string is wrong here, because "true" would look right without them.
            Text(annotation.isInvalid ? value.displayText : value.string ?? value.displayText).font(.callout.monospaced())
        } else {
            Text("not set").italic().foregroundStyle(.secondary)
                .help("The meaning is what clients assume without this hint.")
        }
    }
}
