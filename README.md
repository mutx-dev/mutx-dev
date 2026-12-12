# MUTX for Mac

**Rehearse the merge.** Two agents’ changes can pass on their own and fail together. MUTX is an open-source Mac app that combines Git worktrees, runs a check against the result and isolates a failing pair. It includes edits that nobody has committed yet.

[Download for Mac](https://mutx.dev/download/macos) · [Try the interactive sample](https://mutx.dev/#sample) · [Release notes and checksums](https://github.com/mutx-dev/mutx-dev/releases/latest)

![The Soundcheck repository in MUTX. Git merged cleanly, but two branches failed the check together.](Site/diagnosis.webp)

## See it in a minute

Install the universal app on macOS 14 or newer. You’ll need Git 2.43 or newer, available from recent Apple Command Line Tools or [Homebrew](https://formulae.brew.sh/formula/git). Drag MUTX into Applications and open it.

1. Choose **Try a sample**. MUTX creates a temporary repository named Soundcheck with four real Git worktrees alongside the base.
2. Press **⌘↩**, review `sh Tests/levels.sh` and choose **Run Check**. The base and each input pass. One branch turns up the vocals. Another turns up the master. Together they push the mix 2 dB over its ceiling.
3. Choose **Review Pair** to see the two changes side by side. Return to **Checks** and open **Alternatives** to test the rest without each member of the pair. Use a passing result to continue with that selection.
4. Add **mix/soft-voice** alongside **mix/vocals** to see a Git conflict. MUTX shows the conflict and stops before running code.

## Install with Homebrew

```sh
brew install --cask mutx-dev/tap/mutx-desktop
```

See the [tap and cask](https://github.com/mutx-dev/homebrew-tap#mutx-for-mac) for trust and upgrade instructions. The separate `mutx` formula installs the legacy CLI.

## Build your workspace

1. Choose **Find my projects…** on first launch or press **⌘L**. Select the folders where you keep code. MUTX groups each repository with its linked worktrees, including detached Codex checkouts and worktrees outside those folders.
2. Optionally install [GitHub CLI](https://cli.github.com/) and run `gh auth login --hostname github.com`. Enable **Include GitHub repositories** to browse the repositories your account can access. Filter by owner, select one or many and pick a destination. Each clone goes in `owner/repository`. Existing folders stay untouched. You can switch to a local project while the batch runs. If a clone fails, it stays selected for a retry.
3. Search by project, path or branch. Pin frequently used projects. Select worktrees in order and choose **Rehearse**. With live refresh on, new repositories and linked worktrees appear automatically. An empty project shows **Waiting for the first commit** until it has something to rehearse.

MUTX skips hidden directories, common build and dependency folders and symbolic links during discovery. You can explicitly add an individual project or a hidden worktree root. Use **File → Manage Workspace** to change folders or disconnect GitHub. Clearing the workspace leaves all files on your Mac.

![A sample workspace in MUTX with linked worktrees grouped under their repositories.](Site/workspace.webp)

## Rehearse a change

You can also drop a local repository into MUTX, open one with **⌘O** or run `open -a MUTX .` inside a checkout. Keep working in Codex, Claude Code, T3 Code or your editor.

| You choose | What MUTX does |
| --- | --- |
| A base and an order | Starts at the committed base. Adds selected local branches, remote-tracking refs or detached worktrees in order. Drag a row to change the order. |
| Which files to include | Takes the tracked files on disk, including staged additions and edits made after staging. Toggle local edits off for a commit alone. Untracked files are opt-in. The base’s own edits are a separate choice. |
| What to inspect | Shows a combined diff and each input’s changes since its merge base. Filter shared paths or inspect a conflict. Shared paths alone don’t imply a conflict. |
| A check you trust | Runs your command on the combined tree in a fresh temporary folder. On failure, optionally checks the base, individual inputs and pairs in order, stopping at the first failure. |
| What to keep | Review a passing alternative, copy a Markdown report or export a binary-capable Git patch relative to the selected base. Applying or committing the patch is up to you. |

With live refresh enabled, MUTX watches selected working folders and local Git references. When an agent edits files during a check, **Changes Since Check** compares the checked tree with the current one. Use **⌘R** to refresh on demand.

## What a result means

A pass belongs to a particular command, set of inputs and Git tree. A failure at the base can mean the environment needs setup. A failure on a pair tells you which combination reproduced the problem. A flaky test or a third input can still matter.

- **Commands run with your Mac permissions.** A temporary folder keeps ordinary build products separate. It is not a sandbox. Commands can access other files, use the network and have side effects. Run trusted code only. Every run, including a comparison, gets a fresh copy.
- **Bring the setup the project needs.** Checks use `/bin/zsh -f -o pipefail` with a minimal environment, standard macOS and Homebrew paths, and a ten-minute limit per run. Git metadata, untracked dependencies, ignored build products and submodule contents are absent. Include setup in your command as needed. Background helpers in the check’s process group are stopped when the command exits.
- **Comparison is bounded.** For up to six inputs, failure isolation takes at most 22 additional runs. The two alternatives each leave one member of a failing pair out, reusing already tested combinations where possible. MUTX won’t label an untested alternative as passing.
- **Local Git has the last word.** Rehearsals use Git’s merge engine, built-in attributes and locally available objects. No fetch, push, checkout or merge into your branches. External merge drivers, clean/smudge filters, Git LFS downloads and custom Git configuration aren’t reproduced. A repository with special tooling may produce a different result in its normal environment. Split indexes and unresolved working trees require commit-only mode.
- **Review before sharing.** Reports include repository and branch names, object IDs, selected paths and check outcomes. The command is optional. Output and file contents stay out of the report. An exported patch contains actual changes, including any new files you selected.

## Local by design

Local projects work offline without a MUTX account. There is no analytics service or background daemon. MUTX stores preferences, selected folders, pins and up to ten recent folder paths on your Mac. Clear recents from **File → Open Recent** or **Settings**. Check commands, output, selections and review history stay in the current repository session. Temporary Git data is cleaned up on close and normal quit. Large repositories and copies across volumes may require additional disk space.

Optional GitHub access uses the signed-in GitHub CLI. While enabled, MUTX requests the [repository list](https://docs.github.com/en/rest/repos/repos#list-repositories-for-the-authenticated-user) when you connect, at launch, on refresh and every 15 minutes while open. It keeps names, visibility and archive status in memory. MUTX contacts GitHub to clone only repositories you select. It doesn’t upload your projects, store a GitHub token or receive your agent conversations.

## Build and contribute

The app is one Swift package. [MUTXCore](Sources/MUTXCore) handles Git, temporary files, diffs and processes. [MUTX](Sources/MUTX) contains the native SwiftUI and AppKit interface. There are no third-party Swift dependencies.

```sh
swift test -j 3 -Xswiftc -warnings-as-errors
Tools/build.sh debug
open dist/debug/MUTX.app --args --sample
```

See [Contributing](CONTRIBUTING.md) for tooling, release verification and site development. [Report an issue](https://github.com/mutx-dev/mutx-dev/issues) with a small reproducible example and remove private project details.

## License

MUTX 2 is open source under the [Apache License 2.0](LICENSE). The site bundles [Geist](Site/fonts/LICENSE.txt) under the SIL Open Font License. Earlier releases keep their original license terms.

## Looking for MUTX 1.x?

The original control plane, dashboard, CLI, SDK and desktop shell are preserved on [legacy/control-plane-1.x](https://github.com/mutx-dev/mutx-dev/tree/legacy/control-plane-1.x). Version 2 is a new Mac application. It has no connection to earlier accounts or services and does not migrate them.

[Trademark policy](TRADEMARKS.md) · [Code of conduct](code_of_conduct.md)
