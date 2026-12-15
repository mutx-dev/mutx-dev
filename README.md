# MUTX for Mac

MUTX is a free, open-source storage and cleanup app for Mac. See how much space Xcode, Codex and Claude Code use, then clear old builds, caches and temporary files.

[Download for Mac](https://mutx.dev/download/macos) · [Guide](docs/guide.md) · [How tidying works](docs/tidy.md) · [Release notes and checksums](https://github.com/mutx-dev/mutx-dev/releases/latest)

## Install

Requires **macOS 14 or later** on Apple silicon or Intel. Worktree cleanup requires Git. Open the DMG and drag MUTX to Applications, or use Homebrew.

```sh
brew install --cask mutx-dev/tap/mutx-desktop
```

See the [tap instructions](https://github.com/mutx-dev/homebrew-tap#mutx-for-mac) for trust and upgrades.

## Your first cleanup

Review the suggested developer folders and click **Scan my Mac**. Scanning moves nothing. Open **Storage** to see which folders are growing, or choose a level in **Cleanup**.

- **Sweep** finds disposable caches, logs and temporary files. **Nuke N items** moves eligible items to Trash immediately. Choose **Review items…** first to narrow the list.
- **Deep** adds idle builds, dependencies, finished worktrees and caches from closed browsers. Select what to move and confirm. Browsing history stays in place.
- **MOAB** lets you add folders for one scan and review more generated files and idle worktrees. [Whole projects](docs/guide.md#review-whole-projects) require explicit GitHub verification. [Apps, copies and personal files](docs/guide.md#review-personal-files) have a separate, optional review.

MUTX rechecks each item and skips protected, changed or busy files. The optional [Bollard](https://getbollard.pages.dev/) companion also identifies active project folders. [Install the signed app](docs/guide.md#use-mutx-with-bollard) to use it.

Use **Undo** or **Activity → Report…** to [put items back](docs/guide.md#recover-an-item) while they’re still in Trash. Files in Trash still occupy space. Shared disk blocks can reduce how much you recover after deletion.

## Set your routine

Cleanup starts in manual mode. Choose **Customize…** during setup or [enable automatic rules and hourly cleanup later](docs/guide.md#set-up-automatic-cleanup). Automatic cleanup never moves whole projects or personal media.

Cleanup rules run locally without a MUTX account or an AI model. See [local data and privacy](docs/guide.md#local-by-design), [command line and MCP server](docs/guide.md#command-line-and-agents) and [disk index benchmarks](docs/benchmarks).

## Build

The Swift package has no third-party Swift dependencies. [MUTXCore](Sources/MUTXCore) handles scans, cleanup rules, process activity and recovery. [MUTX](Sources/MUTX) contains the SwiftUI and AppKit interface, the command line and the MCP server.

```sh
swift test -j 3 -Xswiftc -warnings-as-errors
Tools/build.sh debug
open dist/debug/MUTX.app
```

[Contribute](CONTRIBUTING.md) · [Report an issue](https://github.com/mutx-dev/mutx-dev/issues) · [Code of conduct](code_of_conduct.md)

## License

MUTX for Mac is open source under the [Apache License 2.0](LICENSE). The site bundles [Geist](Site/fonts/LICENSE.txt) under the SIL Open Font License. See the [trademark policy](TRADEMARKS.md).
