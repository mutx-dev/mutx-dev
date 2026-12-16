# MUTX for Mac

MUTX measures storage and cleans up a Mac using fixed rules. Bollard can identify active folders to skip. Keep the product local and small. No account, hosted service, telemetry, model calls or background network requests. The background processes are all optional: the hourly LaunchAgent that runs the same rules headless, the resident disk indexer LaunchAgent, the on-demand root helper for system areas, and the Endpoint Security extension in builds that have one (see docs/tidy.md).

- Follow the safety model in [docs/tidy.md](docs/tidy.md). Rules only find and revalidate; the engine acts. A rule's safety class caps its mode, irreplaceable data is never automatic, and unattended runs need the user's master switch. Never preselect review items. Revalidate identity and liveness immediately before every action. Fail closed when the process census is incomplete.
- Storage checks read metadata. Only read session logs for usage when explicitly enabled. Never store transcripts, file contents or commands from repositories, and never send analytics.
- Keep storage, usage, Git, process handling and temporary files in `Sources/MUTXCore`. Keep SwiftUI, AppKit and application state in `Sources/MUTX`.
- Inspect the active worktree and preserve concurrent edits. Use a pull request for changes to `main`. Never add automated attribution or session links.
- Scans and previews must preserve user files, refs, indexes and object metadata. Every Git write used to compute a preview belongs in a private temporary directory.
- Limit discovery to chosen folders and their linked worktrees. Only verify GitHub references for projects the user explicitly selects. Leave sign-in to GitHub CLI. Never overwrite existing files during recovery.
- Never run project code or prefill commands from a repository. Keep commands, logs and file contents out of persistent settings.
- Add regression tests in disposable fixtures. Use real temporary repositories for Git changes. Verify that a stale plan cannot act on changed files. For UI work run the app, check both appearances and exercise cleanup review with disposable items.
- Run the commands in [CONTRIBUTING.md](CONTRIBUTING.md). Signing, release uploads and site promotion are separate explicit release actions. Keep signing identities and notary profiles out of Git.

## Review evidence

Share PR review evidence as a GitHub PR artifact with [`gh pr-artifact`](https://github.com/github/gh-pr-artifact). If `gh pr-artifact --help` fails, install it with `gh extension install github/gh-pr-artifact`.

- One agent publishes per PR. Each meaningful change gets one `review-evidence` artifact covering what changed, why it matters and proof a reviewer can reproduce: commands, output, and before/after media that match. `TESTED_SHA` must be the full 40-character SHA you tested:
  `gh pr-artifact publish "$PR_URL" --name review-evidence --commit "$TESTED_SHA" --body-file review.md` (add `--attach shot.png` for each screenshot or clip `review.md` references).
- Reuse evidence the diff did not invalidate, and redo only the parts it did. Never point old proof at a new SHA, and never put private data in an artifact.
- Give reviewers the artifact URL along with the diff. The reviewer opens that exact artifact version and checks that its commit SHA is non-empty and equals the live PR head (`gh pr view "$PR_URL" --json headRefOid`). The reviewer also confirms media renders and independently checks the riskiest claim. Missing or stale evidence is a review gap, not a pass.
- If PR artifacts are unavailable (preview access is per user), note the gap in the PR and use the repo's existing review channel.
