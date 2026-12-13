# MUTX for Mac

Keep a Mac that runs coding agents around the clock tidy, without asking an agent to clean up after itself. MUTX finds what Codex, Claude Code, Cursor, T3 Code and your toolchains leave behind: worktrees whose work already landed, `/tmp` workspaces, test temp folders, caches and logs. It removes them with fixed rules instead of a model. Every action is explained, goes to Trash first and can be undone.

It also tests changes from several Git branches together, including edits you haven't committed, and finds two changes that pass on their own and fail together.

[Download for Mac](https://mutx.dev/download/macos) · [Guide](docs/guide.md) · [How tidying works](docs/tidy.md) · [Release notes and checksums](https://github.com/mutx-dev/mutx-dev/releases/latest)

## Install

Requires **macOS 14 or later** and **Git 2.43 or later**. The signed, notarized app runs on Apple silicon and Intel. Open the DMG and drag MUTX to Applications, or use Homebrew.

```sh
brew install --cask mutx-dev/tap/mutx-desktop
```

See the [tap instructions](https://github.com/mutx-dev/homebrew-tap#mutx-for-mac) for trust and upgrades. The separate `mutx` formula installs the legacy CLI.

## Tidy

On first launch MUTX shows what it found, which permissions help, and which rules may run on their own. Then:

- **Rules, not prompts.** About sixty rules each know one kind of leftover and its evidence, for example a clean agent worktree whose changes are already in `main`, even after a squash merge. The same disk always gives the same plan.
- **Safe by construction.** MUTX skips anything a process has open or uses as its working directory, anything Bollard reports as running, protected paths, iCloud folders and anything changed since it was checked. Work that exists nowhere else, such as uncommitted files, keeps a worktree. Rules that touch history only suggest.
- **Unattended when you want it.** An hourly background job tidies what the automatic rules allow, even with the app closed. Items stay in Trash for a grace period you choose, and Undo works across restarts.
- **For agents too.** `mutx --plan`, `--apply`, `--tidy`, `--explain` and `--undo` print text or `--json`. `MUTX --mcp` offers the same through MCP. A session-end hook can run `mutx --tidy --trigger hook --scope "$PWD"`. Agents may act only on automatic findings or on a plan a person approved.
- **Honest coverage.** **Coverage** shows how much of your disk the rules explain, what they don't and which folders MUTX couldn't read.
- **An index that keeps up.** MUTX walks the disk once, then follows FSEvents. On a busy M4, a first look at 172 GB took 3.2 s, level with gdu, and every look after takes about 40 ms. See the [benchmarks](docs/benchmarks).

MUTX also shows storage by location and, if you turn it on, token usage and estimated API cost from your local Codex and Claude logs. Read [how tidying works](docs/tidy.md) for every rule's safety class and what each check means.

## Rehearse changes

1. Press **⌘O** to open one repository or **⌘L** to find projects across your code folders. MUTX groups worktrees with their repository and picks up new ones as you work.
2. Choose a base with **⌘B**. Select the branches or worktrees to test and review the combined changes.
3. Press **⌘↩**, enter a command you trust and run the check. For up to six inputs, enable **Isolate the failure** to test the base, individual inputs and pairs if the combination fails.

**Commands run with your Mac permissions.** They can use the network and change files outside the temporary folder. Read the [guide](docs/guide.md) for what gets copied, how to test alternatives and what results mean.

## How it fits

[Bollard](https://getbollard.pages.dev/) shows what's running on your Mac. MUTX removes what finished work left behind, and asks Bollard what's still running before it touches anything. Keep your conversations in T3 Code, Codex or Claude Code. MUTX doesn't launch agents or need an AI account.

Everything runs locally and offline. GitHub is optional. Connect the [GitHub CLI](https://cli.github.com/) to browse repositories and clone only your selections. See [local data and privacy](docs/guide.md#local-by-design).

## Build

One Swift package, two targets, no third-party Swift dependencies. [MUTXCore](Sources/MUTXCore) handles Git, rules, scanning, the journal and processes. [MUTX](Sources/MUTX) contains the SwiftUI and AppKit interface, the command line and the MCP server.

```sh
swift test -j 3 -Xswiftc -warnings-as-errors
Tools/build.sh debug
open dist/debug/MUTX.app
```

[Contribute](CONTRIBUTING.md) · [Report an issue](https://github.com/mutx-dev/mutx-dev/issues) · [Code of conduct](code_of_conduct.md)

## License and earlier versions

MUTX 2 is open source under the [Apache License 2.0](LICENSE). The site bundles [Geist](Site/fonts/LICENSE.txt) under the SIL Open Font License. See the [trademark policy](TRADEMARKS.md).

The original control plane, dashboard, CLI, SDK and desktop shell are preserved on [legacy/control-plane-1.x](https://github.com/mutx-dev/mutx-dev/tree/legacy/control-plane-1.x) under their original terms. Version 2 is a new Mac application and doesn't migrate previous accounts or services.
