# Handoff, 2026-12-13

MUTX is paused after 2.1.3. Nothing below has started.

## Live

- v2.1.3 is published as latest and notarized: hourly tidying, open at login and system areas can be turned on on a fresh install, and Tidy Now works while a check runs.
- Cask `mutx-desktop` 2.1.3 in mutx-dev/homebrew-tap.
- mutx.dev runs `Site/` from main on the Vercel project mutx-maintenance. Deploy manually from inside `Site/`.

## Open

1. **Root helper untested on a signed build.** Settings → Access → "Measure and tidy system areas" registers MUTXHelper (SMAppService daemon). Someone at the Mac has to approve it in Login Items. If it fails, hide the switch in the next release. It is off by default.
2. **Window memory.** perf/window shipped in 2.1.2: a window out of sight for five minutes drops from 112 MB to about 60 MB. The rest of the combined Bollard and MUTX budget (under 1% CPU, under 100 MB) is the user's call. Don't relaunch to the menu bar or split the window into its own process without asking.
   - **Where the 60 MB comes from.** Once the window's views are freed, the live heap is about 21 MB, but Malloc Small keeps about 52 MB dirty from fragmentation. A launch that never opens the window rests at 27 to 30 MB and 0.00 to 0.05% CPU, so MUTX's 40 MB share is met only until the window is first used. `WINDOW=1 Tools/budget.sh` fails the 40 MB line for this reason. `malloc_zone_pressure_relief` returned nothing.
   - **Relaunch into the menu bar.** Drafted and dropped. When the window has been out of sight for 10 minutes, nothing is scanning or tidying, no sheet is open and there's been no input for 60 seconds, save `WindowMemory` and the panel models, quit, and once the old pid exits run `open -g -a <bundle> --args -launchInMenuBar YES`. Reopening the window then restores from the saved state. This gets back to about 30 MB, but the process restarts in the background, and the in-flight-work checks have to be exact.
   - **Window in its own process.** The cleaner long-term fix: keep the menu bar and resident work in the main process and host the window in a helper that exits when the window has been closed for a while. Memory then returns to the menu-bar figure without a restart. It's a large change across the window's models and their bindings.
3. **Flaky tests fixed in 2.1.2.** The survey cache now drops entries for folders that are gone under a changed parent, since FSEvents may report only the parent. The census test accepts that a second `swift test` process maps the same bundle. Nine full runs passed at load 14–28.
4. **CI doesn't run.** GitHub Actions jobs never start because the account has a billing lock. Releases are gated locally (`swift test`, lint, `Tools/release.sh`).
5. **No quiet-Mac benchmark yet.** The published runs were taken at a load of 4 to 9. Run `Tools/bench.sh` with the root `~/Developer` on an idle Mac and add the results to `docs/benchmarks/`.
6. **The `dist/bench` resident LaunchAgent is killed with OS_REASON_CODESIGNING**, even after `Tools/sign.sh`. Benchmarks run the resident in the foreground (`--resident --seconds N`) instead.
7. **Endpoint Security entitlement.** The request draft is in `~/Developer/Artifacts/mutx-endpoint-security-request/`. It has not been sent.
8. **Cleanup the user decides on:**
   - Merged worktrees under `MUTX/worktrees` (r2–r7, tidy-*, perf-idle, tidy-regenerable-hk).
   - A leaked 28 GB test fixture at `~/Developer/Scratch/mutx-mac-2027/Test Mac`.
