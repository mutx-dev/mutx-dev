# Tidy: deterministic cleanup for machines that run agents

MUTX keeps a Mac that runs coding agents around the clock tidy without asking an AI to clean up. Rules are code. The same inputs always give the same plan. Nothing spends tokens, and every action can be explained, replayed and undone.

Bollard shows what is running. MUTX removes what running things left behind, using Bollard and its own process census to avoid anything still in use.

## Why

Agents leave work behind in places no single harness owns:

- `mktemp` workspaces in `/private/tmp`, many of them linked Git worktrees (measured here: 62 GiB, growing about 19 GiB a day)
- harness worktrees in `~/.codex/worktrees`, `<repo>/.claude/worktrees`, `~/.cursor/worktrees` and `~/.t3`
- dependency folders such as `node_modules`, `.venv`, `.build` and `target`, repeated in every worktree
- `pytest-of-$USER` base temps, Node's compile cache, Playwright profiles and screenshots
- session logs, transcripts and debug output
- simulators, DeviceSupport, DerivedData and Playwright browser revisions

Each harness cleans only its own data, if it cleans at all. MUTX gives one deterministic view across all of them and reports what it cannot explain.

## Safety model

Every rule declares a **safety class**. The class caps what the rule may do.

| Class | Meaning | Strongest mode |
|---|---|---|
| `regenerable` | Tool-owned scratch or cache that rebuilds itself | automatic |
| `recoverable` | Rebuildable from Git, a registry or a vendor download | automatic, but only if the user turns it on for that rule |
| `irreplaceable` | History, evidence or human work | review |

**Modes:**

- **off:** the rule doesn't run.
- **review:** findings are listed and a person confirms them.
- **automatic:** scheduled runs, the CLI's `--tidy`, MCP `tidy` and hooks act on findings without asking, once the master switch `policy.automatic` is on.

A finding qualifies only if all of these hold:

1. **Owned and local.** It belongs to the current user, is on the data volume, and its path contains no symlinks (`O_NOFOLLOW_ANY`). The scanner never follows mounts, so `devicefs`, network and iCloud-only placeholders (dataless files) don't count.
2. **Not protected:**
   - not on the policy's protected list
   - no `.mutx-keep` file in it or any ancestor
   - not inside an iCloud-synced folder (`~/Desktop`, `~/Documents`, `~/Library/Mobile Documents`)
   - not a Time Machine or Archives folder
   - not a Git-tracked path
3. **Not live.** No process of the user has its working directory or an open file at or under the path, and no Bollard workload runs there. If the census is incomplete, everything counts as live.
4. **Idle.** The newest modification inside the item is older than the rule's idle time.
5. **Rule evidence.** The rule's own test passes. For example, a pytest base temp that isn't the newest three, a worktree that is clean, pushed and landed, or a Playwright revision no install references.

**Acting** re-runs the rule's `revalidate` and the liveness check immediately before each item. It compares the identity fingerprint (device, inode, mtime and ctime in nanoseconds) and refuses on any change.

**Actions by kind:**

- `trash`: Finder Trash, with a persistent receipt.
- `removeWorktree`: for a clean linked worktree. At plan time MUTX records its commit, branch and a hash of `git status`. Just before acting, under a per-repository lock, it recomputes them, and it refuses if anything changed or Git is mid-operation. It then moves the folder to Trash, then Git's record of the worktree, but only if a dry-run prune lists exactly that entry. It never runs a real prune, `git clean` or `--force`. Undo puts the record back, then the folder, then runs `git worktree repair`.
- `pruneWorktrees`: removes admin data only.
- `command`: a short allowlist of vendor commands, such as `xcrun simctl delete <udid>`.

**Grace:** items trashed by automatic runs stay in Trash for `policy.graceHours` (72 by default). After that, MUTX permanently removes only the items it moved itself, matched by identity. Items a person trashed after review stay until the person empties Trash.

**Journal:** `~/Library/Application Support/dev.mutx.desktop/journal.jsonl`, append-only. Undo works across restarts. The journal never stores file contents, commands from repositories or transcripts.

## Surfaces

- **App:** a Tidy section that shows how much space was reclaimed and what is next, plus the rule list with per-rule modes, the worktree census, coverage, and activity with Undo.
- **Menu bar:** free space, reclaimed today, the next run and the last run's result.
- **Schedule:** a LaunchAgent (`SMAppService.agent`) runs `MUTX --tidy --trigger scheduled` hourly, even when the app is closed. It has no UI and makes no network calls.
- **CLI** (bundle executable, symlinked as `mutx` by the user):
  - `--status`, `--plan`, `--apply <plan-id>`, `--tidy`, `--undo <run-id>`, `--protect <path>`, `--explain <path>`
  - `--json` everywhere
  - Exit codes: 0 done, 2 refused or partial, 3 nothing to do, 1 error
- **MCP** (`MUTX --mcp`, stdio):
  - `tidy_status`, `tidy_plan`, `tidy_apply` (automatic findings only, unless a plan id from a person is given)
  - `explain_path`, `protect_path`, `worktrees`
- **Hooks:** a harness can run `mutx --tidy --trigger hook --scope <cwd>` when a session ends. That cleans what the session left behind, deterministically, with no model call.
- **Bollard:** MUTX reads `bollard --json` workload directories, including project roots and every member's working directory. Bollard can read `~/Library/Application Support/dev.mutx.desktop/status.json` to show reclaimable bytes per project.

## Coverage

The Coverage view measures home (one file system, physical blocks, hard links once), `$TMPDIR` and `/private/tmp`. It attributes each large area to the rules whose territory contains it, and counts bytes inside a rule's territory or a storage location as explained. The report gives:

- the explained percentage of the measured bytes
- the largest areas, explained or not, and separately the areas with the most unexplained bytes
- every unreadable folder, cut to area depth, so the percentage never overstates what MUTX knows

Without Full Disk Access the walk never opens folders whose reading would show a privacy prompt: Desktop, Documents, Downloads, iCloud Drive (`Library/Mobile Documents`), `Library/CloudStorage`, other apps' containers, Contacts, Calendars, Reminders and any `.photoslibrary`. They're listed as unreadable instead. Mail, Messages, Safari and similar folders fail without a prompt and are listed the same way.

Some folders macOS denies to every app, such as `$TMPDIR/TemporaryItems`. Granting access can't change them. Storage lists them as not measured (protected by macOS) without marking the whole location incomplete, and Coverage lists them under unreadable and in `systemProtected`.

Storage shows the largest name families in temporary folders, such as `pytest-of-*`, `node-compile-cache`, `archon-*` mktemp workspaces and `claude-<uid>`. **Explain** names the rules whose territory holds a family, closest first, and what the latest survey found there.

## Permissions

Each one is optional. Onboarding shows all of them on one step, with what you lose without each, and reads their state live. Settings → Access shows the same list later.

| Permission | Why | Without it |
|---|---|---|
| Full Disk Access | Coverage can measure all of home, including Desktop, Documents and other apps' data, with no prompt per folder. The hourly LaunchAgent inherits it, so unattended runs never stop at a prompt. | Those folders are skipped and listed as unreadable. Storage and rules work as before. |
| Notifications | Low disk space, fast growth and what a scheduled tidy reclaimed. | Status shows only in the app and menu bar. |
| Background item | The hourly LaunchAgent (`SMAppService.agent`) that runs `MUTX --tidy --trigger scheduled`. macOS lists it under Login Items → Allow in the Background. | Nothing is tidied unless you click Tidy Now or an agent runs `mutx --tidy`. |
| Login item | Opens MUTX at login, so free space and the last tidy stay in the menu bar. | Open MUTX yourself after a restart. |

MUTX detects Full Disk Access by opening files only that permission allows, such as `~/Library/Safari/Bookmarks.plist` and the system `TCC.db`. These fail with `EPERM` and never prompt. Recent macOS versions keep no per-user `TCC.db`, so it isn't used as a probe. When macOS offers to quit and reopen MUTX after the switch is turned on, onboarding resumes at the same step.

Storage and discovery never ask for anything. Storage reads agent folders, `~/Pictures/Screenshots`, build caches and temporary folders. Discovery reads only folder names in conventional code folders and never follows symbolic links. Desktop, Documents and Downloads are read only when you add a folder there yourself.

The deep links are `x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles` for Full Disk Access, `x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=<bundle id>` for notifications, and `SMAppService.openSystemSettingsLoginItems()` for the background and login items.
