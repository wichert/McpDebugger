import SwiftUI

struct SettingsSidebar: View {
    @Bindable var runner: FlowRunner

    var body: some View {
        Form {
            Section("MCP server") {
                field("Server URL", text: $runner.config.serverURL, prompt: "https://mcp.example.com/mcp")
                Toggle("Use proxy for localhost", isOn: $runner.config.proxyLocalhost)
                    .help("macOS skips the proxy for servers on this Mac. Turn this on to send those requests through the proxy from System Settings too.")
                Picker("Protocol", selection: $runner.config.version) {
                    ForEach(ProtocolVersion.allCases, id: \.self) { Text($0.rawValue) }
                }
            }
            Section("OAuth client") {
                Picker("Client", selection: $runner.config.registration) {
                    ForEach(RegistrationMode.allCases, id: \.self) { Text($0.rawValue) }
                }
                if runner.config.registration == .preregistered {
                    field("Client ID", text: $runner.config.clientID)
                    Picker("Token auth", selection: $runner.config.authMethod) {
                        ForEach(TokenAuthMethod.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    if runner.config.authMethod != .none {
                        LabeledField("Client secret (not saved)") {
                            SecureField("Client secret", text: $runner.config.clientSecret)
                        }
                    }
                    field("Expected issuer", text: $runner.config.expectedIssuer, prompt: "Not checked")
                        .help("Stops the flow if the MCP server points to another authorization server, before your client secret is sent there.")
                }
                field("Redirect URI", text: $runner.config.redirectURI)
                field("Scope override", text: $runner.config.scopeOverride, prompt: "Chosen by the server")
                Toggle("Ask for offline_access", isOn: $runner.config.offlineAccess)
                    .help("Adds offline_access to the scope if the authorization server lists it, as 2026-07-28 allows. Servers then often issue a refresh token that outlives the login session.")
            }
        }
        .formStyle(.grouped)
        .autocorrectionDisabled()
        .disabled(!runner.steps.isEmpty)
        .safeAreaInset(edge: .bottom) {
            if let hint {
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
    }

    private var hint: String? {
        runner.steps.isEmpty ? runner.config.problem : "Reset the flow to change settings."
    }

    private func field(_ label: String, text: Binding<String>, prompt: String = "") -> some View {
        LabeledField(label) { TextField(label, text: text, prompt: Text(prompt)) }
    }
}

/// A text field with its label above it, because URLs need the full width.
private struct LabeledField<Content: View>: View {
    let label: String
    let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            content.labelsHidden().textFieldStyle(.roundedBorder)
        }
    }
}
