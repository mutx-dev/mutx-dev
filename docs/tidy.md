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
3. **Not live.** No process of the user has its working directory or an open file at or under the path, and no Bollard workload runs there. If the census is incomplete, everything counts as live. Rules that wait for a program by name also see tools that run under an interpreter: the census names `node`, `python`, `ruby`, `perl`, `bun`, `deno` and `java` processes by their script or main class as well, without a script extension or version suffix. So `yarn.js` counts as `yarn`, `pip3.12` and `python -m pip` as `pip`, and a Gradle daemon (`java … GradleDaemon`) as `GradleDaemon`.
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

**Dependencies and build output.** Two rules share one walk of the project folders and the same evidence for every folder. Git ignores it and tracks nothing inside it. Git tracks the manifest beside it (`package.json`, `Package.swift`, `Cargo.toml`, …). Where the kind has lockfiles, one pins what an install would restore. No process works anywhere in the checkout or in a worktree that links to the folder. The checkout has no edit, index change or untracked file newer than the rule's idle time. For build output, MUTX read the whole tree, so its newest write counts as activity.

- `idle-dependencies` (`recoverable`, two weeks): `node_modules`, `.venv`, `venv` and `Pods`. Restoring them takes a lockfile install (`npm ci`, `uv sync`, `pod install`), which the finding names. Packages installed by hand don't come back.
- `idle-build-outputs` (`regenerable`, 72 hours): `.build`, `target`, `DerivedData` inside a checkout, `.next`, `.turbo`, `.nuxt`, `.svelte-kit`, `.parcel-cache` and `.gradle`. The build command people already run recreates them with no extra step, so they're tidied automatically. 72 hours outlasts a weekend away (Friday evening to Monday morning is about 63 hours), so returning to a checkout doesn't start with a full rebuild, and it matches macOS's own three-day cleanup of temporary files. 48 hours would empty most build folders every weekend. A week would hardly differ from dependencies. A Rust `target` can take long to rebuild; raise the rule's hours or protect the checkout where that matters. Build folders are often the largest items MUTX removes, and a build brings them back, so items this rule trashed in an automatic run skip the grace period: the next unattended run empties them from Trash, an hour later on the hourly schedule. Until then Undo still puts them back. Deleting them outright instead would bypass the journal's identity checks and receipts for a saving of one hour.
- `build-caches` still takes stale compiler and bundler caches inside the build folders of checkouts in use.

**Tool caches.** A cache in home that one tool owns is cleared with that tool's own command when it has one that works outside a project, and moved to Trash otherwise. Each command is on the executor's allowlist, runs from `/` with a fixed environment, and names the cache folder explicitly, so a location in the tool's own configuration can't send it somewhere MUTX didn't check. A Corepack shim never counts as the tool, because it may download a package manager first. Each cache waits while a program that writes it runs.

| Rule | Class, idle | Cache | Action | Waits for |
|---|---|---|---|---|
| `package-manager-caches` | `recoverable`, none: the tool keeps what installs need | uv, npm | `uv cache prune`, `npm cache verify` | |
| `tool-download-caches` | `recoverable`, a month | `~/Library/Caches/pip` | `pip3 --cache-dir … cache purge` | pip |
| | | `~/Library/Caches/Yarn` (Yarn 1) | `yarn cache clean --cache-folder …` | yarn |
| | | `~/Library/Caches/org.swift.swiftpm` | `swift package --cache-path … purge-cache` | SwiftPM, sourcekit-lsp, Xcode, xcodebuild |
| | | `~/.bun/install/cache` | Trash: `bun pm cache rm` refuses to run outside a project | bun |
| | | `~/.gradle/caches` | Trash: Gradle has no cleanup command | a Gradle daemon, wrapper or client |
| `tool-build-caches` | `regenerable`, a week | `~/Library/Caches/go-build` | `go clean -cache`, with `GOCACHE` set and `GOTOOLCHAIN=local` | go |
| | | `~/Library/Developer/CoreSimulator/Caches` | Trash: simctl has no command for it | `launchd_sim`, Simulator |

A command's removal can't be undone from Trash. The journal records it as removed.

**New rules:** a rule an update adds that is `regenerable` joins automatic tidying when the master switch is on, and the app names it. Any other new rule suggests until the person chooses.

**Grace:** items trashed by automatic runs stay in Trash for `policy.graceHours` (72 by default), or for a rule's own shorter `graceHours` (0 for `idle-build-outputs`). After that, MUTX permanently removes only the items it moved itself, matched by identity. Items a person trashed after review stay until the person empties Trash.

**Journal:** `~/Library/Application Support/dev.mutx.desktop/journal.jsonl`, append-only. Undo works across restarts. The journal never stores file contents, commands from repositories or transcripts.

## Surfaces

- **App:** a Tidy section that shows how much space was reclaimed and what is next, plus the rule list with per-rule modes, the worktree census, coverage, and activity with Undo.
- **Menu bar:** free space, reclaimed today, the next run and the last run's result.
- **Schedule:** a LaunchAgent (`SMAppService.agent`) runs `MUTX --tidy --trigger scheduled` hourly, even when the app is closed. It has no UI and makes no network calls.
- **CLI** (bundle executable, symlinked as `mutx` by the user):
  - `--status`, `--plan`, `--apply <plan-id>`, `--tidy`, `--undo <run-id>`, `--protect <path>`, `--explain <path>`, `--coverage`
  - `--json` everywhere
  - Exit codes: 0 done, 2 refused or partial, 3 nothing to do, 1 error
- **MCP** (`MUTX --mcp`, stdio):
  - `tidy_status`, `tidy_plan`, `tidy_apply` (automatic findings only, unless a plan id from a person is given)
  - `explain_path`, `protect_path`, `worktrees`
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

Rules that explain without acting (`.report` findings) list what they keep with its size: `local-models` (LM Studio, Ollama, Hugging Face, PyTorch, Whisper), `vm-disks` (Claude's VM bundle, OrbStack, Colima, Lima, Tart), `installed-toolchains` (rustup toolchains other than the default, uv, pipx, pnpm, Go modules, editor extensions, agent runtimes) and `agent-app-data` (agent histories and app profiles). Each names the vendor's own way to shrink it. Reports never count toward pending bytes. `app-caches` (browser-engine and compiler caches of agent and editor apps, a week idle with the app closed), `download-caches` (pipx, `~/Library/Caches/bun`, Yarn 2's global cache, Deno, CocoaPods, Cargo and app update downloads, a month idle) and `agent-app-logs` (the Codex and Claude apps' logs) act. The pip, Yarn 1, Bun install, Gradle and Go caches belong to the tool cache rules above.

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

## Proposal: tiers, restore and the agents line

Status: proposal, not built. It adapts Bollard's cleanup tiers. Bollard no longer tidies: MUTX is the one cleanup engine, and Bollard reports which processes use which folders (`bollard --who-uses`).

MUTX and Bollard should take up no space themselves, so none of this adds caches, walks or files: only lines in the existing journal and policy. Bollard stays a process report and never deletes; MUTX lists no processes beyond its own liveness check and stops none.

### Tiers

Each tier is defined by who puts a removed item back. Tiers are presets over the existing safety classes, modes and master switch, not a new mechanism:

| Tier | Policy | Restored by | Effect on coding |
|---|---|---|---|
| Watch | `policy.automatic` off. Every rule stays `off` or `review`, so nothing is removed unless a person approves it. | — | none |
| Tidy | `policy.automatic` on. `regenerable` rules automatic, everything else `review`. | the command people already run: build, dev, install | the next build is slower |
| Deep | Tidy, plus `recoverable` rules turned on for automatic one by one, as today | `mutx --restore`, or the agent as told by the agents line | the first agent or person in a checkout runs one command |

`irreplaceable` rules stay `review` in every tier. If MUTX can't name how an item comes back, its rule isn't `recoverable`. A rule an update adds keeps following the tier: `regenerable` rules join Tidy, as they already do.

### Onboarding

1. The survey onboarding already runs is read-only and takes seconds.
2. Onboarding shows three cards with numbers measured on this Mac by that survey, such as **Watch: 0 GB**, **Tidy: frees 38 GB** and **Deep: frees 112 GB**, each with the largest items it would remove. Tidy counts the `regenerable` findings, Deep adds the `recoverable` ones.
3. The Deep card says plainly that agents need one line in their instructions and offers to add it ([The agents line](#the-agents-line)). Deep without the line is allowed; the card keeps a reminder.
4. Settings can change the tier later. Lowering it never restores anything. Raising it shows the survey again. Editing a single rule's mode afterwards shows the tier as Custom.

From Bollard's version, MUTX keeps its own safety model instead: items go to Trash with a grace period and Undo rather than being deleted outright, idle time is measured on the whole checkout rather than a two-hour window, and runs are hourly rather than only on low free space. A low-space trigger is an open question below.

### Restore

Today a receipt (`TidyEntry.restore`) carries a recovery line only for worktrees (`git worktree add …`). Dependency and build-output findings name their restore command in their detail text only ("Restore it with npm ci").

- **Receipts.** When a dependency or build-output finding is acted on, record its rebuild command as an argument list with the folder it runs in, plus a hash of the lockfile it restores from. The command comes from MUTX's fixed table (`DependencyKind.locks` and `rebuild`), never from repository content.
- **`mutx --restore [directory] [--json]`.** Defaults to the current checkout. It finds receipts for items removed from it, skips items that exist again, points to Undo for items still in Trash (cheaper than reinstalling), and refuses an entry whose lockfile changed since the removal. With no receipt it falls back to detecting lockfiles with the same table, so it also helps in checkouts MUTX never tidied. Exit codes follow the CLI: 0 done, 2 refused or partial, 3 nothing to do, 1 error.
- **Who runs the commands.** Installs run project code and use the network, and MUTX promises neither. So `--restore` prints the commands in order and the agent or person runs them. A `--run` flag that executes them would need the same explicit confirmation as a user-confirmed check, and never runs from the schedule, hooks or MCP.
- **MCP.** A read-only `restore_plan` tool returns the same commands, so agents connected over MCP don't need a shell to find them.

### The agents line

```md
<!-- mutx:restore v1 -->
If dependencies or build output are missing in a repository, run `mutx --restore` there and run the commands it prints before other work. If `mutx` isn't installed, install from the lockfile.
<!-- /mutx:restore -->
```

The second sentence keeps the line useful in cloud sandboxes and on machines without MUTX. The markers let MUTX update or remove its own block without touching anything else in the file.

**Command:** `mutx --agents-line` prints a plan for the recommended targets and asks to confirm. `--global` covers only user-wide files, `--all` every agent file found in the project folders, and `<path>…` specific checkouts or files. `--dry-run` shows the diff for every target without writing. `--remove` removes the block everywhere MUTX wrote it. Onboarding uses the same engine behind a checklist.

**Targets, in order:**

1. User-wide files, which cover every checkout without changing a repository: `~/.codex/AGENTS.md`, `~/.claude/CLAUDE.md`, and `~/AGENTS.md` or `~/CLAUDE.md` when they exist. In most setups this is enough, so it's the default.
2. Checkouts the journal shows MUTX removed `recoverable` items from. An agent that doesn't read the user-wide files (another harness, a cloud run, another account) needs the line there.
3. Anything else only with `--all` or an explicit path.

**Discovery** stays within the chosen project folders and their linked worktrees. It finds `AGENTS.md`, `CLAUDE.md`, `CLAUDE.local.md` and `.github/copilot-instructions.md` and writes the block once per checkout. If `CLAUDE.md` only imports `AGENTS.md` (`@AGENTS.md`), it writes `AGENTS.md`. If both have their own content, it writes both. Worktrees share tracked files, so it writes in the main checkout and lists the worktrees as covered. A file that already has the marker, or a restore instruction a phrase match finds, is reported as already covered.

**Tracked files.** Editing a tracked `AGENTS.md` changes the repository for everyone who pulls it. By default MUTX writes a local file Git ignores instead: `CLAUDE.local.md` plus an entry in `.git/info/exclude` for Claude Code. Codex has no per-checkout local file, so it relies on `~/.codex/AGENTS.md`. Check which local override files each agent reads before building this. `--tracked` edits the tracked file and leaves the change unstaged. MUTX never commits and skips a file that already has uncommitted changes. Files outside Git are edited in place.

**Safety.** Writes only ever touch the marker block, so removing the block restores the file and MUTX keeps no copies. The journal records each write (file and block hash), so Undo and `--remove` know where the block is. The plan lists each file, why it was chosen (user-wide, tidied, explicit) and the exact diff, and a person approves it: the schedule, hooks and MCP never write instruction files. `--remove` deletes only the block and leaves the rest of each file byte for byte. A symbolic link is edited at its target and reported once. iCloud conflict copies (`AGENTS 2.md`) are skipped and reported.

### Open questions

- Should a low free-space threshold, such as 15%, run Tidy between hourly runs?
- Deep's idle times are per rule. Should pinned projects, or folders with `.mutx-keep`, also opt a checkout out of Deep while it stays in Tidy?
