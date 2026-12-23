# Changelog

This project uses [Semantic Versioning](https://semver.org/). New versions are added by
[release-please](https://github.com/googleapis/release-please), from the titles of merged pull requests.

## [0.3.0](https://github.com/wichert/McpDebugger/compare/v0.2.0...v0.3.0) (2026-12-23)


### Features

* Give the dmg window a background and a fitting size ([#9](https://github.com/wichert/McpDebugger/issues/9)) ([1fb45b6](https://github.com/wichert/McpDebugger/commit/1fb45b68ae0f8e9dbbe78bc93eba89da648904af))
* Name the app MCP Debugger ([#10](https://github.com/wichert/McpDebugger/issues/10)) ([5fdc0d9](https://github.com/wichert/McpDebugger/commit/5fdc0d94780a531332485c254009d1d0ab5dab9d))

## [0.2.0](https://github.com/wichert/McpDebugger/compare/v0.1.0...v0.2.0) (2026-12-23)


### Features

* Update the app automatically ([#4](https://github.com/wichert/McpDebugger/issues/4)) ([de7ad31](https://github.com/wichert/McpDebugger/commit/de7ad319a0e60990bbb47fe9690ff419664360df))

## 0.1.0 (2026-12-23)


### Features

* Provide a signed dmg for each release ([#1](https://github.com/wichert/McpDebugger/issues/1)) ([7c00a37](https://github.com/wichert/McpDebugger/commit/7c00a37edba6e6bd61a37f03e0fc33292bfdf179))

## [Unreleased]

First version, numbered 0.1.0 in the app.

### Added

- Step-by-step OAuth flow for MCP servers, with checks on every response
- MCP protocol versions 2026-07-28 and 2025-11-25
- Dynamic client registration and pre-registered clients
- Token refresh, and an option to ask for `offline_access`
- Tool list and tool calls, with arguments as a form or as JSON
- Tool annotations, with what clients assume for hints that are not set
- Checks on tool definitions, with failures and warnings next to each tool
- Validation of structured results against the tool's output schema, with every mismatch marked in the output
- Retry any request, or copy it as a `curl` command
- Mock MCP server for trying out the app and for the tests
