# Contributing

Thanks for helping. Please open an issue before a large change. Product decisions
in [CLAUDE.md](CLAUDE.md) need agreement before they change.

## Set up

You need Xcode with the iOS platform, then:

```sh
brew install go xcodegen
./scripts/bootstrap.sh     # builds Tailcat, generates the Xcode project, installs the commit hook
swift build && swift test
```

For a device build, create `Apps/Local.xcconfig` (gitignored) with your
`DEVELOPMENT_TEAM`. Never put a team ID in `project.yml`.

## Never commit personal or network data

- No real names of machines, tailnet names, IP addresses, emails, home folder paths, pairing links or keys.
- Use `you@example.com`, `studio.example.ts.net` and `100.101.102.103`.
- Crop or redact screenshots and logs. The QR code is a credential.
- Commit with your GitHub noreply address.
- The commit hook and CI run `scripts/check-leaks.sh`. To also block your own name or
  hostnames, put one regex per line in `.leak-patterns` (gitignored). The check cannot read images.

## Code

- Start each Swift file with `// SPDX-License-Identifier: Apache-2.0`.
- Swift 5 language mode, macOS 14+, iOS 17+. Apple frameworks and TailcatKit only; no GPL dependencies.
- Never drop encoded video frames. Skip encoding instead.
- New features and bug fixes come with tests (`Tests/`, `Apps/PortholeiOSTests`) where they can be tested. Wire or authentication changes always need tests and an update to [docs/PROTOCOL.md](docs/PROTOCOL.md).
- CI must pass: build and tests, the leak check, the string check, and the fuzz target.
- Contributions are licensed under Apache-2.0.

Report vulnerabilities as described in [SECURITY.md](SECURITY.md), never in an issue or pull request.
