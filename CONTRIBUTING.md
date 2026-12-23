# Contributing to MUTX for Mac

Work from the current `main` branch of the Mac storage app. Keep cleanup rules local and protect active folders, including those reported by the optional signed Bollard app.

## Build

Use a Mac with Xcode 26 or newer, Swift 6 and Git 2.43 or newer. The distribution target is macOS 14. The package has no external Swift dependencies. Open `Package.swift` in Xcode or use the command line.

```sh
swift test -j 3 -Xswiftc -warnings-as-errors
Tools/build.sh debug
open dist/debug/MUTX.app
```

Install the Metal Toolchain in Xcode's Components settings or use `xcodebuild -downloadComponent MetalToolchain` for cleanup effects. Builds without it use a static indicator. Published releases require the compiled effect. The build script compiles the app icon and prepares an ad hoc signed development bundle. Debug builds have a separate bundle identifier. Use `JOBS=3 Tools/build.sh release` to build a universal development copy. Neither build command submits anything to Apple.

MUTX and Bollard together should stay under 1% CPU and 100 MB while nobody is looking at them, which leaves MUTX about 0.5% and 40 MB. `Tools/budget.sh` checks this. It builds an optimized copy under the debug identifier with `Tools/build.sh profile`, opens it in the menu bar and measures CPU and memory each minute. It then repeats the measurement while a scripted agent commits and adds worktrees in an isolated temporary workspace. The test leaves your workspace and session data alone. Set `WINDOW=1` to measure a window left out of sight; it frees its views after five minutes, so the check warms up for seven. Run it for changes that add timers, watchers, scans or animation.

Contributions to version 3 are covered by the [Apache License 2.0](LICENSE). Keep changes focused. Explain the behavior and how you tested it in a pull request. Never commit signing material, private logs, real worktree paths or user repositories. Send a minimal synthetic example with bug reports.

## What to check

Format changed Swift files with `swift format format --in-place path/to/File.swift`. Run the following read-only checks before opening a pull request.

```sh
swift format lint --strict --recursive Package.swift Sources Tests
for script in Tools/*.sh; do bash -n "$script"; done
shellcheck Tools/*.sh
ruff check Tools/dmg-settings.py
ruff format --check Tools/dmg-settings.py
plutil -lint Resources/Info.plist
for script in Site/*.js; do node --input-type=module --check < "$script"; done
```

- Test worktree cleanup against temporary repositories. Check that scans leave files and Git state unchanged, that local edits block removal and that Undo restores the checkout and its Git record.
- For UI changes, run the app in light and dark appearances. Try the smallest supported window and keyboard navigation. Visit Cleanup, Storage and History. Check that the selected cleanup level, list and primary action agree.
- Use disposable developer folders in **Settings → General**. Verify that changing folders invalidates the displayed plan and that protections survive relaunch. Check that manual reviews open with nothing selected. Exercise cancellation and Undo with fixtures.
- Test personal reviews with synthetic files. An equal name and size alone must never enable a move in Copies. Change either file after comparison and verify that both stay in place. Keep personal reviews out of unattended runs.
- Test GitHub verification offline with fixtures for missing access, changed history and local-only files. Never require contributors to connect a real account to run tests.
- The static site in [Site](Site) works with `python3 -m http.server 8080 --bind 127.0.0.1 --directory Site`. Check the download target, copy the Homebrew command and open the guide and privacy links at phone and desktop widths. The local server does not process Vercel redirects.

## Code layout

| Path | Responsibility |
| --- | --- |
| [Sources/MUTXCore](Sources/MUTXCore) | Cleanup rules, revalidation, worktree inspection, measurement and recovery |
| [Sources/MUTX](Sources/MUTX) | Native views, app state, commands and live refresh |
| [Sources/MUTXShared](Sources/MUTXShared) | Shared memory and atomics for the disk index |
| [Sources/MUTXSystem](Sources/MUTXSystem) | Shared checks for system storage, held items and file activity |
| [Sources/MUTXHelper](Sources/MUTXHelper) and [Sources/MUTXEndpoint](Sources/MUTXEndpoint) | Optional system helper and Endpoint Security extension |
| [Tests/MUTXCoreTests](Tests/MUTXCoreTests) | Integration and regression tests, including the app’s state transitions |
| [Resources](Resources) | Bundle manifest, layered icon, wordmark and installer background |
| [Tools](Tools) | Building, signing, notarizing and verifying the Mac packages |
| [Site](Site) | Landing page and download redirects |

The app and core share a package-scoped API. Keep application state on the main actor and Git and process work outside it. A cleanup plan belongs to its original scope and file identities. Prefer an explicit unsupported case over an inaccurate result.

## Maintainers’ release checklist

1. Set the version and increasing build number in [Info.plist](Resources/Info.plist). Update the site version and file paths in [vercel.json](Site/vercel.json) and [index.html](Site/index.html). Capture the cleanup interface with disposable fixtures if it changed.
2. Run the gates above, review the final diff and check both Mac CI jobs. Document any infrastructure outage, run the same gates locally for both architectures and keep results visible in the release record. Never waive a code failure. Release from the exact reviewed source.
3. Use a valid Developer ID Application identity and a previously configured `notarytool` Keychain profile. Install `uv` for the pinned installer builder. Provide the identity selector in `SIGNING_IDENTITY` and the profile name in `NOTARY_PROFILE` through the local release environment. Keep credentials in Keychain.
4. Run `Tools/release.sh`. This builds a universal app, signs it with a secure timestamp and hardened runtime, waits for notarization and staples the app. It separately signs, notarizes and staples the installer. Both packages are verified locally. Submission records under `dist/notary` are private.
5. Tag the reviewed commit. Create a draft GitHub release containing only the DMG, ZIP and `SHA256SUMS` from `dist/<version>/`. Verify version, checksum and release notes before making it public.
6. Download all three public assets into an empty folder. Run `Tools/verify-release.sh /absolute/path/to/downloads` and compare the public checksums with the local manifest. Launch the distributed app and try the cleanup UI on disposable folders.
7. Deploy only the contents of `Site`. Check the production download aliases against the release. The homepage, Homebrew cask and GitHub release should all point at the same installer.

See Apple’s [software distribution guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) and [notarization documentation](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
