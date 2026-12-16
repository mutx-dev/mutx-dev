# MUTX for Mac guide

[Install MUTX](../README.md#install) · [Cleanup rules and safety](tidy.md) · [Release notes](https://github.com/mutx-dev/mutx-dev/releases/latest)

## First launch

Review the suggested developer folders, then click **Scan my Mac** for a manual cleanup. The scan moves nothing. You can add folders or protect paths later in **Settings → General**.

To set up permissions or automation first, choose **Customize…**. Every permission is optional. Without Full Disk Access, MUTX skips restricted folders. Click **Continue** to choose [automatic rules and hourly cleanup](#set-up-automatic-cleanup), then **Start MUTX**.

## Use MUTX with Bollard

MUTX checks for open files and active processes on its own. [Bollard](https://getbollard.pages.dev/) is an optional companion that also identifies project folders where apps, agents and servers are active. Install the signed app at `/Applications/Bollard.app` and check **Protect active folders with Bollard** during setup or in **Settings → Monitoring**.

With that option on, MUTX blocks cleanup if it can’t verify Bollard or read its activity report. Check the installation or turn off the connection in **Settings → Monitoring**, then press **⌘R** to refresh.

## Choose what to move

Open **Storage** to compare folder sizes and growth over time. **Tools → Coverage** shows which parts of the disk MUTX can explain and which locations it couldn’t read.

In **Cleanup**, choose a level and open a category under **Included** to inspect its items. The buttons below show the actual item count in place of *N*.

| Level | What it covers | How to proceed |
| --- | --- | --- |
| **Sweep** | Disposable tool caches, old logs and temporary files. Personal files and chat history stay in place. | **Nuke N items** moves eligible items to Trash immediately. Use **Review items…** to choose a subset. |
| **Deep** | Adds idle builds, dependencies, finished worktrees and cached web assets from closed browsers. History, cookies and logins stay in place. | Choose **Review N items…**. Your next build, install or page load may take longer. |
| **MOAB** | Adds more generated files, developer caches and idle worktrees. Some rules use shorter idle times for this scan. | Add developer folders for this scan if needed, then choose **Review N items…**. Projects and personal storage have the separate steps below. |

Each review starts with nothing selected. Click the info button beside an item to see why it qualifies. Choose **Always Keep This** to protect its path, or put a `.mutx-keep` file in a folder to protect everything inside. Changing the cleanup level leaves your saved rules and schedule alone.

Select the items you want to move and click **Nuke…**. Check the total before confirming, since filtering keeps earlier selections. MUTX rechecks each item and skips anything protected, changed or busy. If the process scan is incomplete, nothing moves. Use **Tools → Worktrees** to see why MUTX kept a worktree.

## Review whole projects

This step is optional and available only in **MOAB**. It requires Git and [GitHub CLI](https://cli.github.com/) with access to the project.

1. Click **Verify projects on GitHub…** beside the folder picker and select the projects to compare with GitHub.
2. Click **Verify N on GitHub**. MUTX checks local files and Git history, then compares branch and tag IDs with GitHub. Local edits, ignored files, extra worktrees or unverified history keep the project in place. Verification alone moves nothing.
3. Choose **Update preview**, then **Review N items…**. Select each whole project individually and confirm. MUTX verifies it against GitHub again before moving it to Trash.

**Verification creates no backup.** Once the Trash copy is gone, recovering a project from GitHub depends on continued access to the repository and the recorded commit.

## Review personal files

In **MOAB**, open **Apps, files & iCloud…**. These choices stay separate from developer cleanup and never run automatically. Switching tabs clears your selection. Items marked **Suggestion only** stay in place.

- **Files & iCloud** shows large files and collections from 500 MB. Choose eligible local media or installers, or archives and disk images left in Downloads for 90 days. In a mixed collection, use **Review files** to select individual items. Manage Photos libraries in Photos. For iCloud Drive, verify the upload in Finder before choosing **Remove Download**.
- **Copies** suggests pairs by name and size, and from 50 MB by type and exact size under another name. Click **Compare** to read just that pair locally. The checkbox becomes available only if the contents match. Check both paths in Finder. The file identified as the other copy stays in place.
- **Apps** lists idle, user-owned apps that MUTX can verify, alongside suggestions. Select an app bundle and any verified download cache separately. Settings, accounts and saved projects stay in place. Make sure you can reinstall the app.
- **AI & tools** shows where models, virtual disks, agent data and toolchains use space. Manage them in the app that created them. This tab offers suggestions only.

Choose **Review selection…**, read the paths and confirm with **Move to Trash**. Moving media can break projects or playlists even when an identical copy exists. Keep a backup before emptying Trash.

## Recover an item

**Cleanup** opens a report showing moved, kept and failed items. Use **Undo** (⌘Z) after a move, or reopen **Activity → Report…** later. Choose **Put Back** for one item or **Put Back All** for the run while copies are available. **Copy recovery command** gives you a read-only command that lists recovery options.

**Storage** has a separate **Undo move** button. If you dismiss the notice, choose **Undo last move**. Both cover only the last Storage move in the current app session. For an earlier move or after quitting MUTX, look in Finder’s Trash.

**System items** approved for cleanup go to the optional helper’s holding folder. You can put them back until their grace period expires.

**Simulator deletion is permanent.** The rules for unused and unavailable simulators require review. Deleting a device also erases its apps and data without using Trash.

Files in Trash still occupy space. Shared disk blocks can reduce what you recover after deletion. In **Activity → Show chart**, compare **Cleanup estimate** with **Free space**, which reflects changes from every app on the volume.

## Set up automatic cleanup

During setup, turn on **Allow automatic rules** to let agents and the command line run approved rules without asking. On the same screen, enable **Hourly cleanup** to run those rules even when MUTX is closed. Both start off. Finished agent worktrees require a separate opt-in.

Choose how long MUTX keeps files it moves to Trash automatically. The same grace period applies to idle build output. Afterward, MUTX can permanently delete those items. **Until I empty it** leaves Trash alone. Some tools clear their caches permanently without using Trash.

Later, use **Tools → Rules & Automation** to change the rules and **Settings → Access** for the hourly schedule. Scheduled cleanup excludes browser caches, whole projects and the separate **Apps, files & iCloud…** review.

## Command line and agents

The app’s executable is `/Applications/MUTX.app/Contents/MacOS/MUTX`. Run it with `--plan` to preview cleanup, `--explain <path>` to inspect one location or `--recovery` to see recovery options. Add `--json` for structured output. Use `--mcp` to start the local MCP server. See [how tidying works](tidy.md) for automatic runs, approvals and session hooks.

## Local by design

MUTX needs no account and sends no analytics. It measures sizes from file metadata. The disk index, cleanup policy, survey cache and journal live in `~/Library/Application Support/dev.mutx.desktop` in the release app. They include paths, sizes, dates and identifiers. The journal stores no file contents or transcripts.

The cleanup rule for Claude Code transcripts of deleted folders looks for working directory fields in the first 64 KiB of up to three recent transcripts per project. This check can run even with Usage off. Moving transcripts always requires review.

**Tools → Usage** reads local Codex and Claude Code logs for usage estimates only if you enable it. MUTX caches hourly counts, model names and hashed identifiers locally. It never saves or sends messages. See [how API estimates work](api-estimates.md).

**Compare** reads the two selected files in chunks on your Mac. **Apps** reads bundle metadata. [Whole-project verification](#review-whole-projects) checks files locally and contacts GitHub only for projects you choose. It uploads no project files. The [system helper, background indexer and activity monitoring](tidy.md) are optional.
