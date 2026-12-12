# MUTX for Mac

MUTX helps a developer rehearse a combination of existing Git worktrees. Keep the product local and small. No account, agent provider, hosted service or background daemon is needed.

- Keep Git, process handling and temporary files in `Sources/MUTXCore`. Keep SwiftUI, AppKit and application state in `Sources/MUTX`.
- Inspect the active worktree and preserve concurrent edits. Use a pull request for changes to `main`. Never add automated attribution or session links.
- Opening, watching, previewing and exporting must preserve user files, refs, indexes and object metadata. Every Git write used to compute a preview belongs in a private temporary directory.
- Limit discovery to chosen folders and their linked worktrees. GitHub listing is opt-in. Clone only the user's selections into a chosen destination, never over existing files. Leave sign-in to GitHub CLI.
- Only a user-confirmed check may run project code. Never prefill a command from a repository. Keep commands, logs and new-file choices out of persistent settings.
- For core changes add a regression test with a disposable real Git repository. Verify that stale results cannot describe a new combination. For UI work run the app, check both appearances and try the Soundcheck exercise.
- Run the commands in [CONTRIBUTING.md](CONTRIBUTING.md). Signing, release uploads and site promotion are separate explicit release actions. Keep signing identities and notary profiles out of Git.
- The archived `legacy/control-plane-1.x` branch holds the earlier services, SDK and desktop shell. Its build and deployment jobs apply to that branch only.
