import SwiftUI

/// Shows Markdown from a server. Line breaks are kept, so plain text stays readable too.
/// Remote images are not loaded, and only web links can be clicked.
struct MarkdownText: View {
    private let blocks: [MarkdownBlock]

    init(_ text: String) { blocks = MarkdownBlock.parse(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if block.indent > 0 {
                        Text(block.marker).monospacedDigit().frame(minWidth: 16, alignment: .trailing)
                            .padding(.leading, CGFloat(block.indent - 1) * 18)
                    }
                    content(block)
                }
                .padding(.leading, block.quoted ? 10 : 0)
                .overlay(alignment: .leading) { if block.quoted { Rectangle().fill(.tertiary).frame(width: 3) } }
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private func content(_ block: MarkdownBlock) -> some View {
        switch block.kind {
        case .paragraph: Text(block.text)
        case .heading(let level): Text(block.text).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
        case .code: CodeBlock(String(block.text.characters).trimmingCharacters(in: .newlines))
        case .rule: Divider()
        case .table(let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(cell).fontWeight(index == 0 ? .semibold : .regular) }
                    }
                    if index == 0 { Divider() }
                }
            }
        }
    }
}

struct MarkdownBlock: Equatable {
    enum Kind: Equatable {
        case paragraph, code, rule
        case heading(Int)
        /// The first row is the header.
        case table([[AttributedString]])
    }

    var kind = Kind.paragraph
    var text = AttributedString()
    var indent = 0
    var marker = ""
    var quoted = false

    static func parse(_ source: String) -> [MarkdownBlock] {
        let limit = JSONValue.displayLimit
        let cut = source.utf8.count > limit && source.count > limit
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: cut ? String(source.prefix(limit)) : source, options: options) else {
            return [MarkdownBlock(text: AttributedString(source.prefix(limit)))]
        }
        var blocks: [MarkdownBlock] = []
        var previous: Int?
        var row: Int?
        var cell: Int?
        var seenItems: Set<Int> = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let table = components.first { if case .table = $0.kind { true } else { false } }
            let identity = (table ?? components.first)?.identity
            if identity != previous || blocks.isEmpty {
                var block = MarkdownBlock(components)
                if table != nil { block.kind = .table([]) }
                // Only the first paragraph of a list item gets the bullet.
                if let item = components.first(where: { if case .listItem = $0.kind { true } else { false } }),
                   !seenItems.insert(item.identity).inserted { block.marker = "" }
                blocks.append(block)
                previous = identity
                (row, cell) = (nil, nil)
            }
            let text = clean(AttributedString(parsed[run.range]))
            guard table != nil, case .table(var rows) = blocks[blocks.count - 1].kind, components.count > 1 else {
                blocks[blocks.count - 1].text += text
                continue
            }
            if components[1].identity != row { rows.append([]) }
            // Empty cells have no text, so they are filled in up to this column.
            if components[1].identity != row || components[0].identity != cell {
                if case .tableCell(let column) = components[0].kind { while rows[rows.count - 1].count <= column { rows[rows.count - 1].append("") } }
            }
            (row, cell) = (components[1].identity, components[0].identity)
            rows[rows.count - 1][rows[rows.count - 1].count - 1] += text
            blocks[blocks.count - 1].kind = .table(rows)
        }
        if cut { blocks.append(MarkdownBlock(text: "… (shortened for display)")) }
        return blocks
    }

    private static func clean(_ run: AttributedString) -> AttributedString {
        var text = run
        if text.inlinePresentationIntent?.contains(.softBreak) == true { text = "\n" }
        if let link = text.link, link.scheme != "https", link.scheme != "http" { text.link = nil }
        text.imageURL = nil
        text.presentationIntent = nil
        return text
    }
}

private extension MarkdownBlock {
    /// Components go from the innermost block outwards.
    init(_ components: [PresentationIntent.IntentType]) {
        var ordinal: Int?
        for component in components {
            switch component.kind {
            case .header(let level): kind = .heading(level)
            case .codeBlock: kind = .code
            case .thematicBreak: kind = .rule
            case .blockQuote: quoted = true
            case .listItem(let number): if ordinal == nil { ordinal = number }
            case .orderedList, .unorderedList:
                indent += 1
                if marker.isEmpty, let ordinal { marker = component.kind == .orderedList ? "\(ordinal)." : "•" }
            default: break
            }
        }
    }
}
