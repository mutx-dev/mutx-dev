# MUTX for Mac guide

[Install MUTX](../README.md#install) · [Cleanup rules and safety](tidy.md) · [Release notes](https://github.com/mutx-dev/mutx-dev/releases/latest)

## First launch

Review the suggested developer folders, then click **Scan my Mac** for a manual cleanup. The scan moves nothing. You can add folders or protect paths later in **Settings → General**.

To set up permissions or automation first, choose **Customize…**. Every permission is optional. Without Full Disk Access, MUTX skips restricted folders. Click **Continue** to choose [automatic rules and hourly cleanup](#set-up-automatic-cleanup), then **Start MUTX**.

## Use MUTX with Bollard

MUTX checks for open files and active processes on its own. [Bollard](https://getbollard.pages.dev/) is an optional companion that also identifies project folders where apps, agents and servers are active. Install the signed app at `/Applications/Bollard.app` and check **Protect active folders with Bollard** during setup or in **Settings → Monitoring**.

With that option on, MUTX blocks cleanup if it can’t verify Bollard or read its activity report. Check the installation or turn off the connection in **Settings → Monitoring**, then press **⌘R** to refresh.

## Clean up

Pick a level and press **Nuke**. One scan serves all three levels, so switching is instant. The scan itself moves nothing.

| Level | What it clears |
| --- | --- |
| **Sweep** | Caches, logs, build output and agent worktrees that are landed, abandoned or clean. |
| **Deep** | Also simulators, Docker, old Xcode versions, archives, toolchains, old agent sessions and screenshots. |
| **MOAB** | Also music, movies, downloads, large apps, local models, virtual machine disks, agent `.context` folders and device backups. |

Everything found is included. Turn off a category with its switch, or click the category to leave out single items. Music and movies are grouped by folder. Sweep and Deep skip anything used in the last hour; MOAB doesn’t wait.

Sweep moves its items right away. Deep and MOAB ask once. The confirmation names how much of the total is your music, movies, downloads and apps, and how many items Undo can’t bring back. Simulator and Docker commands can delete items directly. Eligible regenerable items can also skip Trash; see [Upgrading to 3.1](#upgrading-to-31).

MUTX rechecks each item just before it acts and skips anything protected, changed, in use or holding uncommitted Git work, along with secrets and local databases. If the process scan is incomplete, nothing moves. To keep a folder out of every cleanup, add it in **Settings → General → Protect a folder…** or put a `.mutx-keep` file inside it. Use **More → Worktrees** to see why MUTX kept a worktree, and **More → Storage** and **More → Coverage** to see where the rest of your space goes.

Possible duplicate files aren’t part of any level: matching names and sizes don’t prove two files are the same.

## Upgrading to 3.1

Eligible regenerable items now skip Trash by default, including in automatic cleanup you already enabled. The upgrade does not turn on automatic cleanup. To send those eligible items to Trash instead, turn on **Keep everything in Trash** in **More → Rules & Automation**. Automatic cleanup can still empty items after the configured grace period. Direct Simulator and Docker cleanup commands cannot be undone.

## Recover an item

When a cleanup finishes, MUTX shows what it cleared. Eligible regenerable items may already have been deleted. Click **Empty Trash** to get the rest of the space back now: it permanently deletes only what that cleanup moved, and only items that haven’t changed since, including the files inside each folder. Nothing else in your Trash is touched.

Until then, use **Undo** (⌘Z) to put back eligible items that are still in Trash, or open **History → Report…** later. Choose **Put Back** for one item or **Put Back All** for the run while the items are still in Trash. **Copy recovery command** gives you a read-only command that lists recovery options.

**Storage** has a separate **Undo move** button. If you dismiss the notice, choose **Undo last move**. Both cover only the last Storage move in the current app session. For an earlier move or after quitting MUTX, look in Finder’s Trash.

**System items** approved for cleanup go to the optional helper’s holding folder. You can put them back until their grace period expires.

**Direct Simulator and Docker cleanup commands are permanent.** Deleting a simulator through its command erases its apps and data without using Trash.

Files in Trash still occupy space. Shared disk blocks can reduce what you recover after deletion. In **History → Show chart**, compare **Cleanup estimate** with **Free space**, which reflects changes from every app on the volume.

## Set up automatic cleanup

During setup, turn on **Allow automatic rules** to let agents and the command line run approved rules without asking. On the same screen, enable **Hourly cleanup** to run those rules even when MUTX is closed. Both start off. Finished agent worktrees require a separate opt-in.

Choose how long MUTX keeps files it moves to Trash automatically. Afterward, MUTX can permanently delete those items. **Until I empty it** leaves Trash alone. Caches, logs, scratch and build output that rebuild themselves skip Trash and are deleted at once, unless you turn on **Keep everything in Trash** in Rules & Automation. Some tools clear their caches permanently without using Trash.

Later, use **More → Rules & Automation** to change the rules and **Settings → Access** for the hourly schedule. Scheduled cleanup never touches browser caches or your personal files.

## Command line and agents

The app’s executable is `/Applications/MUTX.app/Contents/MacOS/MUTX`. Run it with `--plan` to preview cleanup, `--explain <path>` to inspect one location or `--recovery` to see recovery options. Add `--json` for structured output. Use `--mcp` to start the local MCP server. See [how tidying works](tidy.md) for automatic runs, approvals and session hooks.

## Local by design

MUTX needs no account and sends no analytics. It measures sizes from file metadata. The disk index, cleanup policy, survey cache and journal live in `~/Library/Application Support/dev.mutx.desktop` in the release app. They include paths, sizes, dates and identifiers. The journal stores no file contents or transcripts.

The cleanup rule for Claude Code transcripts of deleted folders looks for working directory fields in the first 64 KiB of up to three recent transcripts per project. This check can run even with Usage off. Moving transcripts always requires review.

**More → Usage** reads local Codex and Claude Code logs for usage estimates only if you enable it. MUTX caches hourly counts, model names and hashed identifiers locally. It never saves or sends messages. See [how API estimates work](api-estimates.md).

Apps are measured from bundle metadata. The [system helper, background indexer and activity monitoring](tidy.md) are optional.
