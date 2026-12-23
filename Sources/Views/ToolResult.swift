import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Shows each part of a tool result in the way that suits it.
struct ToolResultView: View {
    let result: ToolResult

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(result.content.enumerated()), id: \.offset) { _, block in ContentBlock(block: block) }
            if let structured = result.structured {
                Text("Structured content").font(.callout).foregroundStyle(.secondary)
                CodeBlock(structured, remarks: Dictionary(grouping: result.mismatches, by: \.location).mapValues { $0.map(\.remark) })
            }
            if result.content.isEmpty, result.structured == nil {
                Text("The result is empty.").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ContentBlock: View {
    let block: JSONValue

    var body: some View {
        switch block["type"]?.string {
        case "text":
            if let text = block["text"]?.string { FormattedText(text: text) } else { CodeBlock(block) }
        case "image", "audio":
            MediaView(base64: block["data"]?.string ?? "", mimeType: block["mimeType"]?.string, name: block["type"]?.string ?? "file")
        case "resource_link":
            ResourceHeader(resource: block)
        case "resource":
            VStack(alignment: .leading, spacing: 6) {
                let resource = block["resource"] ?? .null
                ResourceHeader(resource: resource)
                if let text = resource["text"]?.string {
                    FormattedText(text: text, isMarkdown: resource["mimeType"]?.string?.hasPrefix("text/markdown") ?? false)
                } else if let blob = resource["blob"]?.string {
                    MediaView(base64: blob, mimeType: resource["mimeType"]?.string,
                              name: resource["uri"]?.string?.split(separator: "/").last.map(String.init) ?? "file")
                }
            }
        default:
            CodeBlock(block)
        }
    }
}

private struct ResourceHeader: View {
    let resource: JSONValue

    var body: some View {
        Label {
            VStack(alignment: .leading) {
                if let name = resource["title"]?.string ?? resource["name"]?.string { Text(name) }
                Text(resource["uri"]?.string ?? "No URI").font(.callout.monospaced()).foregroundStyle(.secondary)
                if let description = resource["description"]?.string { Text(description).font(.callout) }
            }
            .textSelection(.enabled)
        } icon: {
            Image(systemName: "doc")
        }
    }
}

/// Coloured JSON if the text is a JSON object or list, otherwise Markdown or plain text.
private struct FormattedText: View {
    let text: String
    var isMarkdown = true

    var body: some View {
        if let json = JSONValue(parsing: text), json.members != nil || json.array != nil {
            CodeBlock(json)
        } else if isMarkdown {
            MarkdownText(text)
        } else {
            CodeBlock(text)
        }
    }
}

/// An image, a sound, or any other file.
private struct MediaView: View {
    private enum Media {
        case image(NSImage), audio(AVAudioPlayer), other
    }

    let base64: String
    let mimeType: String?
    let name: String
    @State private var data: Data?
    @State private var media = Media.other

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .image(let image) = media {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: min(image.size.width, 600), maxHeight: min(image.size.height, 400), alignment: .leading)
                    .accessibilityLabel("Image from the tool")
            }
            HStack {
                if case .audio(let player) = media {
                    Button("Play", systemImage: "play.fill") {
                        player.currentTime = 0
                        player.play()
                    }
                    Button("Stop", systemImage: "stop.fill") { player.stop() }
                }
                if let data { Button("Save…", systemImage: "square.and.arrow.down") { save(data) } }
                Text(summary).font(.callout).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: load)
        .onDisappear { if case .audio(let player) = media { player.stop() } }
    }

    private var summary: String {
        let type = mimeType ?? "unknown type"
        return data.map { "\(type), \($0.count.formatted(.byteCount(style: .file)))" } ?? "\(type), not valid base64"
    }

    private func load() {
        guard data == nil, let decoded = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !decoded.isEmpty else { return }
        data = decoded
        if mimeType?.hasPrefix("audio/") == true, let player = try? AVAudioPlayer(data: decoded) {
            media = .audio(player)
        } else if mimeType?.hasPrefix("image/") == true, let image = NSImage(data: decoded) {
            media = .image(image)
        }
    }

    private func save(_ data: Data) {
        let panel = NSSavePanel()
        let type = mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
        panel.nameFieldStringValue = name.contains(".") ? name : "\(name).\(type ?? "bin")"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url) } catch { NSAlert(error: error).runModal() }
    }
}
