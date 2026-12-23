# Recycle precheck, resume, rollback, restore

The recycler validates every pending action before moving the first file, journals partial failures so the run can resume with the same plan and journal, and offers rollback through the restore helper. Restore moves verified payloads back to their original paths, refuses to overwrite existing targets, and supports a `-WhatIf` dry run.

## Sub-features

- `precheck-zero-move` runs a full precheck that rejects a tampered second file; zero files are moved and the journal ends `precheck_failed`.
- `partial-failure-options` holds a third file open with a read-write lock so execution stops mid-batch; the failure payload lists `resume`, `abort_keep`, and `rollback` (when anything completed).
- `resume-same-paths` reruns the recycler with the same `-PlanPath` and `-JournalPath` to finish the pending item; completed verified records are skipped unchanged.
- `rollback-restore` runs `restore_recycled.ps1 -JournalPath <journal>` to bring every verified file back to its original path.
- `restore-conflict-no-overwrite` detects an existing file at a restore target, records it in `conflicts`, skips it, and never overwrites or deletes payload/meta.
- `restore-whatif` runs restore with `-WhatIf`; it reports the plan and moves nothing.
- `result-json-line` writes `run_result.json` beside the journal and prints `RESULT_JSON <run_result.json规范化全路径>` as the final stdout line.

## How to get to it (user POV)

- Run `recycle_files.ps1 -PlanPath <mods_plan.json> -JournalPath <journal.json> [-RetentionWindow 3] [-SandboxRecycleBin <dir>]`.
- On partial failure, confirm the game and any lock are released, then rerun the same command with the same `-PlanPath` and `-JournalPath` to resume.
- To roll back, run `restore_recycled.ps1 -JournalPath <journal.json> [-WhatIf]`.
- Read `run_result.json` and `<JournalPath>.restore.json` for the outcome and conflict list.

## Driving it with verify.ps1

Preconditions:

- `doctor` is healthy (exit `0`, `ok=true`, `runtime_files=64`, `runtime_hash_verified=64`).
- A sandbox fixture with several regular files in sandbox `Mods`/`Tray` has been hashed into a plan; the real library and real Recycle Bin are untouched.
- The harness passes `-SandboxRecycleBin <sandbox>\RecycleBin` for all sandbox recycler runs; production real-bin behavior is exercised only by the opt-in `LiveRecycleBinSmoke` file.

- **Precheck zero-move.** The harness tampers the second planned file's bytes after plan generation, then runs `recycle_files.ps1 -PlanPath <plan> -JournalPath <journal> -SandboxRecycleBin <bin>`. Observable: exit `1`; journal `status='precheck_failed'`; `run_result.json` has `stage='recycle_precheck'`, `code='precheck_failed'`, `state.newly_recycled=0`; no planned file has moved; `records` contain no failed attempt.
- **Partial failure and options.** The harness restores the tampered file, holds the third planned file open with `[IO.File]::Open($path,'Open','Read','ReadWrite')`, and reruns the recycler. Observable: exit `1`; journal `status='stopped_on_failure'`; `run_result.json.failed_item` names the locked file with `still_at_source` and the mapped lock/access-denied code; `options` include `resume` (resume hint: re-run with the same `-PlanPath` and `-JournalPath` after the lock is released) and `abort_keep`; if any item completed, `rollback` is also offered with the restore command hint; `recommended_option='resume'` for the locked case.
- **Resume.** The harness releases the handle and reruns `recycle_files.ps1` with the identical `-PlanPath` and `-JournalPath`. Observable: exit `0`; journal `status='completed'`; every record is `status='recycled'` and `verified=$true`; previously completed records are skipped unchanged; `run_result.json` reports `completed_count`, `newly_recycled`, and `total_count`.
- **Rollback restore.** The harness runs `restore_recycled.ps1 -JournalPath <journal>`. Observable: exit `0`; `<JournalPath>.restore.json` lists every restored `{path,sha256}`; payloads move back to `$rec.path`; restored files hash-match `expected_sha256`; corresponding meta files are removed after a successful restore.
- **Restore conflict non-overwrite.** For a second small journal, the harness pre-places a placeholder file at one target restore path before running restore. Observable: exit `1`; that path appears in `conflicts` with a reason; it is skipped without overwriting; its payload and meta are retained; other conflict-free files still restore; rerunning after removing the placeholder finishes the restore cleanly.
- **WhatIf.** The harness runs `restore_recycled.ps1 -JournalPath <journal> -WhatIf`. Observable: stdout JSON has `dry_run=true`; no payload or meta is moved or deleted; the report lists the planned restore only.
- **RESULT_JSON line.** Every recycler run writes `run_result.json` in the journal directory and prints `RESULT_JSON <run_result.json规范化全路径>` as the last stdout line; success runs keep the `RECYCLED ...` lines and the trailing `JOURNAL <path> status=<...> verified=<n>/<total>` line.

## Gotchas

- Precheck evaluates every pending action before the first move; a tampered file means the whole batch stays in place.
- The lock must be released before resume; a still-open handle makes the retried item fail again.
- Completed verified records are never deleted or rewritten on resume; only stale non-verified records for the same path are replaced.
- Restore never overwrites an existing target; conflicts are reported, not forced.
- `-WhatIf` reports only; it must not move payloads or delete meta files.
- In sandbox folder mode the journal records `recycle_mode='folder'`; the restore helper branches on that property, so sandbox and real-bin payload/meta paths resolve through `recycle_dir` plus relative `recycle_payload`/`recycle_info`.
