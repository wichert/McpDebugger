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

### GitHub Actions

Every action is locked to a commit in `.github/workflows/actions.lock`. After adding or updating an action in a
workflow, update that file with [gh-actions-lock](https://github.com/github/gh-actions-lock) and commit the result:

```bash
gh actions-lock
```

A check on the pull request fails if the file is not up to date.

### Pull request titles

Pull requests are squash-merged, and their title becomes the commit message. The changelog and the next version number
are made from those, so titles have to follow [Conventional Commits](https://www.conventionalcommits.org/):

| Title | Effect |
| - | - |
| `feat: Show tool icons` | New minor version, listed under Features |
| `fix: Handle empty scopes` | New patch version, listed under Bug Fixes |
| `feat!: Drop support for protocol version 2025-11-25` | New major version, or minor version before 1.0 |
| `docs: …`, `test: …`, `refactor: …`, `ci: …`, `chore: …` | No release, not in the changelog |

A check on the pull request tells you if the title is not right. Commits that are pushed straight to `main` are not
checked, and are missing from the changelog if they do not follow this format.

## Making a release

1. Every change on `main` with a `feat` or `fix` updates the pull request `chore(main): release X.Y.Z`. It has the new
   version number, in `Config/Version.xcconfig`, and the changelog.
2. Squash-merge that pull request. This tags the version and makes a draft release. The dmg is then built, signed,
   notarized and added to the draft, together with the update feed `appcast.xml`. This takes a while.
3. Wait until "(dmg not ready)" is gone from the title of the
   [draft release](https://github.com/wichert/McpDebugger/releases). Check the dmg and publish the release. Installed
   apps find the update from then on.

> [!IMPORTANT]
> Published releases are immutable: the dmg and the tag can not be added, replaced or removed. Fix mistakes with a new
> version.

The update shows the release notes as they were when the feed was made. Changing them in the draft does not change the
feed, which is signed.

If building the dmg fails, the release stays a draft. Rerun the failed job if it was a temporary problem, such as a
notarization timeout. Otherwise delete the draft and merge a fix, which gives a new version.

To build a signed dmg on your own Mac, without notarizing it, run `tools/build_dmg.sh`. Set `SIGN_IDENTITY` to use your
own Developer ID certificate.

### The dmg window

`tools/dmg` has the background of the dmg window, and a `DS_Store` file with its size and the positions of the icons. To
change them, edit `background.svg` or the numbers in `make_layout.py`, eject any mounted MCP Debugger dmg, and run:

```bash
tools/dmg/make_layout.py
```

This needs `uv` and `librsvg`, which are both in Homebrew. Commit the files it makes: the release build only copies
them.

### Update signing key

The app updates itself with [Sparkle](https://sparkle-project.org). The feed and the dmg are signed with a key of our
own, next to the Developer ID signature of the dmg. The public half is `UPDATE_PUBLIC_KEY` in `project.yml`, and the
private half is the secret `SPARKLE_PRIVATE_KEY`. Building a dmg fails without the first, and making the feed fails if
they do not belong together.

To make the key, build the app once and run:

```bash
build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account McpDebugger
```

This keeps the private key in your login keychain and prints the public key. Put that in `project.yml` and run
`xcodegen generate`. Then store the private key in GitHub:

```bash
build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account McpDebugger -x sparkle.key
gh secret set SPARKLE_PRIVATE_KEY --env release < sparkle.key
rm sparkle.key
```

> [!IMPORTANT]
> Keep a backup of the private key. GitHub does not show secrets again, and installed apps do not trust a feed that is
> signed with another key right away.

### Repository settings

Releases need these settings in GitHub:

- **General → Pull Requests:** only allow squash merging, with the pull request title as the default message.
- **General → Releases:** enable release immutability.

They also need an environment called `release`, under **Environments**. Only allow the `main` branch to deploy to it, so
that workflows on other branches cannot read the secrets. Add these as environment secrets, not as repository
secrets:

| Secret | Value |
| - | - |
| `DEVELOPER_ID_P12` | Developer ID Application certificate with its private key, as a base64-encoded `.p12` file |
| `DEVELOPER_ID_P12_PASSWORD` | Password of the `.p12` file |
| `NOTARY_KEY` | Contents of the `.p8` file of an App Store Connect team API key with the Developer role |
| `NOTARY_KEY_ID` | ID of that key |
| `NOTARY_ISSUER_ID` | Issuer ID of the App Store Connect team |
| `SPARKLE_PRIVATE_KEY` | Private half of the [update signing key](#update-signing-key) |
| `RELEASE_PLEASE_TOKEN` | [Token](#release-token) that makes the release pull request, the tag and the draft release |

### Release token

release-please uses a personal access token, because checks on pull requests that were made with the token of a workflow
[only run after approval](https://docs.github.com/en/actions/concepts/security/github_token). Make a
[fine-grained token](https://github.com/settings/personal-access-tokens/new) with access to only this repository, and
these repository permissions:

- **Contents:** read and write
- **Issues:** read and write, for the labels on the pull request
- **Pull requests:** read and write

Then store it in GitHub. This asks for the token:

```bash
gh secret set RELEASE_PLEASE_TOKEN --env release
```

When the token expires, "Update release pull request" fails after every merge. Make a new token, store it the same way
and rerun the failed job.

## Where things are

| Folder | Contents |
| - | - |
| `Config` | The version number |
| `Sources/App` | App entry point, updates, icon and `Info.plist` |
| `Sources/Flow` | The authorization flow: its state, its requests, and the checks on responses |
| `Sources/OAuth` | OAuth models, metadata discovery, `WWW-Authenticate` parsing |
| `Sources/MCP` | Tools, tool calls, JSON and JSON Schema |
| `Sources/Net` | HTTP client, proxy lookup, callback listener, `curl` export |
| `Sources/Views` | SwiftUI views |
| `Tests` | Unit tests and end-to-end tests |
| `tools` | The mock server and its tools, and the scripts that build the dmg and the update feed |

## License

Contributions are licensed under the same terms as the project: GPL version 3 or later.
