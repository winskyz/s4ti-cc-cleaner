# S4TI Character Mods verification map

This directory is the maintained source for verifying the user-facing behavior of the `s4ti-character-mods` CLI. Read the index before driving the app, then use the matching feature file as the recipe. The harness is `../scripts/verify.ps1`.

## Baseline preconditions

- Windows 10/11 with Windows PowerShell 5.1 built in; every CLI call goes through `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File ...`.
- The production skill copy lives at `E:\M4测试\s4ti-skill-opt\skill`; scripts are under `skill\scripts\` (`s4ti-backend.ps1`, `recycle_files.ps1`, `restore_recycled.ps1`, `prune_runs.ps1`).
- The real game library is resolved from the Documents known folder and OneDrive candidates under `Electronic Arts\The Sims 4` (on this machine `D:\wendang\Electronic Arts\The Sims 4`), or passed explicitly with `-ModsRoot` / `-TrayRoot`. The real Mods and Tray folders are treated read-only.
- Run `doctor` first and require `exit 0`, `ok=true`, `runtime_files=64`, `runtime_hash_verified=64`.
- Each verification run gets its own timestamp-PID working subdirectory and sandbox recycle folder; never double-drive the same RunDir or sandbox root.
- Never drive an instance or script that was not launched by this verification run; never dot-source backend/helper internals to fabricate results.

## Driving conventions

- Start every recipe from the baseline state unless its preconditions say otherwise.
- Selectors are stable handles: numeric Tray ID, repeated `--target <id>` for a group, or an exact display name (case-insensitive). Never use substring guessing.
- Treat every command as literal. Keep quoted names and flags unchanged.
- Backend drives go through `s4ti-backend.ps1`; recycle/restore/prune drives go through their own helper scripts, each started as a fresh `powershell.exe -File` child process.
- Fixtures are restored after a mutation through `restore_recycled.ps1` and hash-verified. Proof artifacts in the evidence directory are never removed during cleanup.
- Test characters and IDs are selected dynamically at runtime from `list-tray`/`ownership`; no character name or ID is hard-coded.

## Proof and skip reporting

- Capture the user action and the resulting state, not only the final exit code.
- CLI proof includes the command, argument list, stdout, stderr, exit code, and the persisted JSON path.
- Mutation proof includes a read-only second view: re-run `list-tray`/`show` against the sandbox, inspect the journal, and compare the recycle folder and retained shared packages.
- Sandbox-mode proof observes the real Recycle Bin `$I*` filename set before and after: zero new entries is required; the parameter name alone is not proof.
- Restore proof compares the sandbox `(相对路径, size, sha256)` manifest to the initial manifest: file count, path set, size, and SHA-256 must match 100% with 0 differences.
- Record the scenario ID and entry point used with every artifact.
- Report an unreachable path with the attempted command and the unmet precondition. If the real library lacks a required precondition (for example, no character with an appropriately sized exclusive package), the scenario fails with the reason recorded; do not silently pass or weaken the journey.
- Do not report a skipped entry point as verified through a different path.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior. It then uses exactly four H2 sections in this order.

1. `Sub-features` lists short IDs with one line for each behavior.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with verify.ps1` starts with `Preconditions:` and uses labeled bullets that pair each user action with an exact `verify.ps1` scenario parameter, command, and observable result.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

Keep implementation details out of the map. Name only user paths, stable handles, required state, commands, and observable proof.

## Features

- [Ownership selectors and fast/legacy engines](./ownership-selectors.md) covers case-insensitive exact matching, `no_tray_match`, `ambiguous_selector` with candidates, multi-target groups, and fast-vs-legacy classification parity.
- [Plan merging of Tray files and exclusive mods](./plan-tray-mods.md) covers the merged Tray+MOD plan, `--no-tray`, `no_exclusive_mods` warnings, `empty_plan`, `run.json` meta, and `run_dir_not_empty`.
- [Recycle precheck, resume, rollback, restore](./recycle-resume-restore.md) covers full precheck zero-move, partial-failure options, resume with the same plan/journal, rollback restore, conflict non-overwrite, and `-WhatIf`.
- [Sandboxed real-character end-to-end recycling and restore](./sandbox-real-assets-restore.md) covers copying a real character's Tray files and exclusive/shared packages into the sandbox, full recycling verification, retained shared packages, untouched real Recycle Bin, and 0-diff restore.
- [Retention pruning of run directories](./retention-pruning.md) covers keeping the newest N−1 completed runs, moving the oldest to the sandbox recycle folder, and strictly skipping failed, unmarked, or unverified decoy directories.
