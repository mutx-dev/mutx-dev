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
5. **Rule evidence.** The rule's own test passes. For example, a pytest base temp that isn't the newest three, a clean agent worktree whose changes landed, or a Playwright revision no install references.

**Acting** re-runs the rule's `revalidate` and the liveness check immediately before each item. It compares the identity fingerprint (device, inode, mtime and ctime in nanoseconds) and refuses on any change.

**Actions by kind:**

- `trash`: Finder Trash, with a persistent receipt.
- `removeWorktree`: for a clean linked worktree. At plan time MUTX records its commit, branch and a hash of `git status`. Just before acting, under a per-repository lock, it recomputes them, and it refuses if anything changed or Git is mid-operation. It then moves the folder to Trash, then Git's record of the worktree, but only if a dry-run prune lists exactly that entry. It never runs a real prune, `git clean` or `--force`. Undo puts the record back, then the folder, then runs `git worktree repair`.
- `pruneWorktrees`: removes admin data only.
- `command`: a short allowlist of vendor commands, such as `xcrun simctl delete <udid>`.

**Agent worktrees.** Removal loses only what exists nowhere else, so MUTX keeps a worktree only for that:

- uncommitted or untracked files, hidden edits, a paused Git operation, nested repositories, unpushed submodules
- ignored files it can't rebuild, such as `.env` or notes. Dependency and build output, and ignored entries that hold nothing but symbolic links (agents link `.context` and `node_modules` to the main checkout), lose nothing.
- a lock, a process using it, an active T3 thread or a protection
- unpushed commits only when the repository itself is in a temporary folder. Otherwise the commits stay on their branch, and the executor pins a detached HEAD under `refs/mutx/` before removal.

Landed worktrees qualify after 24 idle hours and the rest after a week, or after 48 hours in a temporary folder, where macOS starts deleting files untouched for three days. Both rules are `recoverable`, so they run automatically only once the person turns them on.

**New rules:** a rule an update adds that is `regenerable` joins automatic tidying when the master switch is on, and the app names it. Any other new rule suggests until the person chooses.

**Grace:** items trashed by automatic runs stay in Trash for `policy.graceHours` (72 by default). After that, MUTX permanently removes only the items it moved itself, matched by identity. Items a person trashed after review stay until the person empties Trash.

**Corrections:** MUTX learns from the person without a model. Putting back an item a rule removed (Undo, `mutx --undo`), or protecting a path a rule found in the last survey, records a correction for that rule in `policy.json` under `corrections`, with the item, its scope and the date. The scope is the item's folder, or for worktree removals the repository (its common Git directory). Corrections only ever make a rule ask first:

- A rule never again acts on its own on an item the person put back. The item appears for review with "You restored this on <date>".
- A rule with corrections of two or more items in one scope asks first everywhere in that scope; its mode elsewhere is unchanged, and the app says why when it happens.
- Moving a put-back item to Trash again with Redo takes its correction back.

`--explain` and MCP `explain_path` list the corrections at, around or beside a path, and `--status` and `status.json` (`demotedScopes`) count the scopes where a rule asks first. `mutx --forget-corrections [rule]` or **Forget Corrections** on a rule clears them. Agents can't: MCP has no tool for it. An entry this build can't read is skipped rather than failing the policy file.

**Journal:** `~/Library/Application Support/dev.mutx.desktop/journal.jsonl`, append-only. Undo works across restarts. The journal never stores file contents, commands from repositories or transcripts.

**Survey cache:** a survey keeps what it measured in `survey-cache.plist` beside the journal: tree sizes and dates, folder listings and per-worktree Git results, each with the folders it depends on. The next survey replays FSEvents from the saved event id and measures again only what changed below those folders. Lost or wrapped event history, another volume's history, an event id from the future or a cache over a day old starts over. It holds paths, sizes, dates, file identities and Git-derived names and counts, never file contents. Only finding reads it. Acting checks every item from scratch.

**Snapshot:** a survey of every shipped rule is saved to `survey.json`. The app shows it at launch, marked "Updating…" until the new survey finishes, and `mutx --plan --cached` plans from it at once. A plan is as old as its survey, so one from a survey over an hour old can't be applied.

## Surfaces

- **App:** a Tidy section that shows how much space was reclaimed and what is next, plus the rule list with per-rule modes, the worktree census, coverage, and activity with Undo. The app surveys when it comes to the front or the menu bar panel opens, at most once per monitoring interval. In the background it surveys nothing and only rereads the journal for notices, so a closed window costs no CPU; the LaunchAgent keeps `status.json` current.
- **Menu bar:** free space, reclaimed today, the next run and the last run's result.
- **Schedule:** a LaunchAgent (`SMAppService.agent`) runs `MUTX --tidy --trigger scheduled` hourly, even when the app is closed. It has no UI and makes no network calls.
- **CLI** (bundle executable, symlinked as `mutx` by the user):
  - `--status`, `--plan [--cached]`, `--apply <plan-id>`, `--tidy`, `--undo <run-id>`, `--protect <path>`, `--explain <path>`, `--forget-corrections [rule]`, `--rules`, `--worktrees`, `--coverage`, `--usage`, `--hook-snippet claude|codex`
  - `--json` everywhere
  - Exit codes: 0 done, 2 refused or partial, 3 nothing to do, 1 error
- **MCP** (`MUTX --mcp`, stdio):
  - `tidy_status`, `tidy_plan`, `tidy_apply` (automatic findings only, unless a plan id from a person is given)
  - `explain_path`, `protect_path`, `list_rules`, `worktrees`, `usage_summary`
- **Hooks:** a harness can run `mutx --tidy --trigger hook --scope <cwd>` when a session ends. That cleans what the session left behind, deterministically, with no model call.
- **Bollard:** MUTX reads `bollard --json` workload directories, including project roots and every member's working directory. Bollard can read `~/Library/Application Support/dev.mutx.desktop/status.json` to show reclaimable bytes per project.

## Coverage

The Coverage view measures home (one file system, physical blocks, hard links once), `$TMPDIR` and `/private/tmp`. It attributes each large area to the rules whose territory contains it, and counts bytes inside a rule's territory or a storage location as explained. Bytes inside a Git checkout (a folder with a `.git` folder or file) or a bare repository (`HEAD`, `objects` and `refs`) that no rule explains count as **known project work**: MUTX understands them as a person's work but has no rule to act on them. Dependency and build folders inside checkouts stay with their rules. A walk root is never a checkout itself, so a dotfiles repository in home doesn't claim all of home. The report gives:

- the percentage explained by rules and, apart from it, the percentage that is known project work
- the largest areas, explained or not, and separately the areas with the most bytes neither accounts for
- every unreadable folder, cut to area depth, so the percentage never overstates what MUTX knows

Without Full Disk Access the walk never opens folders whose reading would show a privacy prompt: Desktop, Documents, Downloads, iCloud Drive (`Library/Mobile Documents`), `Library/CloudStorage`, other apps' containers, Contacts, Calendars, Reminders and any `.photoslibrary`. They're listed as unreadable instead. Mail, Messages, Safari and similar folders fail without a prompt and are listed the same way.

Some folders macOS denies to every app, such as `$TMPDIR/TemporaryItems`. Granting access can't change them. Storage lists them as not measured (protected by macOS) without marking the whole location incomplete, and Coverage lists them under unreadable and in `systemProtected`.

`mutx --coverage [--json]` prints the same report. It reads metadata only.

Rules that explain without acting (`.report` findings) list what they keep with its size: `local-models` (LM Studio, Ollama, Hugging Face, PyTorch, Whisper), `vm-disks` (Claude's VM bundle, OrbStack, Colima, Lima, Tart), `installed-toolchains` (rustup toolchains other than the default, uv, pipx, pnpm, Go modules, editor extensions, agent runtimes) and `agent-app-data` (agent histories and app profiles). Each names the vendor's own way to shrink it. Reports never count toward pending bytes. `app-caches` (browser-engine and compiler caches of agent and editor apps, a week idle with the app closed), `download-caches` (pip, Bun, Deno, Yarn, CocoaPods, Cargo, Gradle and app update downloads, a month idle) and `agent-app-logs` (the Codex and Claude apps' logs) act.

### Temporary folders on macOS

Verified on macOS 27.2.1 (26B131) on 2026-12-12:

- **Daily, `/private/tmp`:** `/System/Library/LaunchDaemons/com.apple.tmp_cleaner.plist` runs `/usr/libexec/tmp_cleaner` every day in the midnight hour (`StartCalendarInterval` `Hour 0`). The script deletes, on the local volume, every regular file under `/tmp` whose access, modification and change times are all more than three days old, then every empty folder older than three days. Only X11 lock files and quota files are exempt. A checkout there loses single files nobody opened for three days, even while it's in use. `launchctl print system/com.apple.tmp_cleaner` showed three runs in three days of uptime. `/etc/periodic`, where `110.clean-tmps` used to do this, no longer exists.
- **Daily, `$TMPDIR`:** `/System/Library/LaunchDaemons/com.apple.bsd.dirhelper.plist` runs `/usr/libexec/dirhelper` at 03:35 with `CLEAN_FILES_OLDER_THAN_DAYS=3`. The binary's strings name `/var/folders/`, `/tmp/` and "Cleaning %s older than %ld days". `man dirhelper` describes only folder creation, so the exact selection is inferred, not documented.
- **At startup:** dirhelper also has a `-machineBoot` mode ("Cleanup At Startup"). After a restart at 15:56, nothing in `/private/tmp` or `$TMPDIR` was created before 15:59, while `$TMPDIR/../C` (compiler and app caches) kept entries from 2025. Both temporary folders are emptied on restart; `C` survives.

So the worktree report adds the keep reason `volatile` to kept worktrees in `/private/tmp` or `$TMPDIR` with uncommitted or untracked files, or with unpushed commits when their repository is there too, for example "In /private/tmp: uncommitted work is lost when macOS clears it". It only flags them; MUTX never moves work out of a temporary folder.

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
