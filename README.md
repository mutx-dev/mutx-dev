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

Pick a level and press **Nuke**. Scanning moves nothing. What you can rebuild, download or check out again is deleted for good, so the space comes back at once; everything else you nuke goes to the Trash.

- **Sweep** clears caches, logs, build output and agent worktrees.
- **Deep** also clears simulators, Docker, old Xcode, archives, toolchains, old sessions and screenshots.
- **MOAB** also clears music, movies, downloads, large apps, local models, virtual machine disks, agent `.context` folders and device backups.

One scan serves all three levels, so switching is instant. Everything found is included: turn off a category, or open it to leave out single items. Sweep and Deep skip anything used in the last hour; MOAB doesn't. Deep and MOAB ask once before moving. When the cleanup finishes, **Empty Trash** deletes what it moved to Trash and gives that space back too.

MUTX rechecks each item and skips protected, changed or busy files. The optional [Bollard](https://getbollard.pages.dev/) companion also identifies active project folders. [Install the signed app](docs/guide.md#use-mutx-with-bollard) to use it.

Use **Undo** or **History → Report…** to [put items back](docs/guide.md#recover-an-item) while they’re still in Trash. Files in Trash still occupy space. Shared disk blocks can reduce how much you recover after deletion.

## Set your routine

Cleanup starts in manual mode. Choose **Customize…** during setup or [enable automatic rules and hourly cleanup later](docs/guide.md#set-up-automatic-cleanup). Automatic cleanup never moves your personal files.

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

MUTX for Mac is open source under the [Apache License 2.0](LICENSE). The site bundles a subset of [Mona Sans](Site/fonts/LICENSE.txt) under the SIL Open Font License. See the [trademark policy](TRADEMARKS.md).
