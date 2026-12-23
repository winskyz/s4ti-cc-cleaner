# Sandboxed real-character end-to-end recycling and restore

The harness builds a sandbox Mods/Tray library seeded from the real game library: a target character's full Tray companion files and all of its exclusive `.package` files, plus some shared `.package` files kept in place as a control. It runs the real ownership → plan → recycle flow against that sandbox, proves the target is gone, shared packages survive untouched, and the real Recycle Bin is never touched; then it restores everything and checks the sandbox manifest for 0 differences.

## Sub-features

- `fixture-copy-from-real-library` dynamically selects an opened character whose exclusive set is non-empty and whose total exclusive size is moderate (<300 MB), copies its Tray files and exclusive packages into the sandbox, and copies a second untouched character's files as the remaining-character control.
- `sandbox-list-tray` opens the sandbox fixture and confirms both the target and the control character are listed before any mutation.
- `end-to-end-recycle` runs ownership → plan → recycler against the sandbox with `-SandboxRecycleBin`; the journal completes with every record `verified=true`.
- `shared-package-retained` confirms copied shared `.package` files stay in the sandbox Mods root with unchanged SHA-256 after recycling.
- `real-bin-untouched` snapshots the real Recycle Bin `$I*` filename set before and after; sandbox recycling adds zero new real-bin entries.
- `restore-zero-diff` restores every recycled file through `restore_recycled.ps1` and compares the restored sandbox manifest to the initial manifest with 0 differences in count, paths, size, and SHA-256.

## How to get to it (user POV)

- The harness lists the real Tray library, computes ownership per dynamic candidate, and filters for an appropriately sized exclusive set.
- Fixture files are copied into the run's sandbox `Mods`/`Tray`; the real `D:\wendang\Electronic Arts\The Sims 4` folders are never modified.
- The flow is ownership → plan → recycle against the sandbox, verification, restore, and hash comparison.

## Driving it with verify.ps1

Preconditions:

- `doctor` is healthy (exit `0`, `ok=true`, `runtime_files=64`, `runtime_hash_verified=64`).
- The real Tray library contains at least one opened character with a non-empty exclusive set whose combined exclusive `.package` size is under 300 MB; otherwise the scenario fails with the recorded reason, and no fixture is fabricated.
- The harness copies the target's **full** exclusive package set into the sandbox Mods (partial exclusive copies make plan validation fail on missing files), and copies a few shared packages as retained controls; a second opened character's Tray files and exclusive packages are copied as the control that remains.

- **Fixture selection.** Run `verify.ps1 -Scenario sandbox-real`. The harness calls `list-tray` on the real library, then `ownership --target <id> --engine fast` for candidates, keeping those with `exclusive_to_target_group.Count > 0` and total exclusive size `<300 MB`, preferring candidates that also have shared packages. It records the chosen IDs and package list in the evidence directory.
- **Sandbox inventory.** The harness copies the target's top-level Tray files matching `!0x<id16>.*` (including the `.trayitem`本体) and all exclusive packages, plus the control character's Tray files and exclusive packages and a sample of shared packages, into `<run-work>\sandbox\Tray` and `<run-work>\sandbox\Mods`. It then runs `list-tray` against the sandbox roots. Observable: the sandbox inventory lists both the target and the control character as opened.
- **End-to-end recycle.** The harness runs `ownership` against the sandbox, then `plan --ownership <ownership.json> --out-dir <RunDir>`, then `recycle_files.ps1 -PlanPath <plan> -JournalPath <journal> -SandboxRecycleBin <sandbox>\RecycleBin`. Observable: journal `status='completed'`; every record `status='recycled'` and `verified=$true`; the target's exclusive packages and Tray files appear in the sandbox recycle folder (`recycle_dir` = sandbox recycle bin root, `recycle_payload='payload\<文件名>'` with the original extension preserved (`.package` or `.trayitem`), `recycle_info='meta\<guid>.json'`); their source paths no longer exist.
- **Shared control retained.** The harness rehashes the shared `.package` files left in the sandbox Mods. Observable: every shared package is still at its original sandbox path with SHA-256 unchanged; the plan actions never included shared packages.
- **Target gone, control opens.** The harness reruns sandbox `list-tray` and `show` for the control character. Observable: the target ID no longer appears; the control character still opens successfully through `show`.
- **Real Recycle Bin untouched.** The harness snapshots the real current-user Recycle Bin `$I*` filename set before the run and compares it after recycling. Observable: zero new `$I` entries; the sandbox mode never wrote to the real bin.
- **Real library untouched.** Before and after the run, the harness records the real Mods/Tray file counts and hash list. Observable: counts and hashes are unchanged.
- **Restore 0-diff.** The harness runs `restore_recycled.ps1 -JournalPath <journal>`, moves every verified payload back to its original sandbox path, and rebuilds the sandbox `(相对路径, size, sha256)` manifest. Observable: restored file count, path set, size, and SHA-256 match the initial manifest 100%; 0 differences; the restore consistency JSON is written to the evidence directory.

## Gotchas

- The target's entire exclusive package set must fit the sandbox; do not copy only part of an exclusive set, because plan validation requires every listed exclusive package to exist under `mods_root`.
- Size and count filters are applied against real files on disk, not against ownership counts.
- Shared packages are retained in place; their hash must be unchanged after recycling, and they must not appear in the plan actions.
- The control character exists only to prove a remaining entry still opens; its files are not recycled and remain inside the initial manifest.
- If no candidate meets the exclusive-size and count conditions, the scenario fails with that reason; the harness must not silently pass on an empty or partial fixture.
- Restore consistency is checked after the `finally` restore; any missing or mismatched file marks the whole run failed, even if the recycling assertions passed.
