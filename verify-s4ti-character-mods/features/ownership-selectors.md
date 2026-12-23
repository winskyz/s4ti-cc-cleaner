# Ownership selectors and fast/legacy engines

Ownership lets a user inspect which `.package` files a selected Tray character (or a group of selected characters) directly owns, which are shared with remaining characters, which are dependency-only, and which are manually retained. Selectors resolve by numeric ID or exact display name; the fast engine is the default, and the legacy engine is the parity reference.

## Sub-features

- `ownership-fast-default` runs `ownership` with the default `fast` engine and reports `engine='fast'` plus numeric `elapsed_ms`.
- `ownership-legacy-compare` reruns the same targets with `--engine legacy` and compares the exclusive/shared/dependency/manual-retained path sets with 0 differences.
- `selector-case-insensitive-exact` resolves the same character by display name in upper and lower case; substring or fuzzy matches are not accepted.
- `selector-no-match` fails closed with `code='no_tray_match'` when the selector matches no Tray entry.
- `selector-ambiguous` fails closed with `code='ambiguous_selector'` and a non-empty `candidates` array when two or more entries share the display name; the harness builds this condition in a temporary Tray directory from a dynamic ASCII-name character, and candidates are never merged.
- `group-targets` passes several numeric `--target <id>` values in one ownership call and computes exclusivity against the remaining Tray set.

## How to get to it (user POV)

- Run `s4ti-backend.ps1 ownership --target <id> [--target ...] [--engine fast|legacy] --json --out <ownership.json>` in a terminal.
- Run `s4ti-backend.ps1 show --id <数字id>` or `show --name '<名字>'` to open one character through the same selector rules.
- Select a target from the `list-tray` inventory by its numeric ID or exact name.

## Driving it with verify.ps1

Preconditions:

- `doctor` is healthy: exit `0`, `ok=true`, `runtime_files=64`, `runtime_hash_verified=64`.
- The real Tray library is reachable at the resolved `-TrayRoot` (or explicit `-TrayRoot`); at least one entry is `OPENED`.
- The harness drives only real `powershell.exe -File` child processes; no internal function is dot-sourced.

- **Fast engine default.** Run `verify.ps1 -Scenario ownership`. The harness invokes `s4ti-backend.ps1 ownership --target <动态选取的id> --engine fast --json --out "<EvidenceDir>\<run-id>\ownership-fast.json"`. Observable: exit `0`; `ok=true`; `engine='fast'`; `elapsed_ms` is a number; `targets[]` each carry `id`, `name`, and `source`; `summary` reports `target_direct_package_union`, `shared_with_remaining`, `exclusive_to_target_group`, `manual_retained`, `dependency_only_rows`.
- **Legacy parity comparison.** The harness reruns the same target with `--engine legacy --out "<EvidenceDir>\<run-id>\ownership-legacy.json"`. Observable: exit `0`; compare the path sets of `exclusive_to_target_group`, `shared`, `dependency_only`, and `manual_retained` between the two JSONs; every set matches 0 differences.
- **Case-insensitive exact match.** The harness calls `show --name '<Name>'` and `show --name '<name>'` for the dynamically selected character. Observable: both resolve to the same numeric `id`; a non-matching substring does not resolve.
- **No match.** The harness targets a synthetic absent name (`zzz-no-such-name-<guid>`). Observable: exit `1`; `ok=false`; `code='no_tray_match'`; `options` contain `select_other_target` and `abort_keep`; `recommended_option='abort_keep'`.
- **Ambiguous selector (harness-built fixture).** The harness dynamically picks one opened character whose name is pure ASCII, copies its full Tray companion files twice into a temporary `tray-root` under the run work directory, with two different `!0x<id16>` instance prefixes but the same `Metadata.Name`. It then calls `ownership --target <名字> --tray-root <临时目录>` (the same selector also works through `show --name`). Observable: exit `1`; `ok=false`; `code='ambiguous_selector'`; top-level `candidates[]` lists at least two `{id,name,state,source}` entries; `options` include `select_candidate` (per candidate, with an `id` field), `select_group`, and `abort_keep`; `recommended_option='abort_keep'`; no merged candidate is reported. The temporary Tray directory is removed after the check. This assertion does not depend on the real library already containing duplicate display names.
- **Group targets.** The harness picks two opened numeric IDs and calls `ownership --target <id1> --target <id2>`. Observable: exit `0`; `target_count=2`; exclusivity is computed against the remaining Tray set; the fast-vs-legacy comparison for the group also yields 0 path-set differences.

## Gotchas

- Selection is exact match only; substring, fuzzy, or partial-name matches must fail closed.
- On ambiguity the command does not merge candidates and does not start the full-library scan; the failure payload must carry `candidates` and the contract option keys.
- The ambiguous fixture lives only in the run's temporary Tray directory; the real library is not duplicated or renamed. The temp directory is deleted in the check's `finally` block.
- The fast and legacy engines must be compared on full `ownership.json` classification arrays, not on counts alone.
- Never invent candidates to make the ambiguous case pass; the fixture copies real Tray files from a dynamically selected character, so the two resolved entries are genuine opened items.
- `ownership` classification against a group must use the remaining Tray set, not each target in isolation.
