# Contributing

Bug reports and pull requests are welcome.

## Reporting a bug

Say which protocol version and client type you used, and which step went wrong. If you include a request
or response, **remove tokens, client secrets and authorization codes first**. "Copy as curl" puts them in
the command.

If one of the scenarios in `tools/mock_server.py` shows the problem too, mention which one.

## Making changes

You need Xcode 26 or later, Python 3 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

The Xcode project is generated from `project.yml`. After adding, removing or renaming files, or changing
build settings, run this and commit the result:

```bash
xcodegen generate
```

Run the tests with:

```bash
xcodebuild -scheme McpDebugger -destination 'platform=macOS' -derivedDataPath build test
```

The end-to-end tests start `tools/mock_server.py` themselves and run complete flows against it. When you
change how the app handles a server response, add or extend a scenario there and a test in
`Tests/EndToEndTests.swift`.

## Where things are

| Folder | Contents |
| - | - |
| `Sources/App` | App entry point, icon and `Info.plist` |
| `Sources/Flow` | The authorization flow: its state, its requests, and the checks on responses |
| `Sources/OAuth` | OAuth models, metadata discovery, `WWW-Authenticate` parsing |
| `Sources/MCP` | Tools, tool calls, JSON and JSON Schema |
| `Sources/Net` | HTTP client, proxy lookup, callback listener, `curl` export |
| `Sources/Views` | SwiftUI views |
| `Tests` | Unit tests and end-to-end tests |
| `tools` | The mock server and its tools |

## License

Contributions are licensed under the same terms as the project: GPL version 3 or later.
