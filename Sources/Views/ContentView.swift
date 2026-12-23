import SwiftUI

struct ContentView: View {
    @Bindable var runner: FlowRunner

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(runner: runner)
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 360)
        } detail: {
            Group {
                switch runner.pane {
                case .authorization: SequenceDiagram(runner: runner)
                case .tools: ToolsView(flow: runner, runner: runner.tools)
                }
            }
            .frame(minWidth: 480)
            .inspector(isPresented: .constant(true)) {
                Group {
                    switch runner.pane {
                    case .authorization: StepInspector(runner: runner)
                    case .tools: ToolCallInspector(runner: runner.tools)
                    }
                }
                .inspectorColumnWidth(min: 340, ideal: 440, max: 800)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                // Only disabled while Authorization is showing or the tools are being refreshed.
                Picker("View", selection: $runner.pane) {
                    ForEach(Pane.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .disabled(!runner.isComplete)
                .help(runner.isComplete ? "Switch between the flow and the tools" : "Tools are available once the authorization flow has succeeded.")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if runner.pane == .authorization {
                    Button("Next Step", systemImage: "forward.frame") { runner.nextStep() }
                        .labelStyle(.titleAndIcon)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!runner.canAdvance || runner.isComplete)
                        .help("Run one step (⌘↩)")
                    Button("Run All", systemImage: "play") { runner.runToEnd() }
                        .labelStyle(.titleAndIcon)
                        .keyboardShortcut("r")
                        .disabled(!runner.canAdvance)
                        .help("Run until the end or the first problem (⌘R)")
                }
                Button("Stop", systemImage: "stop") {
                    if runner.tools.isRunning { runner.tools.stop() } else { runner.stop() }
                }
                .labelStyle(.titleAndIcon)
                .keyboardShortcut(".")
                .disabled(!runner.isRunning && !runner.tools.isRunning)
                .help("Stop the current request (⌘.)")
                Button("Reset", systemImage: "arrow.counterclockwise") { runner.reset() }
                    .labelStyle(.titleAndIcon)
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(runner.steps.isEmpty)
                    .help("Clear the flow and unlock the settings (⌘⌫)")
            }
        }
    }
}
