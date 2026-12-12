# MUTX for Mac

Test changes from several Git branches together, including edits you haven’t committed. MUTX shows the combined diff, runs your check in a temporary folder and helps find two changes that pass on their own and fail together.

[Download for Mac](https://mutx.dev/download/macos) · [Guide](docs/guide.md) · [Release notes and checksums](https://github.com/mutx-dev/mutx-dev/releases/latest)

## Install

Requires **macOS 14 or later** and **Git 2.43 or later**. The signed, notarized app runs on Apple silicon and Intel. Open the DMG and drag MUTX to Applications, or use Homebrew.

```sh
brew install --cask mutx-dev/tap/mutx-desktop
```

See the [tap instructions](https://github.com/mutx-dev/homebrew-tap#mutx-for-mac) for trust and upgrades. The separate `mutx` formula installs the legacy CLI.

## Your first check

1. Press **⌘O** to open one repository or **⌘L** to find projects across your code folders. MUTX groups worktrees with their repository and picks up new ones as you work.
2. Choose a base with **⌘B**. Select the branches or worktrees to test and review the combined changes.
3. Press **⌘↩**, enter a command you trust and run the check. For up to six inputs, enable **Isolate the failure** to test the base, individual inputs and pairs if the combination fails.

**Commands run with your Mac permissions.** They can use the network and change files outside the temporary folder. Read the [guide](docs/guide.md) for what gets copied, how to test alternatives and what results mean.

## How it fits

MUTX works with changes made by you, a teammate or a coding agent. Keep your conversations in T3 Code, Codex or Claude Code. MUTX uses Git to see the changes on disk. It doesn’t launch agents or need an AI account.

Local work runs offline. GitHub is optional. Connect the [GitHub CLI](https://cli.github.com/) to browse repositories and clone only your selections. See [local data and privacy](docs/guide.md#local-by-design).

## Build

One Swift package, two targets, no third-party Swift dependencies. [MUTXCore](Sources/MUTXCore) handles Git, temporary files, diffs and processes. [MUTX](Sources/MUTX) contains the SwiftUI and AppKit interface.

```sh
swift test -j 3 -Xswiftc -warnings-as-errors
Tools/build.sh debug
open dist/debug/MUTX.app
```

[Contribute](CONTRIBUTING.md) · [Report an issue](https://github.com/mutx-dev/mutx-dev/issues) · [Code of conduct](code_of_conduct.md)

## License and earlier versions

MUTX 2 is open source under the [Apache License 2.0](LICENSE). The site bundles [Geist](Site/fonts/LICENSE.txt) under the SIL Open Font License. See the [trademark policy](TRADEMARKS.md).

The original control plane, dashboard, CLI, SDK and desktop shell are preserved on [legacy/control-plane-1.x](https://github.com/mutx-dev/mutx-dev/tree/legacy/control-plane-1.x) under their original terms. Version 2 is a new Mac application and doesn’t migrate previous accounts or services.
