# Benchmarks

Each folder is one run of [`Tools/bench.sh`](../../Tools/bench.sh), named for its date, time and load average. Runs on a busy Mac and on a quiet one sit side by side.

- `machine.txt`: macOS, CPU, tool versions, the MUTX commit, the folder and the load average at the start and the end.
- `totals.txt`: the bytes each tool counted, so a fast tool that skipped part of the tree can't win quietly.
- `first-scan.json`: every tool sizing the folder from scratch. MUTX starts without its index each time.
- `second-look.json`: MUTX answering again. The other tools have no index, so their second look is another full walk, the same as their first scan.
- `after-change.json`: MUTX answering right after an 8 MB file appears.
- `resident.json`, when present: lookups in the resident indexer's shared memory and how long changes take to show there (`mutx --index --bench --json`).

The JSON files are [hyperfine](https://github.com/sharkdp/hyperfine) 2 exports. The page cache stays warm unless `machine.txt` says `cold page cache`.

To run one yourself, install the tools with Homebrew (`brew install hyperfine dua-cli parallel-disk-usage gdu dust`), build a debug bundle with `Tools/build.sh debug`, then:

```bash
MUTX=dist/debug/MUTX.app/Contents/MacOS/MUTX Tools/bench.sh ~/Developer 5
```

A debug build measures slower than a release build. The published runs use a release binary in a debug-identity bundle, so they never touch the installed app's data.
