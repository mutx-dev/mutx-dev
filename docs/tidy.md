# How MUTX measures and cleans up Mac storage

MUTX finds unused files with local rules. Each finding explains why it qualifies. A scan leaves files in place. Cleanup rechecks each item before acting, and History records what happened.

MUTX checks open files and active processes. The optional signed [Bollard](https://getbollard.pages.dev/) app also reports active project folders. When that protection is enabled, cleanup stops if MUTX can’t verify Bollard or read its report.

## Cleanup levels

The [three levels](guide.md#clean-up) are one-time cleanups. Changing levels leaves saved rules, idle times and schedules unchanged. One survey at MOAB's breadth serves all three; each level is a filter over it. Everything a level finds is included until the user turns off a category or item. Sweep and Deep skip anything with activity in the last hour; MOAB applies only each rule's own checks.

- **Sweep** clears tool caches, logs, diagnostic reports, temporary tool files, build output and agent worktrees that are landed, abandoned or clean. It acts without asking. What can be recreated is [deleted for good](#deleted-for-good); everything else moves to Trash.
- **Deep** adds simulators, Docker build cache, dangling images and stopped containers, old Xcode versions, archives, toolchains, old agent sessions and screenshots, and caches from closed browsers. It asks once.
- **MOAB** adds music, movies, downloads, large apps, local models, virtual machine disks, agent `.context` folders and device backups. It asks once.

The confirmation for Deep and MOAB names the personal files included, how many items run a permanent command (simulators, Docker data, Git worktree records) and how many can be recreated and are deleted for good. Everything else moves to Trash. After a run, **Empty Trash** permanently deletes what that run moved, checking each item, and every file inside a folder, against the identity and move time in the journal. Changed items stay in Trash and Undo still covers them.

**Browser caches** in Deep and MOAB cover known web and code cache layouts under `~/Library/Caches` for supported Chromium browsers and Firefox. The `browser-caches` rule checks for a closed browser, an idle profile and 24 hours of inactivity by default. It skips unrecognized cache contents. History, cookies, logins and site data stay in place.

**Personal files in MOAB** come from the same scans as **Storage**: media and media-only folders from 100 MB (5 MB in Downloads), installers, archives and disk images left in Downloads for 90 days, or at once when the archive is already unpacked beside it or the installer’s app is installed, and standalone user-owned apps idle for 24 hours. Documents, managed libraries such as Photos, mail and iCloud-only files stay out. These rules never run on a schedule. **Old renders and drafts** (`personal-renders`) finds video, frames and audio from 100 MB in render, draft, cache or archive folders of your projects, untouched for three days and not in Git. Anything named as final, master or delivered stays. **Copies** also compares with Documents, where files always stay. Possible copies aren't part of any level, because matching names and sizes don't prove identical contents.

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
- **automatic:** scheduled runs, the CLI's `--tidy`, MCP `tidy_apply` without a plan ID and hooks act on findings without asking, once the master switch `policy.automatic` is on.

For an ordinary file or folder to qualify, MUTX checks the following conditions.

1. **Owned and local.** It belongs to the current user, is on the data volume, and its path contains no symlinks (`O_NOFOLLOW_ANY`). The scanner never follows mounts, so `devicefs`, network and iCloud-only placeholders (dataless files) don't count.
2. **Not protected:**
   - not on the policy's protected list
   - no `.mutx-keep` file in it or any ancestor
   - outside Desktop, Documents, `~/Library/Mobile Documents` and `~/Library/CloudStorage`, even when sync is off
   - not a Time Machine or Archives folder
   - generated output in a Git checkout must be ignored and untracked
3. **Not live.** No process of the user has its working directory or an open file at or under the path, and no Bollard workload runs there. If the census is incomplete, everything counts as live. Rules that wait for a program by name also see tools that run under an interpreter: the census names `node`, `python`, `ruby`, `perl`, `bun`, `deno` and `java` processes by their script or main class as well, without a script extension or version suffix. So `yarn.js` counts as `yarn`, `pip3.12` and `python -m pip` as `pip`, and a Gradle daemon (`java … GradleDaemon`) as `GradleDaemon`.
4. **Idle.** The newest modification inside the item is older than the rule's idle time.
5. **Rule evidence.** The rule's own test passes. For example, a pytest base temp that isn't the newest three, a clean agent worktree whose changes landed, or a Playwright revision no install references.

**Acting** re-runs the rule's `revalidate` and the liveness check immediately before each item. It compares the identity fingerprint (device, inode, mtime and ctime in nanoseconds) and refuses on any change.

The liveness check reads every process on half the cores, so the commands a run starts keep the rest, and a run reuses that census for at most 30 seconds. Personal files, apps, verified checkouts and worktrees get a census of their own after their last check, and Bollard is asked again each time. Developer outputs are proved in batches of up to 256, four at a time and for at most 3 seconds. A census follows the batch's last proof and serves the batch for 2 seconds, and the next output then gets a new one. Proofs are used for 10 seconds from the batch's start, and an older one is proved again. Browser caches checked within 2 seconds share a census too. A shared census reuses Bollard's workloads for 30 seconds, because Bollard takes seconds to answer.

Work a person started and is waiting for runs at user-initiated priority: a cleanup scan they asked for or are watching, its review, the run, Put Back, Empty Trash and `mutx` commands typed at a terminal. Its census and the Git and Bollard processes it starts run at that priority too; at utility each took 30 to 60 times as long on a busy Mac. Scheduled and hook runs, the resident indexer, commands from agents and scripts, and re-checks of figures already on screen run at utility or background.

Without Full Disk Access macOS won't let MUTX list `~/.Trash`. MUTX opens the folder search-only instead, which is enough to confirm the moved item by identity, put it back and remove it after its grace period. Finding an item moved just before a crash needs the listing, so that waits for Full Disk Access.

**Actions by kind:**

- `trash`: Finder Trash, with a persistent receipt. For a `regenerable` rule, MUTX [deletes the item for good](#deleted-for-good) instead.
- `removeWorktree`: for a clean linked worktree. At plan time MUTX records its commit, branch and a hash of `git status`. Just before acting, under a per-repository lock, it recomputes them, and it refuses if anything changed or Git is mid-operation. It then moves the folder to Trash, then Git's record of the worktree, but only if a dry-run prune lists exactly that entry. It never runs a real prune, `git clean` or `--force`. Undo puts the record back, then the folder, then runs `git worktree repair`.
- `pruneWorktrees`: removes admin data only.
- `command`: a short allowlist of vendor commands, such as `xcrun simctl delete <udid>`.
- `system`: a root-owned item that the optional system helper checks again as root and deletes for good. See [System areas and Endpoint Security](#system-areas-and-endpoint-security).

**Agent worktrees.** MUTX keeps a checkout for any of the following reasons.

- uncommitted or untracked files, hidden edits, a paused Git operation, nested repositories, unpushed submodules
- ignored files it can't rebuild, such as `.env`, notes or test evidence saved alongside a Python install. An ignored `.venv` or `venv` with unexpected top-level entries such as `dot-ui-evidence` or `dot-release-checks` keeps the worktree. Removing a link to the main checkout's `.context` or `node_modules` leaves its target intact.
- a lock, a process using it, an active T3 thread or a protection
- unpushed commits only when the repository itself is in a temporary folder. Otherwise the commits stay on their branch, and the executor pins a detached HEAD under `refs/mutx/` before removal.

Landed worktrees qualify after 24 idle hours and the rest after a week, or after 48 hours in a temporary folder, where macOS starts deleting files untouched for three days. Both rules are `recoverable`, so they run automatically only once the person turns them on.

**Dot worktrees always require review.** In your chosen project folders, MUTX checks that Git links the checkout to a sibling repository and that each points back to the other. The folder must follow `<project>-dot-<task>` and the checked-out branch must follow `<namespace>/dot-<task>`. The two task names can differ. The Dot rule waits for the longer of its own idle period and the applicable landed or abandoned period, by default 24 hours after landing or seven days otherwise. Enabling automatic cleanup for other agent worktrees leaves Dot in review.

**Broken worktree folders.** A checkout whose `.git` file points to a Git directory that no longer exists has lost its link, usually because someone pruned the worktree records or deleted the repository. Agent harness folders use `orphan-worktree-folders`. In your chosen project folders and in temporary folders, `project-orphan-worktrees` lists them after a week idle. Git can't say whether they hold unique work, so both rules always require review. A chosen project folder itself never qualifies.

**Kept worktrees** shows recent checkouts and why others are held. A survey doesn't walk a checkout that one of the first two reasons above already keeps, so its size reads "not measured" unless a disk index knows it. Revalidation always walks it. In ordinary surveys, a linked checkout with no verified agent owner is listed for inspection only. This includes a Dot-shaped folder with a detached HEAD or a branch that does not match.

**MOAB can also review ordinary linked worktrees.** The one-time `developer-worktrees` rule uses Git’s registration, independent of the checkout’s folder and branch names. Both the checkout and its Git records must be in the chosen project folders, outside temporary storage. MUTX checks that the two point to each other, that the checkout has been idle for at least an hour and that the same file, Git and activity checks above pass. The main checkout stays in place. A local branch keeps its commits, and MUTX pins a detached commit under `refs/mutx/` before moving the folder. Undo restores the checkout and Git record together.

MUTX checks processes again after Git verification, including Bollard workloads when enabled. It keeps an item if that check fails. A new protection inside a worktree’s Git records blocks removing those records, including when pruning missing worktrees.

**Dependencies and build output.** Two rules share one walk of the project folders and the same evidence for every folder. Git ignores it and tracks nothing inside it. Git tracks the manifest beside it (`package.json`, `Package.swift`, `Cargo.toml`, …). Where the kind has lockfiles, one pins what an install would restore. No process works anywhere in the checkout or in a worktree that links to the folder. The checkout has no edit, index change or untracked file newer than the rule's idle time. For build output, MUTX read the whole tree, so its newest write counts as activity.

- `idle-dependencies` (`recoverable`, two weeks): `node_modules`, `.venv`, `venv`, `Pods`, `.terraform` and `.pixi`. Restoring them takes a lockfile install (`npm ci`, `uv sync`, `pod install`), which the finding names. Packages installed by hand don't come back.
- `idle-build-outputs` (`regenerable`, 72 hours): `.build`, `target`, `DerivedData` inside a checkout, `.next`, `.turbo`, `.nuxt`, `.svelte-kit`, `.parcel-cache`, `.gradle`, `.angular`, `.dart_tool`, `.mypy_cache`, `.pytest_cache`, `.ruff_cache`, `.tox`, `.nox`, `.zig-cache`, `zig-cache`, `.stack-work` and `dist-newstyle`. The next build recreates them. These folders must be idle for three days by default. The scan and the final check both keep nested checkouts. Like other `regenerable` items they're deleted for good, unless you keep everything in Trash.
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

**Trash and recovery.** Automatic moves stay in Trash for at least `policy.graceHours` (72 hours by default). Zero leaves them there until you empty Trash. MUTX only purges an automatic move if its identity still matches and the folder and its contents have stayed unchanged since the move. Missing timestamps, including older receipts, keep the item in Trash. Manual moves stay until you empty it. Vendor commands and items that can be recreated ([deleted for good](#deleted-for-good)) bypass Trash. Deleting any simulator requires individual review because its apps and data cannot be recovered.

**Corrections:** MUTX learns from the person without a model. Putting back an item a rule removed (Undo, `mutx --undo`), or protecting a path a rule found in the last survey, records a correction for that rule in `policy.json` under `corrections`, with the item, its scope and the date. The scope is the item's folder, or for worktree removals the repository (its common Git directory). Corrections only ever make a rule ask first:

- A rule never again acts on its own on an item the person put back. The item appears for review with "You restored this on <date>".
- A rule with corrections of two or more items in one scope asks first everywhere in that scope; its mode elsewhere is unchanged, and the app says why when it happens.
- Moving a put-back item to Trash again with Redo takes its correction back.

`--explain` and MCP `explain_path` list the corrections at, around or beside a path, and `--status` and `status.json` (`demotedScopes`) count the scopes where a rule asks first. `mutx --forget-corrections [rule]` or **Forget Corrections** on a rule clears them. Agents can't: MCP has no tool for it. An entry this build can't read is skipped rather than failing the policy file.

**Journal:** `~/Library/Application Support/dev.mutx.desktop/journal.jsonl`, append-only. Undo works across restarts. The journal never stores file contents, commands from repositories or transcripts.

**Survey cache:** a survey keeps what it measured in `survey-cache.plist` beside the journal: tree sizes and dates, folder listings and per-worktree Git results, each with the folders it depends on. The next survey replays FSEvents from the saved event id and measures again only what changed below those folders. Events macOS drops after the replay began don't matter, since the next replay starts there and reads them from the log. Lost or wrapped event history, another volume's history, an event id from the future or a cache over a day old starts over. It holds paths, sizes, dates, file identities and Git-derived names and counts, never file contents. Only finding reads it. Acting checks every item from scratch.

**Time limit.** A rule has two minutes. One that runs out keeps what it found so far and the survey says it stopped early.

**Snapshot.** A full survey of enabled rules is saved to `survey.json`. The command `mutx --plan --cached` can reuse it. Saved command-line plans expire one hour after the survey. The app requires a fresh cleanup preview after four hours.

**Cleanup's last scan.** The Cleanup panel saves its MOAB-wide scan to `cleanup.json` (mode 0600) and shows it the moment it opens, without items that are gone, while a new scan runs behind it. It can be acted on for four hours after the scan, like any plan, and acting still checks every item from scratch. Results for other project folders or pins are ignored. While nobody has MUTX in front and the panel was used in the last week, the app scans again once the results are three hours old, at utility priority and not in Low Power Mode. A scan that was cut short never replaces a complete one.

**Session data.** The `claude-orphan-transcripts` rule looks for `cwd` and `relocatedCwd` in the first 64 KiB of each of the three newest transcripts available per Claude Code project. This can run with Usage off. The rule only proposes review if it finds recorded folders and all of them are missing. It never saves transcript text. Separately, [Usage](guide.md#local-by-design) reads local Codex and Claude Code logs for counts and estimates only after opt-in.

### Deleted for good

These skip Trash, so the space comes back without emptying it, whether a person or a schedule starts the cleanup:

- Plain moves (`trash`) for `regenerable` and `recoverable` rules, whose items a tool builds or downloads again.
- Developer outputs, developer caches and browser caches from the one-time reviews.
- Linked worktrees that are clean and whose ignored files are all build output, installed dependencies or symbolic links, which hold nothing themselves. Commits stay in the repository, a detached HEAD is pinned under `refs/mutx/`, and the receipt keeps the `git worktree add` command. A worktree with any other ignored file, such as an export or a log, goes to Trash.

`irreplaceable` rules, verified checkouts, and personal files and apps still go to Trash, with Undo. A worktree or a checkout with a broken Git link that goes to Trash leaves its installed dependencies and build output behind first: `node_modules`, `.build`, `target`, `Pods`, virtual environments and tool caches are deleted when the manifest beside them, or a `pyvenv.cfg` inside, shows which tool made them. Put Back returns everything else. Unattended runs never touch system items.

Every check up to the move is the same: the identity fingerprint, the settled walk, liveness and the parent folder's identity. MUTX writes the intent first, with where the item is going. It then renames the item into `Purge/<run>/<entry>` beside the journal, relative to the folder descriptor the checks used and never replacing anything (`RENAME_EXCL`). That is one rename per item. Worktrees, and items whose checks need no activity census of their own, are removed up to eight at once. If something else took the item's place, MUTX puts it back, or else moves it to Trash, and refuses. If both fail, it stays where it is and the refusal says where; it never gets a journal entry, so nothing deletes it. The journal records the item as `deleted`, with what it promised to free. It has no Put Back; History, the cleanup result, `--tidy` and `--recovery` say it was deleted for good.

After the run, MUTX deletes the run's items in the background, up to four at once, at user-initiated priority when a person started the run and utility priority otherwise. Every step is relative to an open folder (`openat`, `unlinkat`): a symbolic link is removed, never followed, and a folder on another device, such as a mount point, is never entered or removed. Read-only folders the person owns are made writable first. The purge deletes only entries named for one of the run's journal entries in state `deleted`; anything else in a run folder, such as an item MUTX refused or one a crash left unrecorded, stays, and so does the run folder around it. An item MUTX can't delete completely, for example because a locked file or a mounted volume is inside, is recorded as `retained`: its space isn't counted as freed in the run, History, the cleanup result or `--tidy`, and the next launch tries again. Once the purge ends, the run's free space after is recorded again. The command line waits for this before it reports and exits, and the cleanup result corrects itself then. A quit or crash leaves the folder: the next launch or tidy, under the tidy lock, first records an interrupted item as deleted if it is in the purge folder with the identity MUTX moved, then deletes what the journal approves.

The purge folder must belong to the person, be private to them (no group or other permissions), open without symbolic links and sit on the item's volume. Otherwise, as for an item on another volume, the item goes to Trash. **Keep everything in Trash** in Rules & Automation (`keepInTrash` in `policy.json`) sends these items to Trash too, under the grace period in [Trash and recovery](#safety-model).

## Rules

These are the standard rules available to a full survey. **Idle** gives the default wait. Policy can change it. A `report` lists sizes without offering a cleanup action. The [one-time reviews](#cleanup-levels) have additional checks and use separate rules.

| Rule | Class | Default | Idle | Acts by | What qualifies |
|---|---|---|---|---|---|
| `pytest-basetemps` | regenerable | automatic | 6 h | trash | Numbered pytest base temps beyond the newest three, except the one pytest-current points to. |
| `temporary-tool-folders` | regenerable | automatic | 24 h | trash | Scratch folders and files that Foundation, Python, mktemp, Playwright, Puppeteer, uv, Swift, xcrun, Instruments and tsx create directly in the user's temporary folder. |
| `node-compile-cache` | regenerable | automatic | 7 d | trash | Per-version folders of Node's compile cache in temporary storage. |
| `automation-captures` | regenerable | automatic | 24 h | trash | Screenshots that Codex and Playwright leave directly in the user's temporary folder. |
| `agent-scratch-workspaces` | regenerable | automatic | 2 d | trash | The user's own folders and logs in /private/tmp that hold no Git checkout, sockets or system items. |
| `claude-session-temp` | regenerable | automatic | 7 d | trash | Claude Code's per-session temporary folders, and project folders there that are empty. |
| `agent-logs` | regenerable | automatic | 14 d | trash | Codex and Claude Code log files, rotated logs and Claude debug logs. |
| `codex-empty-worktrees` | regenerable | automatic | 24 h | trash | Folders in ~/.codex/worktrees that hold no checkout, at most Codex's name marker. |
| `npx-cache` | recoverable | review | 14 d | trash | Packages that npx installed into ~/.npm/_npx, such as MCP servers, unused for two weeks. |
| `codex-runtime-releases` | recoverable | review | 7 d | trash | Codex standalone releases other than the current one and the newest previous one. |
| `claude-orphan-transcripts` | irreplaceable | review | 7 d | trash | Claude Code project transcripts whose recorded working folder no longer exists. |
| `codex-archived-sessions` | irreplaceable | review | 30 d | trash | Codex session files someone archived more than 30 days ago. |
| `codex-old-sessions` | irreplaceable | off | 60 d | trash | Codex session files in ~/.codex/sessions untouched for 60 days. Codex's index and databases stay. |
| `screenshots` | irreplaceable | review | 30 d | trash | Images in ~/Pictures/Screenshots and its project folders older than 30 days. Never the Desktop. |
| `diagnostic-reports` | regenerable | automatic | 30 d | trash | The user's crash, hang and diagnostic reports older than 30 days. |
| `prunable-worktrees` | regenerable | automatic | — | pruneWorktrees | Git entries for linked worktrees whose folders no longer exist. Pruning removes only Git's records. |
| `landed-agent-worktrees` | recoverable | review | 24 h | removeWorktree | Clean agent worktrees whose changes are already in the default branch, including squash merges. |
| `abandoned-agent-worktrees` | recoverable | review | 7 d | removeWorktree | Clean agent worktrees that never landed, idle for a week. Their commits stay on their branch in the repository. |
| `dot-worktrees` | irreplaceable | review | 24 h or 7 d | removeWorktree | Clean linked siblings in chosen project folders with Dot folder and branch names. Always requires review. |
| `orphan-worktree-folders` | irreplaceable | review | 3 d | trash | Agent worktree folders whose Git link is broken. Review their files before removing them. |
| `project-orphan-worktrees` | irreplaceable | review | 7 d | trash | Checkouts in your project or temporary folders whose Git link is broken, such as worktrees whose Git records were pruned. Review their files before removing them. |
| `git-temp-objects` | regenerable | automatic | 1 h | trash | Half-written packs and quarantine folders that a stopped fetch, push or gc left in a repository's object store. |
| `worktree-report` | irreplaceable | review | — | report | Recent, busy, protected or otherwise held worktrees and project worktrees without a verified agent owner. Listed for inspection only. |
| `idle-dependencies` | recoverable | review | 14 d | trash | node_modules, virtual environments and other lockfile installs that Git ignores, in checkouts nobody touched for two weeks. |
| `idle-build-outputs` | regenerable | automatic | 72 h | trash | Build output and tool caches that Git ignores and the next build recreates, in checkouts nobody touched for three days. |
| `build-caches` | regenerable | automatic | 14 d | trash | Next.js, Turborepo, SwiftPM module and Rust incremental caches that Git ignores and nobody used for two weeks. |
| `xcode-derived-data` | regenerable | automatic | 14 d | trash | Per-project build products in Xcode's DerivedData that no build touched for two weeks. |
| `xcode-device-support` | recoverable | review | 30 d | trash | Symbols Xcode copied from older OS versions, keeping the two newest per platform. |
| `unavailable-simulators` | irreplaceable | review | 24 h | command | Shut-down simulators whose runtime is no longer installed, so they can't boot. |
| `simulators` | irreplaceable | review | 30 d | command | Shut-down simulators not booted for a month, including ones never booted. |
| `playwright-browsers` | recoverable | review | 14 d | trash | Browser revisions no installed Playwright needs, always keeping the newest of each browser. |
| `puppeteer-browsers` | recoverable | review | 14 d | trash | Browser builds no installed Puppeteer pins, always keeping the newest of each browser. |
| `package-manager-caches` | recoverable | review | — | command | Runs uv's and npm's own cache maintenance, which keeps what installs still need. |
| `tool-download-caches` | recoverable | review | 30 d | command, trash | pip, Yarn, SwiftPM, Bun and Gradle caches untouched for a month, cleared with the tool's own command where it has one. |
| `tool-build-caches` | regenerable | automatic | 7 d | command, trash | Go's build cache and the Simulator's shared caches, untouched for a week while nothing uses them. |
| `docker-build-cache` | recoverable | review | 7 d | command | Docker's build cache older than a week. Images, containers and volumes stay. |
| `homebrew-cache` | regenerable | automatic | 30 d | trash | Bottles and sources Homebrew downloaded more than a month ago. |
| `homebrew-old-versions` | recoverable | review | 7 d | trash | Formula versions a newer installed version replaced, as brew cleanup would remove. Never the version in use, a linked or pinned one. |
| `simulator-runtimes` | recoverable | review | 30 d | `simctl runtime delete` | Downloaded simulator runtimes that no simulator uses and nothing ran for a month. Xcode downloads one again when you need it. |
| `old-xcode-apps` | recoverable | review | 30 d | trash | Copies of Xcode older than another one installed, not selected with xcode-select and unused for a month. |
| `android-system-images` | recoverable | review | 30 d | trash | Emulator system images in the Android SDK that no virtual device uses, unused for a month. |
| `docker-dangling-images` | recoverable | review | 7 d | command | Docker images with no tag, created more than a week ago. Docker keeps any a container uses. |
| `docker-stopped-containers` | irreplaceable | review | 7 d | command | Docker containers that stopped and were created more than a week ago. Volumes stay. |
| `docker-volumes` | irreplaceable | review | — | report | Docker volumes no container uses. Listed for their size; they often hold databases. |
| `app-caches` | regenerable | automatic | 7 d | trash | Browser-engine caches of agent and editor apps, and compiler caches, that nothing used for a week while the app was closed. |
| `download-caches` | recoverable | review | 30 d | trash | Package, header and update downloads that no tool used for a month. Tools download them again when needed. |
| `agent-app-logs` | regenerable | automatic | 14 d | trash | The Codex app's dated log folders and the Claude app's log files, untouched for two weeks. |
| `xcode-caches` | regenerable | automatic | 7 d | trash | Simulator caches, test device clones, preview simulators and module caches that nothing used for a week while Xcode was closed. |
| `ide-caches` | regenerable | automatic | 14 d | trash | Index and cache folders of JetBrains IDEs and Android Studio, unused for two weeks while no IDE runs. |
| `dev-tool-logs` | regenerable | automatic | 14 d | trash | Session logs of VS Code and editors built on it, JetBrains and Android Studio logs, and Homebrew's build logs, untouched for two weeks. |
| `electron-app-caches` | regenerable | automatic | 7 d | trash | Browser-engine caches of other Electron apps, such as Slack, Discord or Postman, unused for a week while the app is closed. |
| `xcode-archives` | irreplaceable | review | 90 d | trash | Archived builds in Xcode's Organizer not touched for 90 days. Keep the ones for builds you still ship. |
| `ios-backups` | irreplaceable | review | 90 d | trash | Local iPhone and iPad backups not updated for 90 days. Finder can also list and delete them. |
| `local-models` | irreplaceable | review | — | report | Local models, weights and datasets, including LM Studio, Ollama, Hugging Face, llama.cpp, GPT4All, Jan, PyTorch and Whisper. Manage them in the tool that downloaded them. |
| `vm-disks` | irreplaceable | review | — | report | Agent sandboxes, virtual machines, container disks and emulator data. Review them in the owning app. |
| `installed-toolchains` | recoverable | review | — | report | Language runtimes, CLI tools, editor extensions and agent runtimes. Listed for their size. |
| `agent-app-data` | irreplaceable | review | — | report | History, state and plugin data of coding agents and their apps. Listed for their size; the apps manage them. |
| `system-installers` | recoverable | review | 30 d | system | Install macOS apps in /Applications for a macOS older than the one running. |
| `system-simulator-caches` | regenerable | review | 7 d | system | Simulator caches in /Library/Developer/CoreSimulator built for an earlier macOS build. |
| `system-simulator-runtimes` | recoverable | review | 30 d | system | Simulator runtimes in /Library/Developer that no simulator of any user on this Mac uses. |
| `system-xcode-copies` | recoverable | review | 30 d | system | Root-owned Xcode copies in /Applications older than the selected Xcode. |
| `system-library-caches` | regenerable | review | 30 d | system | Entries in /Library/Caches, other than Apple’s, that nothing changed for a month. |
| `system-areas` | irreplaceable | review | — | report | Sizes of system databases, logs, Spotlight, caches, simulator files, installers and other accounts’ temporary folders. |

The `system-` rules find nothing until the system helper is on, and always ask first, whatever their class.

A `regenerable` rule that acts by `trash` deletes its items for good (worktree folders excepted); see [Deleted for good](#deleted-for-good).

The standard `idle-dependencies` and `idle-build-outputs` rules check for a tracked manifest beside an ignored folder and a lockfile where the install needs one. The one-time `developer-outputs` rule also checks the files inside. A generic name such as `build` or `obj` alone never qualifies a folder.

### Compared with other cleaners

Checked on 2026-12-13 against the sources of [kondo](https://github.com/tbillington/kondo/blob/master/kondo-lib/src/lib.rs), [Mole](https://github.com/tw93/Mole/blob/main/lib/clean/dev.sh) and [DevCleaner for Xcode](https://github.com/vashpan/xcode-dev-cleaner/blob/master/DevCleaner/Model/XcodeFiles.swift), and the documented behavior of npkill, `brew cleanup`, `docker system prune` and `xcrun simctl runtime`.

| Others target | MUTX |
|---|---|
| Project build and dependency folders (kondo, npkill, Mole `purge`) | `idle-dependencies`, `idle-build-outputs`, `build-caches`. MOAB can also review verified CMake `build` and .NET `obj` output. |
| Xcode DerivedData, DeviceSupport, Archives, documentation cache (DevCleaner, Mole, CleanMyMac) | `xcode-derived-data`, `xcode-device-support`, `xcode-archives` (review only), `xcode-caches` |
| Simulators and runtimes (`simctl delete unavailable`, `simctl runtime delete`, Mole) | `unavailable-simulators`, `simulators`, `simulator-runtimes` (through `simctl runtime delete`) |
| `brew cleanup`: old kegs, downloads, logs | `homebrew-old-versions`, `homebrew-cache`, Homebrew logs in `dev-tool-logs`. Old cask versions stay. |
| `docker system prune`: build cache, dangling images, stopped containers, volumes | `docker-build-cache`, `docker-dangling-images`, `docker-stopped-containers` (review only), `docker-volumes` (report). Networks hold no space. |
| Package caches: npm, pnpm, Yarn, Bun, pip, uv, Poetry, PDM, conda, Cargo, Go, Gradle, Maven, CocoaPods, Composer, SwiftPM, pre-commit (Mole, CleanMyMac) | `package-manager-caches`, `download-caches`, `app-caches`. Go modules, Maven, pnpm's store, Dart's pub cache, NuGet and Coursier are reported, because builds read them in place. |
| Android SDK, emulators, Gradle daemons (Mole) | `android-system-images`, Android and Gradle caches in `app-caches` and `download-caches`, virtual devices in `vm-disks` |
| JetBrains, VS Code and Electron app caches and logs (Mole, CleanMyMac) | `ide-caches`, `dev-tool-logs`, `app-caches`, `electron-app-caches` |
| iOS device backups, crash reports (CleanMyMac) | `ios-backups` (review only), `diagnostic-reports` |
| Browser caches, mail downloads, language files, app leftovers (CleanMyMac, Pearcleaner, Mole) | Deep and MOAB review idle browser caches. MOAB offers eligible app bundles and verified download caches separately. Mail downloads and unmatched caches get advice only. MUTX leaves language files in place. |

## System areas and Endpoint Security

Both are optional and off by default. Neither sends anything off the Mac.

### The system helper

Settings → Access → **Measure and tidy system areas** (also on the onboarding permissions step) registers a LaunchDaemon with `SMAppService.daemon(plistName: "dev.mutx.desktop.helper.plist")`. The plist ships in `Contents/Library/LaunchDaemons`; its `BundleProgram` is `Contents/MacOS/MUTXHelper`, a separate executable in the app bundle. macOS asks you to approve it in System Settings → General → Login Items & Extensions. It starts on demand when MUTX connects and exits a minute after the last connection. Turning the switch off unregisters it.

The helper offers one narrow XPC Mach service, `dev.mutx.desktop.helper`. Every connection must come from MUTX's own signature, `anchor apple generic and identifier "dev.mutx.desktop" and certificate leaf[subject.OU] = "95MRXX25LF"`, which `NSXPCConnection.setCodeSigningRequirement` checks on every message. Debug builds run as `dev.mutx.desktop.debug.helper` and accept only the ad hoc signed debug app (`identifier "dev.mutx.desktop.debug"`), which anyone could imitate, so they are for development only. The app checks the helper's signature the same way. Deleting and the page cache need the connecting user to be an administrator; measuring doesn't.

| Call | What it does |
|---|---|
| `version` | The interface version. App and helper from different builds refuse each other. |
| `measure` | Sizes of root-only areas: `/private/var/db` with `diagnostics` and `uuidtext`, the Spotlight index, `/private/var/log`, `/private/var/vm`, `/Library/Caches`, `/Library/Developer/CoreSimulator`, `/Library/Updates`, each macOS installer app, and other accounts' `/private/var/folders` as one total with a folder count. Sizes only, never names inside. |
| `candidates` | Root-owned items that pass every check below right now. |
| `remove(request)` | Checks one item again and deletes it for good. |
| `purgePageCache` | Runs `/usr/sbin/purge`, at most every five seconds. Only `mutx --purge-page-cache` calls it, for `COLD=1 Tools/bench.sh`. |

There is no call that runs a command and no general way to delete a path. A request names one of five cleanups and a path, and the helper decides the rest:

| Cleanup | Folder | Evidence |
|---|---|---|
| `installer` | `/Applications` | `Install macOS <name>.app` for a release older than the running macOS. Unknown names are skipped. |
| `simulatorCache` | `/Library/Developer/CoreSimulator/Caches/dyld` | A folder named for a macOS build other than the running one. |
| `simulatorRuntime` | `/Library/Developer/CoreSimulator/Profiles/Runtimes` | A `.simruntime` whose identifier no `device.plist` of any user's simulators or test devices names. A device set it can't read keeps every runtime. |
| `xcode` | `/Applications` | `Xcode*.app` older than the Xcode `xcode-select` picks for the system. The rule also skips the one it picks for you. |
| `libraryCache` | `/Library/Caches` | Any entry except `com.apple.*` and hidden ones. |

**Checked again as root, every time.** The path is absolute and plain and its folder is exactly the cleanup's folder. The folder opens without following any symbolic link (`O_NOFOLLOW_ANY`) and belongs to root. The item is not a link, belongs to root and is on the same volume. The cleanup's evidence holds. No `.mutx-keep` sits above it and no protected name inside it. Everything inside is readable and unchanged for the cleanup's idle time (30 days, 7 for simulator caches) or the rule's, if longer. No process of any user or of the system holds it: the helper takes its own census of every process's working directory, executable, open and mapped files, and an incomplete census refuses. Its identity still matches the finding's fingerprint.

**Deleting.** The item goes at once and for good, right after those checks; there is no Undo and nothing is set aside. The helper compares its identity once more, then deletes it through folder descriptors only, without following a symbolic link or entering another volume, so nothing swapped in meanwhile can lead it elsewhere. If part of an item can't be deleted, the rest still goes and MUTX reports a failure. A refusal changes nothing and isn't counted as a failure. Versions before 3.4 moved items to `/Library/Application Support/MUTX/Held` instead; the helper deletes that folder when it starts.

The rules add your own gates: your protected paths, your process census and your `xcode-select`. Markers inside folders you can't read are the helper's to check.

`kern.maxvnodes` stays as macOS sets it: no measurement here shows MUTX's scans reaching the vnode limit. macOS may refuse to delete an app in `/Applications` without App Management permission; the helper then reports the refusal and changes nothing. That path hasn't been exercised as root yet.

### Endpoint Security

`MUTXEndpoint` is a system extension built on Endpoint Security. It is built with every package but embedded only in builds made with an Endpoint Security provisioning profile, because Apple must grant the entitlement first.

It subscribes only to `NOTIFY` events: `CREATE`, `WRITE`, `CLOSE` (modified files only), `RENAME`, `UNLINK`, `TRUNCATE` and `CLONE`, plus `FORK`, `EXEC` and `EXIT` to follow process trees. It never subscribes to `AUTH` events, so it can't block or delay a file operation. It mutes its own process with `es_mute_process`, system targets (`/System`, `/dev`, `/private/var/db`, `/private/var/vm`, `/private/var/log`, Spotlight and FSEvents stores, and `/Library/Application Support/MUTX`) with `ES_MUTE_PATH_TYPE_TARGET_PREFIX`, and system daemons in `/System/Library`, `/usr/libexec` and `/usr/sbin` with `ES_MUTE_PATH_TYPE_PREFIX`. `/usr/bin` stays visible, because agents run `git`, `cp` and `rm`.

Each write is charged to the nearest coding agent above the writing process (Claude Code, Codex, Cursor Agent, Gemini CLI, OpenCode, Aider, Amp), else to the outermost app it runs in, such as Terminal, else to the process itself. A file's growth is its allocated size now minus the size last seen, so a file that grows while it stays open counts with every write. A file first seen at a write starts from its size then, so that first write isn't counted and nothing is counted twice. Renames move bytes between folders without charging anyone. Clones share blocks until written.

Once a minute it appends one record per user to `/Library/Application Support/MUTX/Endpoint/<uid>/<yyyy-mm-dd>.jsonl`: each changed directory with its net and written bytes, files created and deleted, and bytes per program, plus each program's totals. The folders belong to root, each user's folder lists only to root, and each day file belongs to its user alone. Fourteen days are kept. Records hold directory paths, program names, executable paths and pids, never file names, contents or arguments. Settings shows the largest, for example "Claude Code wrote 38 GB in /private/tmp in the last day". The changed directories are exact, with no FSEvents coalescing, so the disk index can measure just those folders again. The resident indexer takes such a list (`ResidentIndexer.changed(folders:)`); reading the spool into it is still to come.

**Building it.** With `ES_PROFILE` (the extension's profile) and `ES_APP_PROFILE` (the app's, with `com.apple.developer.system-extension.install`) set, and a `SIGNING_IDENTITY`, `Tools/build.sh` embeds `Contents/Library/SystemExtensions/dev.mutx.desktop.endpoint.systemextension` with its profile, and `Tools/sign.sh` signs it with `com.apple.developer.endpoint-security.client` and the app with the install entitlement. Without `ES_PROFILE` the bundle has neither the extension nor any entitlement: restricted entitlements without a matching profile stop the app at launch. `Tools/verify-release.sh` checks that.

**Turning it on.** In such a build, Settings → Access shows **See which agent writes what**. It submits an `OSSystemExtensionRequest`; MUTX must be in `/Applications`. Approve the extension in System Settings → General → Login Items & Extensions → Endpoint Security Extensions, and give it Full Disk Access, which every Endpoint Security client needs. Turning the switch off removes it.

## Surfaces

- **Cleanup** is the main screen: the amount at the selected level, its categories and one Nuke button. **Storage** measures folders. **History** records what was moved and offers Undo where possible.
- **More** (the ⋯ menu) contains Storage, Worktrees, Rules & Automation, Usage, Coverage, settings and a shortcut to Bollard when installed.
- **General settings** sets the developer folders for cleanup. The locations in **Monitoring** are for measuring storage. Removing a developer folder from cleanup leaves the folder and its files intact.
- **Menu bar** shows free space, the latest scan and recent activity. Expand the details for the next run.
- **Schedule:** a LaunchAgent (`SMAppService.agent`) runs `MUTX --tidy --trigger scheduled` hourly, even when the app is closed. It has no UI and makes no network calls.
- **CLI** (bundle executable, symlinked as `mutx` by the user):
  - `--status`, `--plan [--cached]`, `--apply <plan-id>`, `--tidy`, `--recovery [run-id]`, `--undo <run-id> [--entry <entry-id>]`, `--protect <path>`, `--explain <path>`, `--forget-corrections [rule]`, `--rules`, `--worktrees`, `--coverage`, `--usage`, `--hook-snippet claude|codex`
  - `--index [--verify | --bench]`, `--size <path> [--since <generation>]`, `--resident [--seconds <n> | --enable | --disable]` (see [Disk index](#disk-index))
  - `--json` everywhere
  - Exit codes: 0 done, 2 refused or partial, 3 nothing to do, 1 error
- **MCP** (`MUTX --mcp`, stdio):
  - `tidy_status`, `tidy_plan`, `tidy_apply` (automatic findings only, unless a plan id from a person is given)
  - `recovery` (read-only), `tidy_undo` (one item), `explain_path`, `protect_path`, `list_rules`, `worktrees`, `usage_summary`, `disk_coverage`, `folder_usage`
- **Hooks:** a harness can run `mutx --tidy --trigger hook --scope <cwd>` when a session ends. That cleans what the session left behind, deterministically, with no model call.
- **Bollard** is optional. MUTX checks the signature and executable of `/Applications/Bollard.app` before requesting its local `--json` report. The report can include project roots and the working folders of individual processes.

### Recovery for people and agents

`mutx --recovery --json` lists runs with items still recorded in Trash, purged by MUTX or deleted for good. Pass a run ID to inspect a particular run, including items already put back. The read-only MCP tool `recovery` accepts the same optional `run_id`. Neither interface opens a project, runs a project command or contacts GitHub.

Each entry includes its ID, original path, cleanup rule, state and recovery guidance. For ordinary Trash, `undoable` checks the identity of the item, its Trash folder and its original parent, that the destination is free, and the same checks for a worktree’s trashed Git record. A missing or replaced copy fails the check. For a held system item the value is `null` because the system helper must verify it. Command actions have no Trash copy and omit their arguments.

Use `mutx --undo <run-id> --entry <entry-id>` to put back just one item. The CLI without `--entry` retains its existing run-wide Undo. The MCP tool `tidy_undo` accepts `run_id` and `entry_id`, and requires the latter whenever more than one item remains in Trash. Undo rechecks identity under the tidy lock and never replaces an existing path.

New worktree receipts include the local Git directory, branch if attached and full commit ID. A verified GitHub checkout receipt includes the owner, repository name, branch and full commit ID, without the remote URL. If the Trash copy is gone, these fields identify the revision to look for. The branch may have moved or access may have changed since cleanup. Older receipts may lack these fields.

When MUTX knows how the item can be recreated, `recreate.kind` identifies the recovery method and `recreate.steps` describes it. These steps cover linked worktrees, verified GitHub checkouts, generated developer output, dependencies and known caches. MUTX supplies these instructions from its own rules and never executes them. If the method is unknown, `recreate` is `null`.

One-time actions require a new selection in the app after Undo. These include `browser-caches` and `developer-outputs` in Deep or MOAB, plus `developer-worktrees`, `developer-caches`, `verified-github-checkouts`, `personal-media`, `personal-renders`, `personal-copies` and `personal-apps` in MOAB. Schedules, command-line plans, MCP approvals and Redo cannot repeat those actions. Keep the Trash copy of personal files you may want back.

`mutx --worktrees` shows removal evidence and the reasons MUTX keeps each checkout. Its JSON output remains an array of rule groups. A partial survey returns exit code 2 with a `problem` on affected groups or `census: false` for an incomplete process check. The MCP `worktrees` tool returns the same results.

## Coverage

The Coverage view measures the whole data volume without root: home, `$TMPDIR`, `/private/tmp`, then every place `/usr/share/firmlinks` says the data volume appears (`/Applications`, `/Library`, `/Users`, `/opt`, `/private`, `/usr/local` and others) and `/System/Volumes/Data` for the rest. It counts physical blocks and each hard link once, and walks a folder that holds another root only once. Each measured byte falls in exactly one category, checked in this order:

| Category | What it is |
| --- | --- |
| **Explained by rules** | Inside a rule's territory or a storage location MUTX tracks. |
| **Known project work** | Inside a Git checkout (a folder with a `.git` folder or file) or a bare repository (`HEAD`, `objects` and `refs`) that no rule explains. Dependency and build folders inside checkouts stay with their rules. A walk root is never a checkout itself, so a dotfiles repository in home doesn't claim all of home. |
| **Your files** | Desktop, Documents, Downloads, Movies, Music, Pictures, Public, iCloud Drive (`Library/Mobile Documents`), `Library/CloudStorage`, media libraries (`.photoslibrary`, `.musiclibrary`, `.tvlibrary`, `.imovielibrary`, `.fcpbundle`, `.logicx`, `.band`, `.aplibrary`, `.lrdata`, `.sparsebundle`) and folders in home named `archive*` or `backup*`. Coverage identifies them by location and folder type without reading file contents. |
| **Apps and system data** | `~/Applications`, `~/Library`, everything outside home on the data volume, and other users' files in shared temporary folders. |
| **Unexplained** | Measured, but none of the above. The report lists the largest such folders. |

Coverage is the share of measured bytes in the first four. The report also lists the largest areas with the categories inside each, and every unreadable folder, cut to area depth. A rule-free area is subtitled with its largest category.

### How it adds up

Below the categories the report reconciles them with what macOS reports as used for the volume's APFS container (`statfs`, the figure Finder and `df` show), one line per source:

- the five measured categories
- **Root-only folders**, only when the [system helper](#the-system-helper) is on: what it measured as root in its areas, less what the walk read in the same places
- **Not measured**: data volume space (per `diskutil apfs list`) that nothing above attributes, such as unreadable folders, local snapshots, file system metadata and changes while measuring. It's the honest remainder, never hidden. When the measured files add up to more than the data volume holds, the line becomes **Shared by clones**, a negative number: APFS clones share blocks, and the walk counts each copy in full.
- every other volume in the container, as macOS reports it: System, Preboot, Recovery, Update and VM (swap)
- **Container metadata**: APFS's own structures outside every volume

The lines must sum to the used figure within a tolerance of 0.1 % of it, or the change in free space while measuring if larger. The report says whether they do and by how much. It also gives purgeable space (`volumeAvailableCapacityForImportantUsage` − `volumeAvailableCapacity`), which is already inside the lines, the bytes of extra hard links counted once, local snapshot names, and volumes outside the container, such as simulator runtimes, whose disk images are files counted on the data volume.

Clone sharing isn't measured volume-wide: the index stores apparent physical sizes, so clones show only as a smaller **Not measured** line or as **Shared by clones**. Snapshot sizes need root, and the helper doesn't measure them yet, so they stay in **Not measured**.

With the system helper on, Coverage asks for its `measure` sizes while the walk runs. Nested areas fold into the one that holds them, and each area adds only its total less what the walk recorded there, so nothing is counted twice. Other accounts' temporary folders, which the walk can't open, count in full. `--coverage --json` lists the areas under `privileged` and the added bytes as `privilegedBytes`.

Without Full Disk Access the walk never opens folders whose reading would show a privacy prompt: Desktop, Documents, Downloads, iCloud Drive, `Library/CloudStorage`, other apps' containers, Contacts, Calendars, Reminders and any `.photoslibrary`. They're listed as unreadable instead. Mail, Messages, Safari and similar folders fail without a prompt and are listed the same way. Folders only root can read, such as parts of `/private/var`, are listed too.

Some folders macOS denies to every app, such as `$TMPDIR/TemporaryItems`. Granting access can't change them. Storage lists them as not measured (protected by macOS) without marking the whole location incomplete, and Coverage lists them under unreadable and in `systemProtected`.

`mutx --coverage [--json]` and the read-only MCP tool `disk_coverage` give the same report. It reads metadata only.

### What a cleanup frees

A folder's size isn't what deleting it returns. APFS clones share blocks, hard links keep a file alive elsewhere, and local snapshots keep deleted blocks. At plan time, for findings that move a path to Trash or remove a worktree, MUTX measures what each frees with `ATTR_CMNEXT_PRIVATESIZE`, the clone reference count and hard-link counts. A clone group or hard-linked file counts only when every copy is inside the finding. Each finding gets 3 seconds and a plan 30 seconds in all; when time runs out, the finding falls back to its full size with a note. Plans, the review sheet and finding rows show both when they differ by more than 1 % and 1 MiB, for example "8.2 GB, frees 1.1 GB: the rest is shared with clones". The plan id doesn't depend on it.

Runs record free and purgeable space before and after cleanup. **History → Show chart** separates the **Cleanup estimate** from **Free space**. Restored items, and items MUTX couldn’t finish deleting (`retained`), drop out of the estimate. Items in Trash still occupy space until deletion. The volume’s free space reflects every app on the Mac. Items deleted for good free their space as soon as the purge folder is emptied, moments after the run. The last run in `status.json` includes `promised`, `inTrash` and, when available, `freed`.

Report-only findings never count toward pending cleanup bytes. These include local models, virtual disks, installed toolchains, agent profiles and Docker volumes. Separate [cache and log rules](#rules) can act on verified tool output.

### Temporary folders on macOS

Verified on macOS 27.2.1 (26B131) on 2026-12-12:

- **Daily, `/private/tmp`:** `/System/Library/LaunchDaemons/com.apple.tmp_cleaner.plist` runs `/usr/libexec/tmp_cleaner` every day in the midnight hour (`StartCalendarInterval` `Hour 0`). The script deletes, on the local volume, every regular file under `/tmp` whose access, modification and change times are all more than three days old, then every empty folder older than three days. Only X11 lock files and quota files are exempt. A checkout there loses single files nobody opened for three days, even while it's in use. `launchctl print system/com.apple.tmp_cleaner` showed three runs in three days of uptime. `/etc/periodic`, where `110.clean-tmps` used to do this, no longer exists.
- **Daily, `$TMPDIR`:** `/System/Library/LaunchDaemons/com.apple.bsd.dirhelper.plist` runs `/usr/libexec/dirhelper` at 03:35 with `CLEAN_FILES_OLDER_THAN_DAYS=3`. The binary's strings name `/var/folders/`, `/tmp/` and "Cleaning %s older than %ld days". `man dirhelper` describes only folder creation, so the exact selection is inferred, not documented.
- **At startup:** dirhelper also has a `-machineBoot` mode ("Cleanup At Startup"). After a restart at 15:56, nothing in `/private/tmp` or `$TMPDIR` was created before 15:59, while `$TMPDIR/../C` (compiler and app caches) kept entries from 2025. Both temporary folders are emptied on restart; `C` survives.

So the worktree report adds the keep reason `volatile` to kept worktrees in `/private/tmp` or `$TMPDIR` with uncommitted or untracked files, or with unpushed commits when their repository is there too, for example "In /private/tmp: uncommitted work is lost when macOS clears it". It only flags them; MUTX never moves work out of a temporary folder.

Storage groups temporary files by name, including `pytest-of-*`, `node-compile-cache` and `claude-<uid>`. **Explain** shows which rules cover each group and what the latest survey found there.

## Disk index

Coverage, storage sizes and rule surveys read folder totals from a disk index instead of walking the disk each time. It holds one record per folder: identity, parent, name, the allocated bytes, count and newest dates of its direct files, hard links once each, and whether it could be read. Records sit in depth-first order, so a folder's subtree total is a sum over a contiguous range. It is built by a parallel walk and kept current from FSEvents.

There are two scopes, each in its own file in the support folder, named `disk-index-<key>.bin` after a hash of the index format, Full Disk Access and the roots:

- **Home and temporary folders** (home, `$TMPDIR`, `/private/tmp`): storage sizes and surveys. Rules look nowhere else, so this index doesn't replay the rest of the volume's churn. The app makes it in the background after a storage check that had to walk its folders, so the storage alert's next checks read only what changed.
- **The whole data volume** (the same roots plus every firmlinked place, as [Coverage](#coverage) lists them): coverage, `--index` and `--size`.

Builds that index different roots, or the same roots with and without Full Disk Access, keep separate files and never rebuild over each other's. A file of another scope nobody read or wrote for a week is removed the next time an index is built.

### Without the resident indexer

Every open loads the file, replays what FSEvents recorded since its event id, applies the changed folders and returns. A small replay saves the file only once it is five minutes old, since rewriting tens of megabytes costs more than replaying the same few folders again. When FSEvents dropped events it names the folder to scan again, and only that subtree (or the roots inside it) is walked again. The whole index is walked from scratch when it is more than a day old, when event ids wrapped or a root was replaced, when the volume or user changed, or when the subtrees to scan again hold most of the index (dropped events often name every root at once; rescanning them all cost the resident 150 CPU seconds once, about three cold builds).

### The resident indexer

`MUTX --resident` keeps the whole-volume index live in one long-running process. `mutx --resident --enable` registers its LaunchAgent (`dev.mutx.desktop.resident`, `KeepAlive`, adaptive process type, nice 10, utility-class disk I/O) with `SMAppService.agent`; `--disable` removes it. Nothing registers it by default. `--seconds <n>` runs it in the foreground for measuring.

- **Start:** loads the saved index (or walks once), then opens one FSEvents stream on every root from the index's event id with full history, so what changed while it wasn't running is replayed before anything is published.
- **Live:** file events with a 0.5 s latency; each batch rereads the changed folders' parents. Size changes apply at once. Folders coming or going rewrite every array and republish the whole snapshot, and the rest of the volume makes and removes folders constantly, so those apply at most every 30 s (or at once when someone waits for every change with `synchronize`). When applying takes longer than 50 ms the next apply waits up to nine times as long, at most ten seconds, so a burst of churn costs a bounded share of one efficiency core. Dropped events rescan the subtree they name. Wrapped event ids, a replaced root or rescans of most of the index walk the disk again, at most once every five minutes; in between the snapshot is marked uncertain and surveys don't use it.
- **Open files:** every 3 s it lists the person's own files open for writing (libproc: `proc_listpids`, `PROC_PIDLISTFDS`, `PROC_PIDFDVNODEINFO`) and rereads the folders of those that grew or shrank. A log an agent is still writing shows up before it is closed, which FSEvents alone would not report. Listing costs a system call per descriptor, so a process whose logical writes (`proc_pid_rusage`) haven't moved keeps the files it had, except on every tenth tick, which also catches writes through mappings; a path (`PROC_PIDFDVNODEPATHINFO`) is read only for a file that is new or changed size. With about 2,400 open writers that took a scan from 55–70 ms to 8–14 ms.
- **Persist:** saves the index every ten minutes and when it stops; changes not applied yet stay after the saved event id, so the next start replays them. Compaction, which rewrites every array, runs only when folders came or went or when replaced entries add up.
- **Warm state:** the process census, the rules' territories and the last coverage report are kept for 75 s, 15 min (two after folders came or went) and 90 s, and refreshed ahead of time only while someone asked in the last hour.
- **XPC:** a Mach service of the same name answers `status`, `coverage`, `census`, `checkpoint` and `synchronize`. Both sides require the other to be the same app: in release builds its bundle identifier signed by MUTX's team, in debug builds the identifier alone. `mutx --coverage`, `--status` and the app's Coverage view ask it first.

### What's in shared memory

The resident publishes a snapshot in a POSIX shared memory object (`shm_open`, mode 0600, named `/mutx.<uid>.<pid>.<n>`); `disk-index.shared` in the support folder names it. A memory-mapped file would do the same, but macOS writes its dirty pages back to disk within about 15 seconds (measured: a 64 MB sparse mapping was fully allocated on disk after 15 s), which would turn every publish into disk writes.

- **Header:** magic, version, owner uid, writer pid, a heartbeat, writer statistics, the scope's roots, and one word holding the current generation and which of two slots is current.
- **Two slots**, each a complete snapshot behind a sequence counter that is odd while it is written. The writer fills the slot readers aren't using, then flips the current word; readers check the sequence before and after reading and retry if it moved, so they never block the writer and never see half a snapshot. Every index a reader takes from the mapping is bounds-checked.
- **Per folder, in struct-of-arrays order and 128-byte aligned:** subtree bytes, files and folders in one 16-byte entry, so a size lookup is one load; parent, subtree size, entries, newest date, flags (unreadable, kept, Git checkout, dataless), inode, and the generation that last changed it.
- **Names** of folders, and a path hash table (open addressing, 1.5 slots per folder) from the hash of a full path to its record, with case- and normalization-insensitive fallback as on APFS.
- **A change log** of the last 16,384 total changes by generation, for "what grew since generation G".

A change that only replaced folders' numbers updates just those folders and their ancestors in both slots; folders coming or going republish the whole snapshot.

Readers (`SharedIndex`) answer the size of a folder, its children and what changed since a generation without a system call, in nanoseconds. Rule surveys use the snapshot in place of their index when it covers their roots. A folder holding another root, such as `/private` holding `/private/tmp`, is recorded without it; `--size` adds such roots back and lists them, and walks of such a folder go to the disk. Without a resident, or once it stopped (it marks the snapshot retired), everything falls back to the file as above.

### Privacy

The index, its file and the shared snapshot hold folder paths and names, sizes, counts, dates, inode numbers and flags. Never file names, contents or arguments. The open-file scan keeps only the folder of each file it found. The shared memory object and the file are readable only by their owner, and nothing leaves the Mac.

### Commands

- `mutx --index [--json]`: opens the whole-volume index and reports its size, age and how long loading, replaying and saving took; with a resident running, its statistics instead (generation, applies, publishes, folders read again, subtrees walked again and dropped events, CPU time, resident and peak memory). `--verify` also walks the disk and lists folders whose numbers differ. `--bench` times 10 million random lookups against the running resident's snapshot (mean, p50, p99) and how long a new folder, a closed file and a file still open take to appear.
- `mutx --size <path> [--since <generation>] [--json]`: a folder's total and largest subfolders; with `--since`, the folders below it whose total changed after that generation and by how much. MCP: `folder_usage`.

## Permissions

Each one is optional. Onboarding shows all of them on one step, with what you lose without each, and reads their state live. Settings → Access shows the same list later.

| Permission | Why | Without it |
|---|---|---|
| Full Disk Access | Coverage can measure all of home, including Desktop, Documents and other apps' data, with no prompt per folder. The hourly LaunchAgent inherits it, so unattended runs never stop at a prompt. | Those folders are skipped and listed as unreadable. Storage and rules work as before. |
| Notifications | Low disk space, fast growth and what a scheduled tidy reclaimed. | Status shows only in the app and menu bar. |
| Background item | The hourly LaunchAgent (`SMAppService.agent`) that runs `MUTX --tidy --trigger scheduled`. macOS lists it under Login Items → Allow in the Background. | No hourly cleanup runs. You can still clean up manually. |
| Login item | Opens MUTX at login, so free space and the last tidy stay in the menu bar. | Open MUTX yourself after a restart. |
| System helper | Measures root-only areas and deletes old installers, Xcode copies, simulator files and caches you approve (`SMAppService.daemon`). Approved in Login Items. | System areas stay unmeasured and untouched. |
| Endpoint Security | Only in builds with an Endpoint Security profile. Shows which agent wrote what, and where. Approved in Login Items & Extensions, plus Full Disk Access for the extension. | MUTX sees folder sizes, not who wrote them. |

MUTX detects Full Disk Access by opening files only that permission allows, such as `~/Library/Safari/Bookmarks.plist` and the system `TCC.db`. These fail with `EPERM` and never prompt. Recent macOS versions keep no per-user `TCC.db`, so it isn't used as a probe. When macOS offers to quit and reopen MUTX after the switch is turned on, onboarding resumes at the same step.

First-launch discovery checks folder names in conventional code locations, skips symbolic links and stays out of Desktop, Documents and Downloads. Storage measures agent folders, `~/Pictures/Screenshots`, build caches and temporary folders. With Full Disk Access, Coverage and the optional personal review can also measure restricted locations. [Files & iCloud](#apps-files-and-icloud) keeps Desktop, Documents and iCloud items advisory. Copies skips Downloads without Full Disk Access.

The deep links are `x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles` for Full Disk Access, `x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=<bundle id>` for notifications, and `SMAppService.openSystemSettingsLoginItems()` for the background and login items.
