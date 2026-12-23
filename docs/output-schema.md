# s4ti-backend-result/1 输出说明

所有后端命令支持 `--json`（stdout 输出 JSON）和 `--out <路径>`（落盘 UTF-8 无 BOM JSON）。失败时退出码为 1，输出 `ok=false` 以及统一结构化异常字段：`code`、`stage`、`summary_zh`、`details`（最多前 30 条）与 `details_total`、`state`（含 `no_mutation_performed`）、`options[{key,label_zh,risk_note_zh,resume_hint}]`（`select_candidate` 选项另含 `id`）、`recommended_option`，同时保留兼容字段 `error` 与 `backend_version`。稳定错误码包括：`no_tray_match`、`ambiguous_selector`、`missing_target`、`tray_files_missing`、`empty_plan`、`run_dir_not_empty`、`runtime_hash_mismatch`、`unknown_command`、`unexpected_error`。

## doctor

`ok`, `runtime_files=64`, `runtime_hash_verified`, `windows`, `powershell`, `clr`, `data{mods,tray}`, `issues[]`。任一自带 runtime 文件缺失或哈希不符则 `ok=false`、`code='runtime_hash_mismatch'`、退出 1。`doctor` 不加载 S4TI 游戏索引，只校验 DLL 与定位游戏目录。

## list-tray

`ok`, `total`, `opened`, `mods_root`, `tray_root`, `items[]{id,name,type,state,source}`。id 是后端十进制 Tray ID；name 是后端 Metadata.Name；source 是 `.trayitem` 全路径。

## show

`tray`（含 `id,name,type,state,source`）, `summary{resource_references,physical_packages,positive_package_rows,direct_owned_packages,dependency_only_package_rows}`。`--name` 为大小写不敏感精确匹配；多匹配报 `ambiguous_selector`（含顶层 `candidates[]`）。

- `resource_references_detail[]`：直接来自 FindCC 的资源引用：location、file_source、origin、containers、key、父/依赖/重复链接。
- `packages_direct[]`：UsageCount>0 且至少一条资源 Owner 的 id 等于当前 Tray id。字段 usage_count、resource_rows、owner_entries、distinct_owner_ids、resources[]。
- `packages_dependency_only[]`：非零包但没有当前 Tray 的直接 Owner。

## ownership

参数：`--target <名字或数字ID>`（可重复传多个数字 ID 表示用户明确确认的组目标）、`--engine fast|legacy`（默认 `fast`）。正常流程无需传 `--engine`，`legacy` 只用于诊断对照。

- 基础字段：`ok=true`、`operation='ownership'`、`mods_root`、`tray_root`、`tray_count`、`target_count`、`remaining_tray_count`、`engine`（`'fast'` 或 `'legacy'`）、`elapsed_ms`、`warnings[]`。
- `targets[]{id,name,direct_package_count,source}`。
- `packages[]`：全库所有后端正用量包（按路径排序），每项含 `name`（完整路径）、`positive_trays[]`、`direct_owners[]`（此项不带 `class`，分类归属见下方四个分类数组）。
- 分类数组：`exclusive_to_target_group[]`（`class='exclusive_to_target_group'`，可进入自动计划的候选）；`manual_retained[]`（`class='manual_retained_global_warning'`，含 DoNotDelete/globaltuning，保留）；`dependency_only[]`（`class='dependency_only_not_directly_owned'`，纯依赖无主项，保留）；`shared[]`（`class='shared_with_remaining_trays'`，剩余角色仍在用，保留）。
- `summary`：`target_direct_package_union`、`shared_with_remaining`、`exclusive_to_target_group`、`manual_retained`、`dependency_only`。
- `warnings`：当 `exclusive_to_target_group` 为空时含 `'no_exclusive_mods'`。
- 异常：未传 `--target` 报 `missing_target`；名字/ID 无匹配报 `no_tray_match`（`options` 含 `select_other_target`、`abort_keep`）；名字匹配多条报 `ambiguous_selector`（含 `candidates` 和带 `id` 的 `select_candidate` 选项及 `select_group`、`abort_keep`）。

## plan

参数：`--ownership <ownership.json>`、`--out-dir <RunDir>`、可选 `--no-tray`。纯文件读与 SHA-256 计算，不加载游戏索引。

生成 `<RunDir>\mods_plan.json` 与 `<RunDir>\run.json`：
- `mods_plan.json`：`schema='s4ti-backend-cleanup-plan/1'`、`environment{mods_root,tray_root}`、`actions.tray` 与 `actions.mods`。每个 action 含 `name`、`category`（`'tray'` 或 `'mods'`）、`path`、`size`、`sha256`。MOD 动作只取 `exclusive_to_target_group`；Tray 动作取目标角色 `.trayitem` 及其在 `tray_root` 顶层 `*!<hex16>.*` 的全部配套文件。若 `mods=0` 且 `tray>0`，`mods_plan.json`、`run.json` 和 stdout JSON 都写 `warnings=['no_exclusive_mods']`。
- `run.json`：`schema='s4ti-run-meta/1'`、`managed_by='s4ti-character-mods'`、`status='planned'`、`created_at`、`run_dir`、`warnings`、`journal_path`（回收完成后由回收器更新为 `'completed'` 并填 `completed_at`）。
- 失败情形：总动作数为 0（含 `--no-tray` 且无独占 MOD）报 `code='empty_plan'`；目标 `.trayitem` 缺失报 `code='tray_files_missing'`；`RunDir` 已有 `status='completed'` 的 `run.json` 或回收 journal 报 `code='run_dir_not_empty'`。

## recycle_files.ps1 输出

参数：`-PlanPath`、`-JournalPath`、可选 `-RetentionWindow`（默认 3，0 关闭）、`-SandboxRecycleBin`（**仅测试用**模拟回收目录）。

- 落盘：`<journal目录>\recycle_journal.json`、每次运行结束的 `run_result.json`（失败时另有同内容 `exception_report.json`），stdout 最后一行 `RESULT_JSON <run_result.json全路径>`。
- journal 记录字段：`id`、`category`、`path`、`expected_size`、`expected_sha256`（及 `sha256_before`）、`status`（`'recycled'`）、`verified=true`、`started_utc`、`completed_utc`、`sha256_after`、`recycle_dir`、`recycle_info`、`recycle_payload`、`recycle_original_path`、`deleted_utc`、`recycle_payload_size`。真实回收站模式 `recycle_dir` 为 `$Recycle.Bin` 对应 SID 目录、`recycle_payload`/`recycle_info` 为 `$R...`/`$I...` 文件名；沙盒模式额外有 `recycle_mode='folder'`，`recycle_dir` 为沙盒根目录、`recycle_payload`/`recycle_info` 为 `'payload\<名>'`/`'meta\<名>'` 相对路径。
- journal `status`：`'in_progress'`、`'precheck_failed'`（全量预检失败，0 文件移动）、`'stopped_on_failure'`（执行中某文件失败即停）、`'completed'`（全部完成）。
- `run_result.json` 成功：`ok=true,status='completed',completed_count,newly_recycled,total_count,journal_path,plan_path,pruned_runs,prune_warning`。失败：`ok=false,status,stage,code`（如 `'precheck_failed'`、`'hash_mismatch'`、`'file_locked_or_access_denied'` 等）、`summary_zh`、`failed_item{path,error,still_at_source}`、`state{verified_completed,not_started,verified_paths,journal_path,plan_path,newly_recycled}`、`options`（含 `resume` / `replan` / `abort_keep`，有已完成项时含 `rollback`）、`recommended_option`。

## restore_recycled.ps1 输出

参数：`-JournalPath`、可选 `-WhatIf`。倒序还原所有 `status='recycled'` 且 `verified=true` 的记录（`recycle_mode='folder'` 走沙盒还原，否则走 Windows 回收站 `$I`/`$R` 解析）。原路径已存在或 meta/payload 哈希不符记入 `conflicts`，绝不覆盖；成功移回后核对 SHA-256 并删除回收站 `$I` 或沙盒 meta。报告写 `<JournalPath>.restore.json`（字段 `journal_path,completed_at,restored,conflicts,previous_restored_count`），stdout JSON 含 `ok`、`restored_count`、`total_restored_count`、`conflict_count`、`conflicts`、`report_path`、`dry_run`；有冲突退出 1，否则 0。

## prune_runs.ps1 输出

参数：`-RunRoot`、`-Window`（默认 3）、可选 `-SandboxRecycleBin`。合格条件：`run.json` 合法且 `managed_by='s4ti-character-mods'`、`status='completed'`、`completed_at` 非空，journal 存在且 `status='completed'` 且所有记录 `recycled` + `verified`。合格数 `>= Window` 且 `Window >= 2` 时清最旧 `Window - 1` 个。stdout JSON：`{ok, pruned=[<目录名>...], pruned_details=[{name,from,to}...], kept=[<目录名>...], skipped=[{dir,reason}...], sandbox_mode}`，退出 0。