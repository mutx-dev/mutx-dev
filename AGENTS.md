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
