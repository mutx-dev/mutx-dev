# Handoff, 2026-12-13

MUTX is paused after 2.1.0. Nothing below has started.

## Live

- v2.1.0 (main 6746606d) is published as latest, notarized. Main is now b9f40822, which only changes the rule count text and `Tools/budget.sh`'s mode.
- Cask `mutx-desktop` 2.1.0 in mutx-dev/homebrew-tap.
- mutx.dev runs `Site/` from b9f40822 on the Vercel project mutx-maintenance. Deploy manually from inside `Site/`.

## Open

1. **Root helper untested on a signed build.** Settings → Access → "Measure and tidy system areas" registers MUTXHelper (SMAppService daemon). Someone at the Mac has to approve it in Login Items. If it fails, hide the switch in the next release. It is off by default.
2. **perf/window (604cf3cd)**, from the tidy session, is ready for 2.1.1. It cuts a hidden window's memory from 112 MB to about 60 MB. The user decides whether to release it. The rest of the combined Bollard and MUTX budget (under 1% CPU, under 100 MB) is the user's call. Don't relaunch to the menu bar or split the window into its own process without asking.
3. **Flaky tests.** Both pass on rerun:
   - `SurveyCacheTests.aDeletedFolderDropsOutAndItsParentIsMeasuredAgain` (FSEvents timing)
   - `LivenessTests.theCensusSeesWorkingDirectoriesAndOpenFiles` (mapped-region race under load)
4. **CI doesn't run.** GitHub Actions jobs never start because the account has a billing lock. Releases are gated locally (`swift test`, lint, `Tools/release.sh`).
5. **No quiet-Mac benchmark yet.** The published runs were taken at a load of 4 to 9. Run `Tools/bench.sh` with the root `~/Developer` on an idle Mac and add the results to `docs/benchmarks/`.
6. **The `dist/bench` resident LaunchAgent is killed with OS_REASON_CODESIGNING**, even after `Tools/sign.sh`. Benchmarks run the resident in the foreground (`--resident --seconds N`) instead.
7. **Endpoint Security entitlement.** The request draft is in `~/Developer/Artifacts/mutx-endpoint-security-request/`. It has not been sent.
8. **Cleanup the user decides on:**
   - Merged worktrees under `MUTX/worktrees` (r2–r7, tidy-*, perf-idle, tidy-regenerable-hk).
   - A leaked 28 GB test fixture at `~/Developer/Scratch/mutx-mac-2027/Test Mac`.
