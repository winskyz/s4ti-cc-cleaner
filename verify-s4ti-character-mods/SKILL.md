---
name: verify-s4ti-character-mods
description: Verification skill for the s4ti-character-mods S4TI backend CLI (Windows PowerShell 5.1 commands plus the filesystem and Windows Recycle Bin). Use when asked to verify the five backend commands doctor/list-tray/show/ownership/plan, the recycle/restore/prune helpers, case-insensitive exact selectors, plan merging of Tray files and exclusive mods, sandboxed end-to-end recycling against a real character, or retention pruning of run directories.
---

# Verify s4ti-character-mods

This skill drives the real `s4ti-character-mods` CLI the way a user would: each command starts its own Windows PowerShell 5.1 process, evidence (exit code, stdout JSON, stderr, persisted JSON, filesystem snapshots) is captured under an evidence directory, and every test fixture is restored and hash-verified before cleanup. Nothing here dot-sources the backend or helper internals; all results must come from real `powershell.exe -File` invocation.

## Launch

The app under test is a short-command CLI with no long-running server. There is no daemon to start or stop: every drive starts a fresh child process with:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File <被测脚本> <参数>
```

Before spawning any PS 5.1 child process, clean the child `PSModulePath` to the built-in modules only: `'C:\Program Files\WindowsPowerShell\Modules;C:\Windows\system32\WindowsPowerShell\v1.0\Modules'`. A host pwsh module path inherited by the child can break built-in module resolution (for example `Get-FileHash` failing to load), which would make the backend `doctor` and the recycler fail for environmental reasons rather than product reasons.

The backend script is `E:\M4测试\s4ti-skill-opt\skill\scripts\s4ti-backend.ps1`; the helper scripts are `E:\M4测试\s4ti-skill-opt\skill\scripts\recycle_files.ps1`, `E:\M4测试\s4ti-skill-opt\skill\scripts\restore_recycled.ps1`, and `E:\M4测试\s4ti-skill-opt\skill\scripts\prune_runs.ps1`.

First readiness check (`doctor`, read-only):

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\skill\scripts\s4ti-backend.ps1" doctor --json --out "<EvidenceDir>\<run-id>\doctor.json"
```

Data roots are resolved the same way the backend does: the Windows Documents known folder, then OneDrive environment variable candidates, under `Electronic Arts\The Sims 4`, picking `Mods` and `Tray`; explicit `--mods-root <dir>` and `--tray-root <dir>` on every command override that resolution. On this machine the resolved root is `D:\wendang\Electronic Arts\The Sims 4` (do not hard-code it in fixtures; pass the resolved paths or let the CLI resolve them).

Ready standard for `doctor`:

- exit code `0`;
- `ok=true`;
- `runtime_files=64`;
- `runtime_hash_verified=64`.

If `doctor.ok=false`, the structured failure carries `code='runtime_hash_mismatch'`, `stage='doctor'`, a Chinese `summary_zh`, `options`, and `recommended_option='abort_keep'`; do not drive any mutation against that instance.

Isolation: each verification run creates a unique working subdirectory `$WorkRoot\<时间戳-PID>\` with its own sandbox `Mods`, `Tray`, and `RecycleBin` folders. Never run two drivers against the same RunDir or the same sandbox root at the same time; concurrent runs would mutate shared fixture state. There is no background process to tear down: the only processes launched are the per-command CLI child processes recorded by this run (see Cleanup).

Teardown at the end of a run: restore recycled fixtures through `restore_recycled.ps1`, verify snapshot hashes, remove the scratch working subdirectory, and leave all evidence in place (see Cleanup and Evidence).

## Doctor

`doctor` is the read-only health check. Run it before any other drive whenever state looks uncertain. It verifies the 64 bundled runtime files against their SHA-256 manifest and reports any mismatch.

Read-only consistency checks this skill performs around the doctor snapshot:

1. Capture the doctor result JSON (`doctor.json`) with `runtime_files` and `runtime_hash_verified`.
2. Record the sandbox initial manifest as `(相对路径, size, sha256)` tuples for every file under the sandbox `Mods` and `Tray` folders.
3. After any test recycling and restore, rebuild the same manifest and compare it to the initial one: the proof standard is 0 differences in file count, path set, size, and SHA-256.
4. On mismatch, the doctor-side structured failure is `code='runtime_hash_mismatch'` with `stage='doctor'`; the verification run records the failing hash list and stops mutation.

`doctor` never loads the S4TI backend initialization, never writes to the real Mods/Tray folders, and never touches the Windows Recycle Bin.

## Drive

All drives go through stable handles: numeric Tray IDs (`--target <id>`, repeated for a group), complete `.package` paths in plan actions, and fixed CLI parameters. Do not reach into internal functions, setters, or private scripts.

Backend commands (in `s4ti-backend.ps1`):

- `doctor` — readiness check described above.
- `list-tray` — read-only inventory; returns `total`, `opened`, `tray_root`, `mods_root`, and `items[]` with `id`, `name`, `type`, `state`, `source` (the `.trayitem` full path).
- `show --id <数字id>` or `show --name '<名字>'` — one character's index. `--name` is case-insensitive exact match. Zero matches: exit `1`, `ok=false`, `code='no_tray_match'`. More than one match: exit `1`, `ok=false`, `code='ambiguous_selector'`, candidates are never merged, and the payload carries `candidates[]` (`{id,name,state,source}`) plus `options` and `recommended_option='abort_keep'`.
- `ownership --target <id或名字> [--target ...] [--engine fast|legacy]` — classification. Default engine is `fast`; `--engine legacy` is the comparison reference. Successful output keeps `mods_root,tray_root,tray_count,target_count,remaining_tray_count`, `targets[]` (with the added `source`), `summary`, the classification arrays `exclusive_to_target_group`, `manual_retained`, `dependency_only`, `shared`, and `packages[]`, and adds `engine`, `elapsed_ms`, and `warnings` (`'no_exclusive_mods'` when the exclusive set is empty).
- `plan --ownership <ownership.json> --out-dir <本次运行目录RunDir> [--no-tray]` — pure file-read and hash command. It merges Tray companion files and exclusive MODs into one plan: `actions.tray` matches `*!0x<id16>.*` at the top level of `tray_root` and forces the `.trayitem`本体 (`target.source`) into the set; `--no-tray` produces `tray=@()`. Zero actions fail closed with `code='empty_plan'`; mods=0 with tray>0 keeps `ok=true` but writes `warnings=@('no_exclusive_mods')` into the result JSON, `mods_plan.json`, and `run.json`. The plan writes `<RunDir>\mods_plan.json` and `<RunDir>\run.json` (`schema='s4ti-run-meta/1'`, `managed_by='s4ti-character-mods'`, `status='planned'`); an existing `run.json` with `status='completed'` is refused with exit `1` and `code='run_dir_not_empty'`.

Helper commands:

- Recycle:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\skill\scripts\recycle_files.ps1" -PlanPath "<RunDir>\mods_plan.json" -JournalPath "<RunDir>\recycle_journal.json"
```

Production default: no `-SandboxRecycleBin` — files go to the real Windows Recycle Bin through `Microsoft.VisualBasic.FileIO.FileSystem.DeleteFile(...,SendToRecycleBin)` with the `$I`/`$R` verification. Test/sandbox only: add `-SandboxRecycleBin <dir>` to treat that folder as the recycle bin. The parameter is regular PowerShell parameter style, not `--` style. `-RetentionWindow <int>` defaults to `3`; `0` disables retention pruning.

- Restore:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\skill\scripts\restore_recycled.ps1" -JournalPath "<RunDir>\recycle_journal.json"
```

Add `-WhatIf` to report the restore plan without moving files. Restored targets that already exist are recorded as conflicts and are never overwritten; payload and meta are never deleted on conflict. The report lands at `<JournalPath>.restore.json`.

- Prune:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\skill\scripts\prune_runs.ps1" -RunRoot "<RunRoot>" -Window 3
```

Add `-SandboxRecycleBin <dir>` only in sandbox tests to move old run directories into `<SandboxRecycleBin>\_pruned_runs\` instead of the real Recycle Bin.

Sandbox versus production: `-SandboxRecycleBin` is restricted to test and simulation. Production cleanup passes no such parameter and recycles through the real Windows Recycle Bin.

## Evidence

Every command record captures: the invoked executable, argument list, child PID, exit code, raw stdout, raw stderr, and the persisted JSON path (`--out`). Persisted evidence files named by the contract:

- `ownership.json` — ownership classification result;
- `mods_plan.json` — plan with `actions.tray` and `actions.mods`;
- `run.json` — run meta (`schema`, `managed_by`, `status`, `warnings`, `journal_path`);
- `recycle_journal.json` — recycle journal (`schema='s4ti-recycle-journal/1'`, `status`, per-record `verified`);
- `run_result.json` — recycler outcome with `ok`, `status`, counts, `pruned_runs`, `prune_warning`, and failure `options`;
- `restore.json` / `<JournalPath>.restore.json` — restore report with `restored[]`, `conflicts[]`;
- doctor and tray snapshots under the run evidence directory.

Evidence location: default `E:\M4测试\s4ti-skill-opt\evidence\verify-skill\<run-id>\`, where `<run-id>` is a timestamp plus PID; `-EvidenceDir <dir>` overrides the root. A `latest-run.json` pointer at the evidence root always names the most recent run directory.

Proof standards:

- Real user path only: every result comes from a real `powershell.exe -File` child process. Dot-sourcing backend or helper functions to fabricate a result is forbidden.
- Real Recycle Bin untouched in sandbox mode: snapshot the current user's real Recycle Bin `$I*` filename set before the run, and after sandboxed recycling verify the same set has zero new `$I` entries. Trusting the parameter name alone is not proof.
- Real Mods/Tray untouched: record file counts and the full (or sampled, where the library is large) SHA-256 list of the real `Mods` and `Tray` folders before the run; after the run, counts and hashes must be unchanged.
- Sandbox restore 0-diff: after `restore_recycled.ps1`, the sandbox `(相对路径, size, sha256)` manifest must match the initial manifest 100% — same file count, same path set, same size and SHA-256 for every file, 0 differences.
- Mutation side effects are observed with a second read: after recycling, re-run `list-tray`/`show` against the sandbox to confirm the target ID is gone and a remaining character still opens; inspect the journal and the recycle folder contents, not just the exit code.

## Cleanup

- Process cleanup: only stop child processes this run recorded (by recorded PID). If a command hangs, stop that recorded PID with `Stop-Process -Id <pid>`. Never kill all `powershell` processes by name; that would end unrelated sessions and the harness itself.
- Fixture restore: before scratch cleanup, call `restore_recycled.ps1 -JournalPath <journal>` for every journal this run completed recycling. In the `finally` block, restore any journal not yet restored, and fall back to the initial sandbox backup to copy back any missing files. After restore, compare the sandbox manifest to the initial manifest; any remaining difference marks the whole run failed.
- Scratch state: remove only the run's own working subdirectory under `$WorkRoot`.
- Evidence is never deleted: the `evidence` directory survives cleanup. After cleanup, verify the evidence still exists, for example:

```
Test-Path "E:\M4测试\s4ti-skill-opt\evidence\verify-skill\<run-id>\summary.json"
```

A cleanup that removes the proof artifacts fails this check.

## Helpers

The shipped harness is `scripts\verify.ps1` inside this skill directory. It is self-contained and runs under Windows PowerShell 5.1 via `powershell.exe -File`.

Parameters:

- `-SkillDir <dir>` — the production skill copy under test. Default `E:\M4测试\s4ti-skill-opt\skill`.
- `-BaselineSkillDir <dir>` — read-only baseline reference, optional. Default `E:\M4测试\s4ti-skill-opt\baseline-skill`.
- `-EvidenceDir <dir>` — evidence root. Default `E:\M4测试\s4ti-skill-opt\evidence\verify-skill`.
- `-WorkRoot <dir>` — scratch root; the harness creates a unique timestamp-PID subdirectory per run. Default `E:\M4测试\s4ti-skill-opt\test-work\verify-skill-run`.
- `-Scenario <name>` — one of `all`, `ownership`, `plan`, `recycle-restore`, `sandbox-real`, `retention`. Default `all`.
- `-LiveRecycleBinSmoke` — switch, off by default. When explicitly on, the harness recycles one small temporary text/pseudo-package file through the real Windows Recycle Bin and restores it via `restore_recycled.ps1`, then verifies the corresponding `$I`/`$R` entries are gone and the file is back with matching hash. All other scenarios use the sandbox recycle folder.
- `-ModsRoot <dir>`, `-TrayRoot <dir>` — explicit real library roots; if omitted, resolved by Documents/OneDrive candidates under `Electronic Arts\The Sims 4`, matching the backend `Require-Roots` rules.

Default safety mode: dry-run/sandbox safe. The harness never passes `-SandboxRecycleBin` to production real-bin paths; sandbox scenarios route recycling through `<run-work>\sandbox\RecycleBin`. Real-library access is read-only except the opt-in `LiveRecycleBinSmoke` file.

Example invocations:

Full verification:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\.cursor\skills\verify-s4ti-character-mods\scripts\verify.ps1" -Scenario all
```

One feature area:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\.cursor\skills\verify-s4ti-character-mods\scripts\verify.ps1" -Scenario sandbox-real
```

With explicit roots and evidence directory:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\.cursor\skills\verify-s4ti-character-mods\scripts\verify.ps1" -Scenario ownership -ModsRoot "D:\wendang\Electronic Arts\The Sims 4\Mods" -TrayRoot "D:\wendang\Electronic Arts\The Sims 4\Tray" -EvidenceDir "E:\M4测试\s4ti-skill-opt\evidence\verify-skill"
```

Opt-in real Recycle Bin smoke check alongside the chosen scenarios:

```
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "E:\M4测试\s4ti-skill-opt\.cursor\skills\verify-s4ti-character-mods\scripts\verify.ps1" -Scenario recycle-restore -LiveRecycleBinSmoke
```

The harness writes `summary.json` into the run evidence directory with per-scenario `ok`, failure reason, evidence paths, and restore-consistency result. Exit code is `0` only when every selected scenario passes and the restored sandbox manifest has 0 differences; otherwise exit `1`.
