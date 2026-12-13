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
- `system`: a root-owned item that the optional system helper checks again as root and moves into its holding folder. See [System areas and Endpoint Security](#system-areas-and-endpoint-security).

**Agent worktrees.** Removal loses only what exists nowhere else, so MUTX keeps a worktree only for that:

- uncommitted or untracked files, hidden edits, a paused Git operation, nested repositories, unpushed submodules
- ignored files it can't rebuild, such as `.env` or notes. Dependency and build output, and ignored entries that hold nothing but symbolic links (agents link `.context` and `node_modules` to the main checkout), lose nothing.
- a lock, a process using it, an active T3 thread or a protection
- unpushed commits only when the repository itself is in a temporary folder. Otherwise the commits stay on their branch, and the executor pins a detached HEAD under `refs/mutx/` before removal.

Landed worktrees qualify after 24 idle hours and the rest after a week, or after 48 hours in a temporary folder, where macOS starts deleting files untouched for three days. Both rules are `recoverable`, so they run automatically only once the person turns them on.

**Dependencies and build output.** Two rules share one walk of the project folders and the same evidence for every folder. Git ignores it and tracks nothing inside it. Git tracks the manifest beside it (`package.json`, `Package.swift`, `Cargo.toml`, …). Where the kind has lockfiles, one pins what an install would restore. No process works anywhere in the checkout or in a worktree that links to the folder. The checkout has no edit, index change or untracked file newer than the rule's idle time. For build output, MUTX read the whole tree, so its newest write counts as activity.

- `idle-dependencies` (`recoverable`, two weeks): `node_modules`, `.venv`, `venv`, `Pods`, `.terraform` and `.pixi`. Restoring them takes a lockfile install (`npm ci`, `uv sync`, `pod install`), which the finding names. Packages installed by hand don't come back.
- `idle-build-outputs` (`regenerable`, 72 hours): `.build`, `target`, `DerivedData` inside a checkout, `.next`, `.turbo`, `.nuxt`, `.svelte-kit`, `.parcel-cache`, `.gradle`, `.angular`, `.dart_tool`, `.mypy_cache`, `.pytest_cache`, `.ruff_cache`, `.tox`, `.nox`, `.zig-cache`, `zig-cache`, `.stack-work` and `dist-newstyle`. The build command people already run recreates them with no extra step, so they're tidied automatically. 72 hours outlasts a weekend away (Friday evening to Monday morning is about 63 hours), so returning to a checkout doesn't start with a full rebuild, and it matches macOS's own three-day cleanup of temporary files. 48 hours would empty most build folders every weekend. A week would hardly differ from dependencies. A Rust `target` can take long to rebuild; raise the rule's hours or protect the checkout where that matters. Build folders are often the largest items MUTX removes, and a build brings them back, so items this rule trashed in an automatic run skip the grace period: the next unattended run empties them from Trash, an hour later on the hourly schedule. Until then Undo still puts them back. Deleting them outright instead would bypass the journal's identity checks and receipts for a saving of one hour.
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

**Grace:** items trashed by automatic runs stay in Trash for `policy.graceHours` (72 by default), or for a rule's own shorter `graceHours` (0 for `idle-build-outputs`). After that, MUTX permanently removes only the items it moved itself, matched by identity. Items a person trashed after review stay until the person empties Trash. Items the system helper holds have no Trash to empty, so they are deleted after the grace period whoever approved them, even with automatic tidying off.

**Corrections:** MUTX learns from the person without a model. Putting back an item a rule removed (Undo, `mutx --undo`), or protecting a path a rule found in the last survey, records a correction for that rule in `policy.json` under `corrections`, with the item, its scope and the date. The scope is the item's folder, or for worktree removals the repository (its common Git directory). Corrections only ever make a rule ask first:

- A rule never again acts on its own on an item the person put back. The item appears for review with "You restored this on <date>".
- A rule with corrections of two or more items in one scope asks first everywhere in that scope; its mode elsewhere is unchanged, and the app says why when it happens.
- Moving a put-back item to Trash again with Redo takes its correction back.

`--explain` and MCP `explain_path` list the corrections at, around or beside a path, and `--status` and `status.json` (`demotedScopes`) count the scopes where a rule asks first. `mutx --forget-corrections [rule]` or **Forget Corrections** on a rule clears them. Agents can't: MCP has no tool for it. An entry this build can't read is skipped rather than failing the policy file.

**Journal:** `~/Library/Application Support/dev.mutx.desktop/journal.jsonl`, append-only. Undo works across restarts. The journal never stores file contents, commands from repositories or transcripts.

**Survey cache:** a survey keeps what it measured in `survey-cache.plist` beside the journal: tree sizes and dates, folder listings and per-worktree Git results, each with the folders it depends on. The next survey replays FSEvents from the saved event id and measures again only what changed below those folders. Lost or wrapped event history, another volume's history, an event id from the future or a cache over a day old starts over. It holds paths, sizes, dates, file identities and Git-derived names and counts, never file contents. Only finding reads it. Acting checks every item from scratch.

**Snapshot:** a survey of every shipped rule is saved to `survey.json`. The app shows it at launch, marked "Updating…" until the new survey finishes, and `mutx --plan --cached` plans from it at once. A plan is as old as its survey, so one from a survey over an hour old can't be applied.

## Rules

Every shipped rule, in the order the engine runs them. **Idle** is the default idle time; policy can change it. Rules that act by `report` list what they find with its size and never act.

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
| `orphan-worktree-folders` | irreplaceable | review | 3 d | trash | Agent worktree folders whose Git link is broken. Review their files before removing them. |
| `git-temp-objects` | regenerable | automatic | 1 h | trash | Half-written packs and quarantine folders that a stopped fetch, push or gc left in a repository's object store. |
| `worktree-report` | irreplaceable | review | — | report | Agent worktrees with uncommitted or precious files, unpushed commits in a temporary repository, a paused Git operation, an active T3 thread, a lock or a process using them. Listed for their size only. |
| `idle-dependencies` | recoverable | review | 14 d | trash | node_modules, virtual environments and other lockfile installs that Git ignores, in checkouts nobody touched for two weeks. |
| `idle-build-outputs` | regenerable | automatic | 72 h | trash | Build output and tool caches that Git ignores and the next build recreates, in checkouts nobody touched for three days. |
| `build-caches` | regenerable | automatic | 14 d | trash | Next.js, Turborepo, SwiftPM module and Rust incremental caches that Git ignores and nobody used for two weeks. |
| `xcode-derived-data` | regenerable | automatic | 14 d | trash | Per-project build products in Xcode's DerivedData that no build touched for two weeks. |
| `xcode-device-support` | recoverable | review | 30 d | trash | Symbols Xcode copied from older OS versions, keeping the two newest per platform. |
| `unavailable-simulators` | regenerable | automatic | 24 h | command | Shut-down simulators whose runtime is no longer installed, so they can't boot. |
| `simulators` | recoverable | review | 30 d | command | Shut-down simulators not booted for a month, including ones never booted. |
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
| `local-models` | irreplaceable | review | — | report | Models that LM Studio, Ollama, Hugging Face, PyTorch and Whisper downloaded. Listed for their size. |
| `vm-disks` | irreplaceable | review | — | report | Disk images of agent sandboxes and container VMs, with each vendor's own way to shrink them. |
| `installed-toolchains` | recoverable | review | — | report | Language runtimes, CLI tools, editor extensions and agent runtimes. Listed for their size. |
| `agent-app-data` | irreplaceable | review | — | report | History, state and plugin data of coding agents and their apps. Listed for their size; the apps manage them. |
| `system-installers` | recoverable | review | 30 d | system | Install macOS apps in /Applications for a macOS older than the one running. |
| `system-simulator-caches` | regenerable | review | 7 d | system | Simulator caches in /Library/Developer/CoreSimulator built for an earlier macOS build. |
| `system-simulator-runtimes` | recoverable | review | 30 d | system | Simulator runtimes in /Library/Developer that no simulator of any user on this Mac uses. |
| `system-xcode-copies` | recoverable | review | 30 d | system | Root-owned Xcode copies in /Applications older than the selected Xcode. |
| `system-library-caches` | regenerable | review | 30 d | system | Entries in /Library/Caches, other than Apple’s, that nothing changed for a month. |
| `system-areas` | irreplaceable | review | — | report | Sizes of system databases, logs, Spotlight, caches, simulator files, installers and other accounts’ temporary folders. |

The `system-` rules find nothing until the system helper is on, and always ask first, whatever their class.

The tool folders among these use the same evidence: a tracked manifest beside the folder, Git ignores the folder, and a lockfile where one pins the restore. `.terraform` and `.pixi` are installs from a lockfile, so `idle-dependencies` keeps them; the rest are rebuilt by the tool that made them, so they're build output.

### Compared with other cleaners

Checked on 2026-12-13 against the sources of [kondo](https://github.com/tbillington/kondo/blob/master/kondo-lib/src/lib.rs), [Mole](https://github.com/tw93/Mole/blob/main/lib/clean/dev.sh) and [DevCleaner for Xcode](https://github.com/vashpan/xcode-dev-cleaner/blob/master/DevCleaner/Model/XcodeFiles.swift), and the documented behavior of npkill, `brew cleanup`, `docker system prune` and `xcrun simctl runtime`.

| Others target | MUTX |
|---|---|
| Project build and dependency folders (kondo, npkill, Mole `purge`) | `idle-dependencies`, `build-caches`. Not `build`, `bin`, `obj`, `vendor`, `deps` or Unity and Unreal folders: the names are too generic to tell from source. |
| Xcode DerivedData, DeviceSupport, Archives, documentation cache (DevCleaner, Mole, CleanMyMac) | `xcode-derived-data`, `xcode-device-support`, `xcode-archives` (review only), `xcode-caches` |
| Simulators and runtimes (`simctl delete unavailable`, `simctl runtime delete`, Mole) | `unavailable-simulators`, `simulators`, `simulator-runtimes` (through `simctl runtime delete`) |
| `brew cleanup`: old kegs, downloads, logs | `homebrew-old-versions`, `homebrew-cache`, Homebrew logs in `dev-tool-logs`. Old cask versions stay. |
| `docker system prune`: build cache, dangling images, stopped containers, volumes | `docker-build-cache`, `docker-dangling-images`, `docker-stopped-containers` (review only), `docker-volumes` (report). Networks hold no space. |
| Package caches: npm, pnpm, Yarn, Bun, pip, uv, Poetry, PDM, conda, Cargo, Go, Gradle, Maven, CocoaPods, Composer, SwiftPM, pre-commit (Mole, CleanMyMac) | `package-manager-caches`, `download-caches`, `app-caches`. Go modules, Maven, pnpm's store, Dart's pub cache, NuGet and Coursier are reported, because builds read them in place. |
| Android SDK, emulators, Gradle daemons (Mole) | `android-system-images`, Android and Gradle caches in `app-caches` and `download-caches`, virtual devices in `vm-disks` |
| JetBrains, VS Code and Electron app caches and logs (Mole, CleanMyMac) | `ide-caches`, `dev-tool-logs`, `app-caches`, `electron-app-caches` |
| iOS device backups, crash reports (CleanMyMac) | `ios-backups` (review only), `diagnostic-reports` |
| Browser caches, mail downloads, language files, app leftovers (CleanMyMac, Pearcleaner, Mole) | Out of scope: not what developer tools or agents leave. |

## System areas and Endpoint Security

Both are optional and off by default. Neither sends anything off the Mac.

### The system helper

Settings → Access → **Measure and tidy system areas** (also on the onboarding permissions step) registers a LaunchDaemon with `SMAppService.daemon(plistName: "dev.mutx.desktop.helper.plist")`. The plist ships in `Contents/Library/LaunchDaemons`; its `BundleProgram` is `Contents/MacOS/MUTXHelper`, a separate executable in the app bundle. macOS asks you to approve it in System Settings → General → Login Items & Extensions. It starts on demand when MUTX connects and exits a minute after the last connection. Turning the switch off deletes held items whose grace ran out, then unregisters it; anything still held waits in the holding folder until you turn it on again.

The helper offers one narrow XPC Mach service, `dev.mutx.desktop.helper`. Every connection must come from MUTX's own signature, `anchor apple generic and identifier "dev.mutx.desktop" and certificate leaf[subject.OU] = "95MRXX25LF"`, which `NSXPCConnection.setCodeSigningRequirement` checks on every message. Debug builds run as `dev.mutx.desktop.debug.helper` and accept only the ad hoc signed debug app (`identifier "dev.mutx.desktop.debug"`), which anyone could imitate, so they are for development only. The app checks the helper's signature the same way. Moving, restoring, purging and the page cache need the connecting user to be an administrator; measuring doesn't.

| Call | What it does |
|---|---|
| `version` | The interface version. App and helper from different builds refuse each other. |
| `measure` | Sizes of root-only areas: `/private/var/db` with `diagnostics` and `uuidtext`, the Spotlight index, `/private/var/log`, `/private/var/vm`, `/Library/Caches`, `/Library/Developer/CoreSimulator`, `/Library/Updates`, each macOS installer app, and other accounts' `/private/var/folders` as one total with a folder count. Sizes only, never names inside. |
| `candidates` | Root-owned items that pass every check below right now. |
| `hold(request)` | Moves one item into the holding folder after checking it again. |
| `restore(id)` | Puts a held item back. |
| `purge(id, graceHours)` | Deletes a held item after the grace period, never less than a day. |
| `held` | Items in the holding folder. |
| `purgePageCache` | Runs `/usr/sbin/purge`, at most every five seconds. Only `mutx --purge-page-cache` calls it, for `COLD=1 Tools/bench.sh`. |

There is no call that runs a command or deletes a path the client names. A hold names one of five cleanups and a path, and the helper decides the rest:

| Cleanup | Folder | Evidence |
|---|---|---|
| `installer` | `/Applications` | `Install macOS <name>.app` for a release older than the running macOS. Unknown names are skipped. |
| `simulatorCache` | `/Library/Developer/CoreSimulator/Caches/dyld` | A folder named for a macOS build other than the running one. |
| `simulatorRuntime` | `/Library/Developer/CoreSimulator/Profiles/Runtimes` | A `.simruntime` whose identifier no `device.plist` of any user's simulators or test devices names. A device set it can't read keeps every runtime. |
| `xcode` | `/Applications` | `Xcode*.app` older than the Xcode `xcode-select` picks for the system. The rule also skips the one it picks for you. |
| `libraryCache` | `/Library/Caches` | Any entry except `com.apple.*` and hidden ones. |

**Checked again as root, every time.** The path is absolute and plain and its folder is exactly the cleanup's folder. The folder opens without following any symbolic link (`O_NOFOLLOW_ANY`) and belongs to root. The item is not a link, belongs to root and is on the same volume. The cleanup's evidence holds. No `.mutx-keep` sits above it and no protected name inside it. Everything inside is readable and unchanged for the cleanup's idle time (30 days, 7 for simulator caches) or the rule's, if longer. No process of any user or of the system holds it: the helper takes its own census of every process's working directory, executable, open and mapped files, and an incomplete census refuses. Its identity still matches the finding's fingerprint.

**Holding, Undo and grace.** The move is one rename on the same volume (`RENAME_EXCL`), through the folder descriptor the checks used, into `/Library/Application Support/MUTX/Held/<run>/<id>/`, which only root can read. The helper writes its own manifest there before and after the move, and MUTX's journal records the held path. Undo asks the helper by id; it moves the item back only while it and its original folder are the ones it recorded, and never replaces anything. After `policy.graceHours` the next tidy run asks the helper to delete it. Nothing root-owned is ever deleted directly. A refusal from the helper changes nothing and isn't counted as a failure.

The rules add your own gates: your protected paths, your process census and your `xcode-select`. Markers inside folders you can't read are the helper's to check.

`kern.maxvnodes` stays as macOS sets it: no measurement here shows MUTX's scans reaching the vnode limit. macOS may refuse to move an app in `/Applications` without App Management permission; the helper then reports the refusal and changes nothing. That path hasn't been exercised as root yet.

### Endpoint Security

`MUTXEndpoint` is a system extension built on Endpoint Security. It is built with every package but embedded only in builds made with an Endpoint Security provisioning profile, because Apple must grant the entitlement first.

It subscribes only to `NOTIFY` events: `CREATE`, `WRITE`, `CLOSE` (modified files only), `RENAME`, `UNLINK`, `TRUNCATE` and `CLONE`, plus `FORK`, `EXEC` and `EXIT` to follow process trees. It never subscribes to `AUTH` events, so it can't block or delay a file operation. It mutes its own process with `es_mute_process`, system targets (`/System`, `/dev`, `/private/var/db`, `/private/var/vm`, `/private/var/log`, Spotlight and FSEvents stores, and `/Library/Application Support/MUTX`) with `ES_MUTE_PATH_TYPE_TARGET_PREFIX`, and system daemons in `/System/Library`, `/usr/libexec` and `/usr/sbin` with `ES_MUTE_PATH_TYPE_PREFIX`. `/usr/bin` stays visible, because agents run `git`, `cp` and `rm`.

Each write is charged to the nearest coding agent above the writing process (Claude Code, Codex, Cursor Agent, Gemini CLI, OpenCode, Aider, Amp), else to the outermost app it runs in, such as Terminal, else to the process itself. A file's growth is its allocated size now minus the size last seen, so a file that grows while it stays open counts with every write. A file first seen at a write starts from its size then, so that first write isn't counted and nothing is counted twice. Renames move bytes between folders without charging anyone. Clones share blocks until written.

Once a minute it appends one record per user to `/Library/Application Support/MUTX/Endpoint/<uid>/<yyyy-mm-dd>.jsonl`: each changed directory with its net and written bytes, files created and deleted, and bytes per program, plus each program's totals. The folders belong to root, each user's folder lists only to root, and each day file belongs to its user alone. Fourteen days are kept. Records hold directory paths, program names, executable paths and pids, never file names, contents or arguments. Settings shows the largest, for example "Claude Code wrote 38 GB in /private/tmp in the last day". The changed directories are exact, with no FSEvents coalescing, so the disk index can measure just those folders again. The resident indexer takes such a list (`ResidentIndexer.changed(folders:)`); reading the spool into it is still to come.

**Building it.** With `ES_PROFILE` (the extension's profile) and `ES_APP_PROFILE` (the app's, with `com.apple.developer.system-extension.install`) set, and a `SIGNING_IDENTITY`, `Tools/build.sh` embeds `Contents/Library/SystemExtensions/dev.mutx.desktop.endpoint.systemextension` with its profile, and `Tools/sign.sh` signs it with `com.apple.developer.endpoint-security.client` and the app with the install entitlement. Without `ES_PROFILE` the bundle has neither the extension nor any entitlement: restricted entitlements without a matching profile stop the app at launch. `Tools/verify-release.sh` checks that.

**Turning it on.** In such a build, Settings → Access shows **See which agent writes what**. It submits an `OSSystemExtensionRequest`; MUTX must be in `/Applications`. Approve the extension in System Settings → General → Login Items & Extensions → Endpoint Security Extensions, and give it Full Disk Access, which every Endpoint Security client needs. Turning the switch off removes it.

## Surfaces

- **App:** a Tidy section that shows how much space was reclaimed and what is next, plus the rule list with per-rule modes, the worktree census, coverage, and activity with Undo. The app surveys when it comes to the front or the menu bar panel opens, at most once per monitoring interval. In the background it surveys nothing and only rereads the journal for notices, so a closed window costs no CPU; the LaunchAgent keeps `status.json` current.
- **Menu bar:** free space, reclaimed today, the next run and the last run's result.
- **Schedule:** a LaunchAgent (`SMAppService.agent`) runs `MUTX --tidy --trigger scheduled` hourly, even when the app is closed. It has no UI and makes no network calls.
- **CLI** (bundle executable, symlinked as `mutx` by the user):
  - `--status`, `--plan [--cached]`, `--apply <plan-id>`, `--tidy`, `--undo <run-id>`, `--protect <path>`, `--explain <path>`, `--forget-corrections [rule]`, `--rules`, `--worktrees`, `--coverage`, `--usage`, `--hook-snippet claude|codex`
  - `--index [--verify | --bench]`, `--size <path> [--since <generation>]`, `--resident [--seconds <n> | --enable | --disable]` (see [Disk index](#disk-index))
  - `--json` everywhere
  - Exit codes: 0 done, 2 refused or partial, 3 nothing to do, 1 error
- **MCP** (`MUTX --mcp`, stdio):
  - `tidy_status`, `tidy_plan`, `tidy_apply` (automatic findings only, unless a plan id from a person is given)
  - `explain_path`, `protect_path`, `list_rules`, `worktrees`, `usage_summary`, `disk_coverage`, `folder_usage`
- **Hooks:** a harness can run `mutx --tidy --trigger hook --scope <cwd>` when a session ends. That cleans what the session left behind, deterministically, with no model call.
- **Bollard:** MUTX reads `bollard --json` workload directories, including project roots and every member's working directory. Bollard can read `~/Library/Application Support/dev.mutx.desktop/status.json` to show reclaimable bytes per project.

## Coverage

The Coverage view measures the whole data volume without root: home, `$TMPDIR`, `/private/tmp`, then every place `/usr/share/firmlinks` says the data volume appears (`/Applications`, `/Library`, `/Users`, `/opt`, `/private`, `/usr/local` and others) and `/System/Volumes/Data` for the rest. It counts physical blocks and each hard link once, and walks a folder that holds another root only once. Each measured byte falls in exactly one category, checked in this order:

| Category | What it is |
| --- | --- |
| **Explained by rules** | Inside a rule's territory or a storage location MUTX tracks. |
| **Known project work** | Inside a Git checkout (a folder with a `.git` folder or file) or a bare repository (`HEAD`, `objects` and `refs`) that no rule explains. Dependency and build folders inside checkouts stay with their rules. A walk root is never a checkout itself, so a dotfiles repository in home doesn't claim all of home. |
| **Your files** | Desktop, Documents, Downloads, Movies, Music, Pictures, Public, iCloud Drive (`Library/Mobile Documents`), `Library/CloudStorage`, media libraries (`.photoslibrary`, `.musiclibrary`, `.tvlibrary`, `.imovielibrary`, `.fcpbundle`, `.logicx`, `.band`, `.aplibrary`, `.lrdata`, `.sparsebundle`) and folders in home named `archive*` or `backup*`. They're recognised by place and folder type; MUTX never reads their contents. |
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

Runs record the volume's free and purgeable space before and after, and each entry's promised bytes. Since items go to Trash first, space returns when Trash is emptied, so a run records how much it left there, and a purge records the items it emptied, what they promised and the change in free space. Reports, `--status`, `status.json` (`promised`, `inTrash`, `freed` on the last run) and Activity show "Promised X · free space +Y during the run · Z returns when Trash is emptied". Free space also moves with everything else on the Mac, so Y is evidence, not proof.

Rules that explain without acting (`.report` findings) list what they keep with its size: `local-models` (LM Studio, Ollama, Hugging Face, PyTorch, Whisper), `vm-disks` (Claude's VM bundle, OrbStack, Colima, Lima, Tart), `installed-toolchains` (rustup toolchains other than the default, uv, pipx, pnpm, Go modules, editor extensions, agent runtimes) and `agent-app-data` (agent histories and app profiles). Each names the vendor's own way to shrink it. `docker-volumes` reports the same way. Reports never count toward pending bytes. `app-caches` (browser-engine and compiler caches of agent and editor apps, a week idle with the app closed), `download-caches` (pipx, `~/Library/Caches/bun`, Yarn 2's global cache, Deno, CocoaPods, Cargo, Gradle wrapper downloads, Poetry, PDM, Composer, conda and app update downloads, a month idle) and `agent-app-logs` (the Codex and Claude apps' logs) act. The pip, Yarn 1, Bun install, Gradle, SwiftPM and Go caches belong to the tool cache rules above.

### Temporary folders on macOS

Verified on macOS 27.2.1 (26B131) on 2026-12-12:

- **Daily, `/private/tmp`:** `/System/Library/LaunchDaemons/com.apple.tmp_cleaner.plist` runs `/usr/libexec/tmp_cleaner` every day in the midnight hour (`StartCalendarInterval` `Hour 0`). The script deletes, on the local volume, every regular file under `/tmp` whose access, modification and change times are all more than three days old, then every empty folder older than three days. Only X11 lock files and quota files are exempt. A checkout there loses single files nobody opened for three days, even while it's in use. `launchctl print system/com.apple.tmp_cleaner` showed three runs in three days of uptime. `/etc/periodic`, where `110.clean-tmps` used to do this, no longer exists.
- **Daily, `$TMPDIR`:** `/System/Library/LaunchDaemons/com.apple.bsd.dirhelper.plist` runs `/usr/libexec/dirhelper` at 03:35 with `CLEAN_FILES_OLDER_THAN_DAYS=3`. The binary's strings name `/var/folders/`, `/tmp/` and "Cleaning %s older than %ld days". `man dirhelper` describes only folder creation, so the exact selection is inferred, not documented.
- **At startup:** dirhelper also has a `-machineBoot` mode ("Cleanup At Startup"). After a restart at 15:56, nothing in `/private/tmp` or `$TMPDIR` was created before 15:59, while `$TMPDIR/../C` (compiler and app caches) kept entries from 2025. Both temporary folders are emptied on restart; `C` survives.

So the worktree report adds the keep reason `volatile` to kept worktrees in `/private/tmp` or `$TMPDIR` with uncommitted or untracked files, or with unpushed commits when their repository is there too, for example "In /private/tmp: uncommitted work is lost when macOS clears it". It only flags them; MUTX never moves work out of a temporary folder.

Storage shows the largest name families in temporary folders, such as `pytest-of-*`, `node-compile-cache`, `archon-*` mktemp workspaces and `claude-<uid>`. **Explain** names the rules whose territory holds a family, closest first, and what the latest survey found there.

## Disk index

Coverage, storage sizes and rule surveys read folder totals from a disk index instead of walking the disk each time. It holds one record per folder: identity, parent, name, the allocated bytes, count and newest dates of its direct files, hard links once each, and whether it could be read. Records sit in depth-first order, so a folder's subtree total is a sum over a contiguous range. It is built by a parallel walk and kept current from FSEvents.

There are two scopes, each in its own file in the support folder, named `disk-index-<key>.bin` after a hash of the index format, Full Disk Access and the roots:

- **Home and temporary folders** (home, `$TMPDIR`, `/private/tmp`): storage sizes and surveys. Rules look nowhere else, so this index doesn't replay the rest of the volume's churn.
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
| Background item | The hourly LaunchAgent (`SMAppService.agent`) that runs `MUTX --tidy --trigger scheduled`. macOS lists it under Login Items → Allow in the Background. | Nothing is tidied unless you click Tidy Now or an agent runs `mutx --tidy`. |
| Login item | Opens MUTX at login, so free space and the last tidy stay in the menu bar. | Open MUTX yourself after a restart. |
| System helper | Measures root-only areas and moves old installers, Xcode copies, simulator files and caches you approve into a holding folder (`SMAppService.daemon`). Approved in Login Items. | System areas stay unmeasured and untouched. |
| Endpoint Security | Only in builds with an Endpoint Security profile. Shows which agent wrote what, and where. Approved in Login Items & Extensions, plus Full Disk Access for the extension. | MUTX sees folder sizes, not who wrote them. |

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
