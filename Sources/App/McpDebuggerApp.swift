import SwiftUI

@main
struct McpDebuggerApp: App {
    @State private var runner = FlowRunner()

    init() {
        // Smart quotes and dashes would break JSON and other text meant for a server.
        for feature in ["QuoteSubstitution", "DashSubstitution", "PeriodSubstitution", "TextReplacement", "SpellingCorrection", "Capitalization"] {
            UserDefaults.standard.set(false, forKey: "NSAutomatic\(feature)Enabled")
        }
    }

    var body: some Scene {
        Window("MCP Debugger", id: "main") {
            ContentView(runner: runner)
        }
        .defaultSize(width: 1320, height: 860)
    }
}
