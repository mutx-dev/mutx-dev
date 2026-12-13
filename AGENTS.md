# MUTX for Mac

MUTX keeps Macs that run coding agents tidy with deterministic rules, measures storage and usage, and lets people test Git changes together. Keep the product local and small. No account, hosted service, network call or model call. The background processes are all optional: the hourly LaunchAgent that runs the same rules headless, the resident disk indexer LaunchAgent, the on-demand root helper for system areas, and the Endpoint Security extension in builds that have one (see docs/tidy.md).

- Follow the safety model in [docs/tidy.md](docs/tidy.md). Rules only find and revalidate; the engine acts. A rule's safety class caps its mode, irreplaceable data is never automatic, and unattended runs need the user's master switch. Never preselect review items. Revalidate identity and liveness immediately before every action. Fail closed when the process census is incomplete.
- Storage checks read metadata. Only read session logs for usage when explicitly enabled. Never store transcripts, file contents or commands from repositories, and never send analytics.
- Keep storage, usage, Git, process handling and temporary files in `Sources/MUTXCore`. Keep SwiftUI, AppKit and application state in `Sources/MUTX`.
- Inspect the active worktree and preserve concurrent edits. Use a pull request for changes to `main`. Never add automated attribution or session links.
- Opening, watching, previewing and exporting must preserve user files, refs, indexes and object metadata. Every Git write used to compute a preview belongs in a private temporary directory.
- Limit discovery to chosen folders and their linked worktrees. GitHub listing is opt-in. Clone only the user's selections into a chosen destination, never over existing files. Leave sign-in to GitHub CLI.
- Only a user-confirmed check may run project code. Never prefill a command from a repository. Keep commands, logs and new-file choices out of persistent settings.
- Add regression tests in disposable fixtures. Use real temporary repositories for Git changes. Verify that stale results cannot describe a new combination. For UI work run the app, check both appearances and try the Soundcheck exercise.
- Run the commands in [CONTRIBUTING.md](CONTRIBUTING.md). Signing, release uploads and site promotion are separate explicit release actions. Keep signing identities and notary profiles out of Git.
- The archived `legacy/control-plane-1.x` branch holds the earlier services, SDK and desktop shell. Its build and deployment jobs apply to that branch only.
