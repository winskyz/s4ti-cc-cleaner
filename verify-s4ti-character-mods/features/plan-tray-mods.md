# Plan merging of Tray files and exclusive mods

The plan command turns a proven-exclusive ownership result into one hash-bound action plan that merges the selected character's Tray companion files and exclusive MOD `.package` files into a single list, with warnings for plans that have no exclusive mods and strict refusal of empty plans or reused run directories.

## Sub-features

- `plan-merge-tray-mods` builds one plan combining `actions.tray` (`*!0x<id16>.*` top-level files plus the forced `.trayitem`本体) and `actions.mods` (`exclusive_to_target_group` packages).
- `plan-no-tray` produces `tray=@()` when `--no-tray` is passed.
- `plan-warnings-no-exclusive-mods` records `warnings=@('no_exclusive_mods')` when mods=0 but tray>0, in the result JSON, `mods_plan.json`, and `run.json`; the harness produces this input by running ownership once against an empty sandbox Mods root with the target's Tray companion files in the sandbox Tray root.
- `plan-empty-plan` fails closed with `code='empty_plan'` when both mods and tray actions are zero; the harness replans that same empty-sandbox ownership result together with `--no-tray`.
- `plan-run-meta` writes `run.json` with `schema='s4ti-run-meta/1'`, `managed_by='s4ti-character-mods'`, `status='planned'`, and a `journal_path` property initially `$null`.
- `plan-run-dir-not-empty` refuses to overwrite an existing `run.json` with `status='completed'`, exiting `1` with `code='run_dir_not_empty'`.

## How to get to it (user POV)

- Run `s4ti-backend.ps1 plan --ownership <ownership.json> --out-dir <本次运行目录RunDir> [--no-tray] --json`.
- Inspect the generated `<RunDir>\mods_plan.json` and `<RunDir>\run.json` in the fresh run directory.
- Reuse an existing run directory only to confirm the refusal; never let the plan overwrite a completed run.

## Driving it with verify.ps1

Preconditions:

- `doctor` is healthy (exit `0`, `ok=true`, `runtime_files=64`, `runtime_hash_verified=64`).
- A sandbox fixture has been seeded from the real library: one or two opened characters' Tray files and their exclusive/shared packages copied into the sandbox `Mods`/`Tray`; the real library itself is untouched.
- An `ownership.json` was computed against the sandbox roots before planning.

- **Merged plan.** The harness runs `plan --ownership <ownership.json> --out-dir <RunDir> --json`. Observable: exit `0`; `ok=true`; `mods_plan.json` carries `schema='s4ti-backend-cleanup-plan/1'`, `environment={mods_root,tray_root}`, `actions={tray=@(...),mods=@(...)}`; every tray action matches `*!0x<id16>.*` at the top level of `tray_root` and includes the `.trayitem`本体 from `target.source`; every mod action is a regular non-reparse file inside `mods_root` with `size` and lowercase SHA-256; action objects are `{name,category,path,size,sha256}` with `category` `'mods'` or `'tray'`.
- **No-tray plan.** The harness reruns `plan --ownership <ownership.json> --out-dir <another RunDir> --no-tray --json`. Observable: exit `0`; `actions.tray=@()`; mod actions are unchanged.
- **No-exclusive-mods warning.** The harness copies the selected character's Tray companion files into an empty sandbox Tray root and runs ownership once against an empty sandbox Mods root; with no referenced packages, `exclusive_to_target_group` is deterministically empty. It then plans against those empty-sandbox roots. Observable: exit `0`; `actions.mods.Count=0`, `actions.tray.Count>0`; the result JSON, `mods_plan.json`, and `run.json` all carry `warnings=@('no_exclusive_mods')`. This does not require the real library to happen to contain an exclusive-empty character.
- **Empty plan.** The harness replans the same empty-sandbox ownership result with `--no-tray`. Observable: exit `1`; `ok=false`; `code='empty_plan'`; `stage='plan'`; `options` include `abort_keep`; no plan file is treated as actionable.
- **Run meta.** The harness opens `<RunDir>\run.json`. Observable: `schema='s4ti-run-meta/1'`; `managed_by='s4ti-character-mods'`; `status='planned'`; `created_at` is an ISO timestamp; `run_dir` is the normalized full path; `journal_path` property exists and is initially `$null`; `warnings` mirror the plan warnings.
- **Reused run directory.** The harness plans a second time into the same out-dir that already holds a `run.json` with `status='completed'`. Observable: exit `1`; `ok=false`; `code='run_dir_not_empty'`; the existing completed `run.json` is not overwritten.

## Gotchas

- `plan` reads only files and hashes; it does not load the S4TI backend initialization, but every exclusive package listed in the ownership result must exist under the plan's `mods_root` or the plan action validation fails.
- The `.trayitem`本体 is forced into the tray action set even if the `*!0x<id16>.*` match would otherwise miss it; a missing `.trayitem` fails closed with `code='tray_files_missing'`.
- A plan with mods=0 and tray>0 still succeeds; do not treat the `no_exclusive_mods` warning as a failure.
- `run.json.journal_path` must exist as a property from the first plan; the recycler fills it only after completion.
- Do not reuse a completed run directory for a new plan; the refusal is part of the contract.
