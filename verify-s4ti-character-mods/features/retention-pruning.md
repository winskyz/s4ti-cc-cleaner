# Retention pruning of run directories

The pruner keeps only the newest N−1 completed and verified run directories under a run root, moving the oldest surplus directories to the recycle bin (or the sandbox recycle folder in tests). Failed runs, directories without a valid `run.json`, and journals that are incomplete or unverified are strict skips and are never moved.

## Sub-features

- `prune-keeps-newest-N-1` with `Window=3`, five completed runs leave the newest 3 completed directories in place; a single prune call removes only the oldest `Window-1` = 2.
- `prune-moves-oldest-to-bin` the oldest 2 completed directories are moved to `<SandboxRecycleBin>\_pruned_runs\` in sandbox mode, with a manifest record.
- `decoy-dirs-skipped` directories with `stopped_on_failure`, `precheck_failed`, no `run.json`, an unverified journal, or a missing journal appear in `skipped` and remain untouched.
- `prune-manifest` each pruned directory records `{original_path, moved_path, moved_at}` in `<SandboxRecycleBin>\_pruned_runs\pruned-manifest.json`.

## How to get to it (user POV)

- The recycler calls `prune_runs.ps1 -RunRoot <RunRoot> -Window <RetentionWindow>` automatically after a completed journal when the run directory has a valid `run.json`.
- The harness invokes `prune_runs.ps1 -RunRoot <RunRoot> -Window 3 -SandboxRecycleBin <sandbox>\RecycleBin` directly against a prepared run root with completed and decoy directories.
- Read the prune stdout JSON for `pruned`, `kept`, `skipped`, and `sandbox_mode`.

## Driving it with verify.ps1

Preconditions:

- `doctor` is healthy (exit `0`, `ok=true`, `runtime_files=64`, `runtime_hash_verified=64`).
- A prepared run root under the scratch work directory holds five valid completed run directories plus the decoy directories listed below; nothing is written to the real library.
- The harness passes `-SandboxRecycleBin <sandbox>\RecycleBin` so pruned directories move into the sandbox `_pruned_runs` folder instead of the real Recycle Bin.

- **Five completed runs, Window=3.** The harness creates five run directories, each with a valid `run.json` (`managed_by='s4ti-character-mods'`, `status='completed'`, non-empty `completed_at`, `journal_path` inside the directory) and a journal `status='completed'` whose every record is `recycled` and `verified`; `completed_at` values are staggered oldest to newest. It then runs `prune_runs.ps1 -RunRoot <RunRoot> -Window 3 -SandboxRecycleBin <bin>`. Observable: exit `0`; stdout JSON `ok=true`; with 5 eligible dirs and `Window=3`, `pruned` lists the oldest 2 (`run-1`, `run-2`); `kept` lists `run-3`, `run-4`, `run-5`; `sandbox_mode=true`. This single-call case is separate from a repeated-trigger rhythm where each new completed run re-prunes the surplus.
- **Oldest moved to sandbox bin.** Observable: the 2 pruned directories exist under `<bin>\_pruned_runs\<目录名>` (with a timestamp suffix if the target name already exists); they are gone from the run root; `<bin>\_pruned_runs\pruned-manifest.json` contains one record per pruned directory with `original_path`, `moved_path`, `moved_at`.
- **Decoy strict skip.** The harness prepares alongside: a `stopped_on_failure` directory, a `precheck_failed` directory, a directory with no `run.json`, a directory whose journal has an unverified record, and a directory whose journal file is missing. Observable: each appears in `skipped` as `{dir=<full path>, reason}`; none is moved out of the run root; no decoy appears under `_pruned_runs`.
- **Qualified-only ordering.** Observable: only directories passing every qualification check (valid `run.json`, managed_by match, completed status, completed_at present, journal present and completed, all records verified) are sorted by `completed_at` ascending and eligible for pruning; Window=1 or an eligible count below Window prunes zero directories.

## Gotchas

- The pruner inspects only direct child directories of the run root, not nested subdirectories.
- A completed `run.json` whose journal path points outside the directory, or whose journal is missing/incomplete/unverified, is not eligible and must be skipped.
- In sandbox mode moved directories go to `_pruned_runs`; a name collision gets a time suffix, never an overwrite.
- Real-bin mode sends directories through `FileSystem.DeleteDirectory(...,SendToRecycleBin)`; the sandbox flag controls which branch runs, and the proof checks the correct destination for the mode.
- Pruning is driven through the helper script as a real child process; do not delete candidate directories directly from the harness.
