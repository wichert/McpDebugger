# MCP Debugger

A Mac app for debugging remote [MCP](https://modelcontextprotocol.io) servers. It runs the OAuth
authorization flow one step at a time, checks every response against the MCP specification, and then lets
you call the server's tools. You see every request and response along the way.

![The authorization flow as a sequence diagram, with the token request and its response next to it](docs/images/flow.png)

Use it when you are building an MCP server, or when a client says no more than "could not connect" and you
want to know why.

## Features

- **See where authorization goes wrong.** Metadata discovery, client registration, login, token exchange and
  the first MCP requests are separate steps in a sequence diagram.
- **Find spec violations.** Each step lists what was checked, and explains what is wrong.
- **Call tools.** Fill in arguments as a form or as JSON, and see results as Markdown, coloured JSON, images
  and audio.
- **Check tool definitions.** Names, descriptions, schemas and hints that make a tool hard to use for a model are
  listed next to the tool.
- **Check structured results** against the tool's output schema, with every difference marked in the output.
- **Repeat any request**, or copy it as a `curl` command.
- **Test token refresh.** The app refreshes access tokens when needed and shows each refresh as its own request.
- **Use your proxy.** The app follows the macOS proxy settings, so you can combine it with tools such as
  Proxyman or Charles.

It supports MCP protocol versions 2026-07-28 and 2025-11-25.

## Install

MCP Debugger needs macOS 26 or later.

1. Download the `.dmg` file of the newest version from the
   [releases page](https://github.com/wichert/McpDebugger/releases).
2. Open it, and drag MCP Debugger to the Applications folder.

The app can [update itself](#updates) after that.

### Build it yourself

You need Xcode 26 or later:

1. Clone this repository.
2. Open `McpDebugger.xcodeproj` in Xcode.
3. Press ⌘R.

Or build it in a terminal:

```bash
xcodebuild -scheme McpDebugger -configuration Release -derivedDataPath build build
```

The app is then at `build/Build/Products/Release/MCP Debugger.app`. You can move it to your Applications folder.

## Getting started

### 1. Enter the server

Fill in the server URL in the sidebar and pick the protocol version. Then choose how the app identifies
itself to the authorization server:

- **Dynamic (DCR)** registers a new client during the flow. You do not have to prepare anything.
- **Pre-registered** uses a client ID you already have, with a client secret if it needs one. Add the redirect
  URI from the sidebar to that client first. By default that is `http://localhost:8765/callback`.

Your settings are remembered, except for the client secret.

### 2. Run the authorization flow

Press **Next Step** (⌘↩) to send one request at a time, or **Run All** (⌘R) to continue until the end or the
first problem. Your default browser opens when it is time to log in. Afterwards the app picks up the flow again.

Click a step in the diagram to see its request, its response and the checks.

If a check fails, the flow stops there. This server returns metadata with the wrong issuer:

![A failed check: the issuer in the metadata is not the expected one](docs/images/failed-check.png)

From here you can:

- Fix the server and press **Retry** to send the request again. This clears all later steps.
- Press **Continue Anyway** to see what happens if a client ignores the problem. This is only
  possible if there is enough information to go on.
- Press **Copy as curl** to repeat the request in a terminal.

To change the settings, press **Reset** (⌘⌫) first.

### 3. Check the tools

Once the flow succeeds, switch to **Tools** at the top of the window. The app checks the definition of every tool.
The number next to a tool says how many problems it has:

![A list of tools with the number of problems next to each, and the warnings for the selected tool](docs/images/tool-checks.png)

Select a tool to read its problems, or point at the number for a summary.

- **Failures** are red. The definition breaks a rule of the MCP specification: a name with characters that are not
  allowed, two tools with the same name, an input schema that is missing or is not for an object, an annotation
  of the wrong type, or an invalid `x-mcp-header`.
- **Warnings** are orange. The definition is allowed, but may be hard to use for a model:
  - **Name:** it only has general words such as `get_data`, looks almost the same as another name, or is written in
    another style than the other names.
  - **Description:** it is missing, shorter than 8 words, or shares at least half of its words with another one.
  - **Arguments:** they have no description, it is not clear which ones are required, or an object does not list its
    properties. A tool without arguments should say so with `additionalProperties: false`.
  - **Hints:** the name suggests that the tool reads or changes something, but `readOnlyHint` or `destructiveHint`
    is not set.

These checks come from [Writing effective tools](https://modelcontextprotocol.info/docs/tutorials/writing-effective-tools/).
The warnings are rules of thumb, so you can have a good reason to ignore one.

### 4. Call tools

Select a tool, fill in its arguments and press **Invoke**.

![A tool with its arguments as a form, its output schema and its result](docs/images/tool-call.png)

**Annotations** lists what the server says about the tool, such as whether it only reads. For a hint that is not set, it
shows what clients assume instead. Annotations are claims by the server, so they may be wrong.

The arguments form is made from the tool's input schema. Switch to **JSON** to write the arguments yourself.

Results are shown the way a client could show them. Choose **Raw** to see exactly what the server sent.

![A result with Markdown, JSON, an image, audio and files](docs/images/tool-result.png)

If the tool has an output schema, the app checks the structured result against it. Every place that does not match is
listed above the result, and marked in the structured content:

![A result with four differences from the output schema, each marked in red next to the value](docs/images/output-mismatch.png)

These failures also count for the number next to the tool, until you call it again.

> [!WARNING]
> Tools really run. If a tool changes or deletes something, so does calling it here, and **Retry** does it again.

## Try it without a server

The repository has a mock MCP server, which needs only Python 3:

```bash
python3 tools/mock_server.py 8900
```

Then use one of these as the server URL:

| Server URL | What it does |
| - | - |
| `http://127.0.0.1:8900/ok/mcp` | Follows the spec |
| `http://127.0.0.1:8900/wrongissuer/mcp` | Returns metadata with a different issuer |
| `http://127.0.0.1:8900/nopkce/mcp` | Does not say that it supports PKCE |
| `http://127.0.0.1:8900/unclear/mcp` | Has tools that are hard to use for a model |
| `http://127.0.0.1:8900/shortlived/mcp` | Issues access tokens that expire after 3 seconds |

There are more scenarios at the top of [`tools/mock_server.py`](tools/mock_server.py). The screenshots on this
page were made with this server.

## Good to know

### Updates

The second time you start the app, it asks if it may check for new versions. You can change your answer in
**Settings** (⌘,), and also choose to install updates without being asked. To check right away, choose
**Check for Updates…** in the MCP Debugger menu.

The app gets updates from the releases page on GitHub, and checks their signature before it installs them. A version that
you built yourself does not update itself.

### Tokens and secrets

- The client secret and tokens are kept in memory only. They are gone when you quit the app.
- The app hides secrets in request headers, but shows them elsewhere, such as in the token request and
  response. Copied `curl` commands contain them too. Be careful when you share those, or a screenshot.

### Proxies

macOS skips the proxy for `localhost` and `127.0.0.1`. Turn on **Use proxy for localhost** to send those requests
through the proxy too. The login page always uses the proxy settings of your browser.

### Refresh tokens

An access token that is about to expire is refreshed before a tool call. If the server rejects a token, the app
refreshes it once and sends the request again.

Turn on **Ask for offline_access** to request that scope if the authorization server lists it. Servers then often
issue a refresh token that outlives the login session.

### Output schemas

Structured results are checked with JSON Schema 2020-12, 2019-09 (without `$recursiveRef`), draft-07 or draft-06.
The `format` keyword is not checked, and schemas on other sites are never fetched.

A result that the tool marks as an error (`isError`) is not checked. If a value fits none of the alternatives in an
`anyOf` or `oneOf`, the app may only say that, without the differences from each alternative.

## Not supported yet

- Tools on servers that need no authorization
- Input that a server asks for during a tool call (elicitation)
- Tasks
- Local servers that use stdio

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to build, test and change the app, and
[CHANGELOG.md](CHANGELOG.md) for what has changed.

## License

Copyright © 2026 Wichert Akkerman

MCP Debugger is free software: you can redistribute it and/or modify it under the terms of the GNU General
Public License as published by the Free Software Foundation, either version 3 of the License, or (at your
option) any later version. It comes without any warranty. See [LICENSE](LICENSE) for the details.

It uses [Sparkle](https://sparkle-project.org) to update itself, which has
[its own license](https://github.com/sparkle-project/Sparkle/blob/2.x/LICENSE).
