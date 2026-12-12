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
- `removeWorktree`: `git worktree remove`, without `--force`. Git itself refuses dirty trees. The receipt keeps the exact `git worktree add` line.
- `pruneWorktrees`: removes admin data only.
- `command`: a short allowlist of vendor commands, such as `xcrun simctl delete <udid>`.

**Grace:** items trashed by automatic runs stay in Trash for `policy.graceHours` (72 by default). After that, MUTX permanently removes only the items it moved itself, matched by identity. Items a person trashed after review stay until the person empties Trash.

**Journal:** `~/Library/Application Support/MUTX/journal.jsonl`, append-only. Undo works across restarts. The journal never stores file contents, commands from repositories or transcripts.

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
- **Bollard:** MUTX reads `bollard --json` workload directories, including project roots and every member's working directory. Bollard can read `~/Library/Application Support/MUTX/status.json` to show reclaimable bytes per project.

## Coverage

The Coverage view measures home (one file system, physical blocks, hard links once), `$TMPDIR` and `/private/tmp`. It attributes each large area to the rules whose territory contains it. Unexplained areas are listed by size. Unreadable paths are listed too, so the explained percentage never overstates what MUTX knows.
