import Foundation

/// A real, throwaway repository. The vocal and master edits merge cleanly
/// but together they clip the output. A fourth branch creates a Git conflict.
package final class Example: Sendable {
    private let scratch: Scratch
    package let folder: URL
    package static let command = "sh Tests/levels.sh"
    package static let selection = ["mix/vocals", "mix/master", "player/meters"]

    package init() async throws {
        let scratch = try Scratch()
        self.scratch = scratch
        let folder = scratch.url.appendingPathComponent("Soundcheck", isDirectory: true)
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var git = Git(at: folder)
        git.extra["GIT_COMMITTER_DATE"] = "2026-01-02T09:00:00Z"
        git.extra["GIT_AUTHOR_DATE"] = "2026-01-02T09:00:00Z"
        try await git.text("init", "--quiet", "--template=", "-b", "main")
        try Self.write(Self.levels, to: "Mix/levels.sh", in: folder)
        try Self.write(Self.test, to: "Tests/levels.sh", in: folder)
        try Self.write("meter=mono\nhold_ms=500\n", to: "Player/meter.conf", in: folder)
        try Self.write("name=Studio\npan=0\n", to: "Mix/voice.conf", in: folder)
        try Self.write("mode=standard\n", to: "Mix/output.conf", in: folder)
        try await git.text("add", "--", ".")
        try await git.text("commit", "-qm", "Start a stereo mix")

        for (index, branch) in (Self.selection + ["mix/soft-voice"]).enumerated() {
            let checkout = scratch.url.appendingPathComponent("track-\(index)", isDirectory: true)
            try await git.text("worktree", "add", "-q", "-b", branch, checkout.path, "main")
            var tree = Git(at: checkout)
            tree.extra = git.extra
            switch index {
            case 0:
                try Self.write(
                    Self.levels.replacingOccurrences(of: "vocal_gain=2", with: "vocal_gain=6"),
                    to: "Mix/levels.sh", in: checkout)
                try Self.write("name=Close vocal\npan=0\n", to: "Mix/voice.conf", in: checkout)
            case 1:
                try Self.write(
                    Self.levels.replacingOccurrences(of: "master_gain=1", with: "master_gain=4"),
                    to: "Mix/levels.sh", in: checkout)
                try Self.write("mode=warm\n", to: "Mix/output.conf", in: checkout)
            case 2:
                try Self.write("meter=stereo\nhold_ms=850\n", to: "Player/meter.conf", in: checkout)
                try Self.write(
                    "Show the left and right channels separately.\n", to: "Player/notes.md", in: checkout)
                continue
            default:
                try Self.write(
                    Self.levels.replacingOccurrences(of: "vocal_gain=2", with: "vocal_gain=0"),
                    to: "Mix/levels.sh", in: checkout)
            }
            try await tree.text("commit", "-qam", "Adjust \(branch)")
        }
    }

    private static func write(_ text: String, to path: String, in directory: URL) throws {
        let file = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private static let levels = """
        # Studio mix · all levels in dB
        input_peak=-8

        # Lead vocal
        vocal_gain=2
        vocal_pan=0

        # Stereo output
        master_gain=1
        ceiling=0

        """

    private static let test = #"""
        #!/bin/sh
        set -eu
        . ./Mix/levels.sh
        peak=$((input_peak + vocal_gain + master_gain))
        printf 'Input     %3d dB\nVocal     %+3d dB\nMaster    %+3d dB\n' "$input_peak" "$vocal_gain" "$master_gain"
        printf '\nPeak      %+3d dB\nCeiling   %3d dB\n\n' "$peak" "$ceiling"
        if [ "$peak" -gt "$ceiling" ]; then
          echo "Output clips by $((peak - ceiling)) dB."
          echo "Reduce the vocal or master gain."
          exit 1
        fi
        echo 'Output stays within the ceiling.'
        """#
}
