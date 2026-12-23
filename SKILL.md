---
name: s4ti-cc-cleaner
description: Windows-only 模拟人生4（Sims 4）Tray 角色与独占 CC（.package MOD）极速安全清理工具（S4TI CC Cleaner，s4ti-character-mods 的极速清理版）。用于查询或删除模拟人生4角色及其独占 MOD/CC：默认 fast 引擎约 6 秒算独占归属（可切 legacy），同名角色不自动合并只列候选，单份合并计划同时回收角色 Tray 本体与独占 MOD 到 Windows 回收站（永不永久删除、可用 restore_recycled.ps1 按哈希还原），支持全量预检、断点续跑、N=3 自动保留清理与异常选项确认。用户提到删 Sims4/模拟人生4 角色、清理角色 CC/MOD、删除独占 MOD 或点名 s4ti-cc-cleaner 时使用。
---

# S4TI CC Cleaner — 极速角色与独占 MOD 清理（v1.1.0）

本技能自包含 `backend/runtime/S4TI_250831` 的已验证 S4TI 后端程序集，通过 `scripts/s4ti-backend.ps1` 调用；不使用 GUI 自动化、OCR、截图或剪贴板，不要求 S4TI 界面运行。后端只调用 S4TI 的只读方法和属性，绝不调用 S4TI 的保存/删除/更新 API。实际移除只通过 `scripts/recycle_files.ps1` 对哈希绑定的计划执行并进入 Windows 回收站（测试模式可进指定模拟回收目录），**永不直接永久删除**。

## Non-negotiable semantics（不可改变的安全语义）

- `UsageCount` 是资源/依赖引用计数，不等于使用它的角色数；一个角色可对同一个包贡献多个引用计数。
- 直接归属来自 `ResourceUsage.Owners`：只有 `Owners` 含目标 Tray 的包才是该角色直接拥有的包。依赖行（`dependency_only_not_directly_owned`）可能无直接 Owner，绝不自动删除。
- 独占性必须相对所有**剩余** Tray 判断：`fast` 引擎与 `legacy` 引擎得到完全一致的逐角色 `positive_trays` 和 `direct_owners` 集合（`fast` 只是把公共包列表构建一次，再对每个角色用原版 S4TI 的 `Pass2` + `BuildUsageList` 独立计算各自集合，不修改 DLL，结论口径与原版完全一致）。
- 分类口径：
  - `exclusive_to_target_group`：被目标组内至少一个角色直接拥有，且剩余所有 Tray 既无正用量也无直接 Owner；组内共享的独占包属于此类。
  - `shared_with_remaining_trays`：剩余 Tray 仍在直接拥有或正用量引用的包 —— 保留。
  - `dependency_only_not_directly_owned`：目标仅依赖引用但无直接 Owner —— 绝不自动删，保留。
  - `manual_retained_global_warning`：文件名含 `DoNotDelete` 或 `globaltuning`（不区分大小写）—— 全局玩法/调谐风险，保留，只向用户单独说明。
- 索引范围仅限 S4TI 后端识别的 `.package` 资源。`.ts4script`、存档内角色、游戏运行时加载不在本索引内。
- 所有命令用 Windows PowerShell 5.1（`powershell.exe`）运行。

## 选择器规则（同名不合并）

- `--name` / `ownership --target <名字>` 为**大小写不敏感的精确名字匹配**；`--id` 或 `--target <纯数字>` 按精确数字 ID 匹配。绝不使用模糊子串匹配。
- 匹配到多条时命令立即失败关闭（`exit 1`、`ok=false`、`code='ambiguous_selector'`），**绝不把同名角色自动合并**。返回顶层 `candidates` 数组（每项含 `id`、`name`、`state`、`source`）和 `options`。
- 只有用户明确选定某个 `id`，或明确选定把一组同名角色作为组处理（通过多个 `--target <id>` 显式传多个数字 ID）后，才继续执行。`--id` 传多个不会被当成组；组目标必须在 `ownership` 里重复传多个 `--target <数字ID>`。

## 标准快速流程（生产删除）

### 0. 目录约定（重要：每次运行用独立子目录）

设 `$SkillDir` 为本技能目录，`$RunRoot` 为一个稳定的父目录（放在 Mods 和 Tray 目录之外，例如用户工作目录下的 `s4ti-runs`）。**每次独立删除任务新建一个子目录 `$RunDir`** 作为本次运行目录，让 `plan`、`recycle_journal.json`、`run_result.json` 和 `run.json` 都集中在该目录内。自动保留清理以 `$RunDir` 的父目录（`$RunRoot`）为作用域。

```powershell
$SkillDir = '<本 SKILL.md 所在目录的绝对路径>'
$RunRoot = '<运行记录父目录，例如 D:\S4TI-Runs>'
$RunDir = Join-Path $RunRoot ('run-' + (Get-Date -Format 'yyyyMMdd-HHmmssfff'))
New-Item -ItemType Directory -Path $RunDir -Force | Out-Null
$backend = Join-Path $SkillDir 'scripts\s4ti-backend.ps1'
$ps = 'powershell.exe'
```

### 1. 环境检查（会话开始或排查问题时跑一次）

```powershell
& $ps -NoProfile -ExecutionPolicy Bypass -File $backend doctor --json --out "$RunDir\doctor.json"
```

`doctor.ok=true` 且 `runtime_hash_verified=64` 才可继续。默认通过系统文档目录与 OneDrive 候选发现游戏数据目录，也可用 `--mods-root <dir> --tray-root <dir>` 显式指定（指定后后续所有命令都带上同样两个参数）。宿主缓存固定只有一份 `%TEMP%\s4ti-character-mods-host-1.25.8.1`，沙盒目录固定只有一份 `%TEMP%\s4ti-character-mods-sandbox`，不会按进程 PID 不断堆新目录；这些 `%TEMP%` 目录可由清理软件正常清理，不影响下次运行。

### 2. 计算独占 MOD 归属（默认 fast 引擎，一次到位）

```powershell
& $ps -NoProfile -ExecutionPolicy Bypass -File $backend ownership --target '<名字或数字ID>' --json --out "$RunDir\ownership.json"
# 用户明确选定的多人/同名组：ownership --target <id1> --target <id2> ... --json --out ...
```

- 默认就是 `--engine fast`（全库 `ownership` 端到端约 6 秒，替代原版约 43 秒的逐角色重复全库扫描）。只有排查对比时才显式用 `--engine legacy`，**正常流程禁止 fast、legacy 各跑一遍**。
- 正常流程直接跑 `ownership` 即可得到目标列表与分类，**不必先跑 `list-tray` 再跑 `ownership`**（除非用户要浏览全部 Tray 列表，或你只有模糊名字、预计存在同名歧义）。如果返回 `code='ambiguous_selector'` 或 `no_tray_match`，直接按下面《异常与选项确认协议》处理，**不要先自行改成组删**。
- 需要查看单个角色完整的 CC 引用明细（含 TGI key、parent/dependency/duplicate 关系）时，可选运行 `show --id <id>` 或 `show --name '<准确名字>'`；`show` 只返回单角色索引，用于核对 `packages_direct` 与 `packages_dependency_only`。

`ownership` 输出包含原全部字段及 `targets[].source`（`.trayitem` 路径）、`engine`（`fast`）、`elapsed_ms`、`warnings`（当独占 MOD 数为 0 时含 `'no_exclusive_mods'`）。

向用户展示计划前摘要：目标角色（ID 和名字）、独占可删 MOD 数、共享保护保留数（`summary.shared_with_remaining`）、纯依赖保护保留数（`summary.dependency_only_rows`）、全局警告保留数（`summary.manual_retained`）。

### 3. 用户批准 + 生成单份合并计划（Tray 本体 + 独占 MOD）

在执行任何文件移动前必须获得用户对本次范围的明确同意。生成合并计划（只读哈希计算，约 1~2 秒）：

```powershell
& $ps -NoProfile -ExecutionPolicy Bypass -File $backend plan --ownership "$RunDir\ownership.json" --out-dir "$RunDir" --json
```

- `plan` 一次写出 `$RunDir\mods_plan.json`，同时包含 `actions.mods`（仅 `exclusive_to_target_group`）和 `actions.tray`（目标角色的全部 Tray 文件：`.trayitem` 及同一 `!0x...` 标识的配套 Tray 文件），并在 `$RunDir` 写入 `run.json`（`status='planned'`）。
- `--no-tray` 仅在用户明确要求“只删 MOD 不删 Tray 本体”时使用。已完成过回收的运行目录不允许重复 `plan` 覆盖（会报 `run_dir_not_empty`）。
- 若 `warnings` 包含 `no_exclusive_mods`（没有独占 MOD、只有 Tray 本体文件）：计划仍会生成，但**必须先用 `interaction_ask` 或编号选项问用户是否只删除 Tray 本体**，用户确认后才能继续，不能默认直接跑回收器。

### 4. 执行回收（一次跑完 Tray+MOD，全量预检）

```powershell
& $ps -NoProfile -ExecutionPolicy Bypass -File "$SkillDir\scripts\recycle_files.ps1" -PlanPath "$RunDir\mods_plan.json" -JournalPath "$RunDir\recycle_journal.json"
```

回收器特性：
- **全量预检**：先把所有未完成动作统一检查一遍（根目录白名单、普通文件非重解析点、`size` 与 `SHA-256` 匹配）。任一预检失败则 **0 个文件被移动**，journal `status='precheck_failed'`，`exit 1`。
- **执行与核验**：逐文件送入 Windows 回收站（`Microsoft.VisualBasic.FileIO.FileSystem.DeleteFile(..., SendToRecycleBin)`），核验 `$I` 原始路径与 `$R` 内容 SHA-256；每个通过项立即原子写 journal（`status='recycled'`、`verified=true`）。失败即停，`status='stopped_on_failure'`，绝不永久删除兜底。
- **断点续跑**：重跑相同 `-PlanPath` 和 `-JournalPath` 时自动跳过已完成验证的文件，只处理未完成项（重试会替换旧的失败记录，不污染 journal）。
- **产物自动保留清理**：默认 `-RetentionWindow 3` —— 每次独立删除完成后，若 `$RunRoot` 下已完成的运行目录数满 3 个，自动把**最早完成的 2 个（N−1）**运行目录整体移入 Windows 回收站（例如第 3 次后留 `[3]`，第 4 次后留 `[3,4]`，第 5 次后留 `[5]`）。失败的、中断的、或没有合法 `run.json` 标记的目录**绝不自动清理**。传 `-RetentionWindow 0` 可关闭该自动清理。自动清理本身失败只记 `prune_warning`，不影响本次已完成的删除结果。
- **严禁在生产删除中传 `-SandboxRecycleBin`**；该参数只供测试脚本把指定文件夹当回收站使用。

回收器结束时在 journal 同目录写 `run_result.json`，并在 stdout 最后一行打印 `RESULT_JSON <run_result.json全路径>`。

### 5. 完成后的轻量核验（替代原版删后全库重扫）

`status='completed'` 且退出码 0 时，**不再强制重跑删后 `doctor` + `list-tray` + `show` + 全量 `ownership`**（删前删后重复全库扫描是原版 3 分钟的主要来源之一）。做轻量核验即可：

1. 读取 `run_result.json`：`ok=true`、`status='completed'`、`completed_count -eq total_count`，以及 journal 中每条记录均 `verified=true`。
2. 可选快速核对 `list-tray --json`（约 1.5 秒）确认目标 ID 已不在 Tray 列表（注意：若在删除前或测试沙盒中核对则用对应 `--tray-root`；生产删完后真实 Tray 已回收所以对应 ID 消失）。若用户在完成后仍想复查某个 MOD 的剩余使用情况，可直接查看删前 `ownership.json` 中该包已算好的 `positive_trays`/`direct_owners`（删前已基于全库计算），或对任一相关剩余角色跑 `ownership --target <id>` 核对。
3. 向用户汇报：已回收 MOD 包数和 Tray 文件数、回收总字节数、保留的共享/依赖/警告包数量、journal 路径，以及 `pruned_runs` 自动移入回收站的旧运行目录列表（若有）。

## 异常与选项确认协议（遇到意外必须遵守）

只要出现以下任一情况，就视为异常并立即执行本协议：后端 `exit 1` / `ok=false`、回收器 `exit 1` 或 `run_result.json` 的 `ok=false`、journal `status` 不是 `completed`、计划出现 `no_exclusive_mods` 需要确认，或 stdout 不是预期 JSON 等意外情况。

1. **立即停下**：禁止自行循环重试、禁止自行编辑计划跳过出错文件、禁止自行改用永久删除（如 `Remove-Item`）、禁止未经用户选择就自行回滚或改变删除范围。
2. **提炼现场信息**：读取后端错误 JSON 或回收器 `run_result.json`（同目录还有一份内容相同的 `exception_report.json`），提取 `code`、`stage`、`summary_zh`、`details`、`state`（如 `verified_completed`、`newly_recycled`、`no_mutation_performed`）、`failed_item`（`path`、`error`、`still_at_source`）、`candidates`（同名时）、`options` 和 `recommended_option`。
3. **用中文向用户说明并给出选项确认**：优先调用 `interaction_ask`（若工具可用，给出 2–4 个选项，`label` 用选项的 `label_zh`（控制在简短长度），`description` 写清后果 `risk_note_zh`），若不可用则列出编号选项。必须说明：当前进行到哪一步、已验证移入回收站多少个文件（未移动多少）、出错文件路径与原因、源文件是否还在原位；并把 `recommended_option` 对应项标为推荐。给用户展示的选项从结果的 `options` 中挑选（后端同名候选较多时展示前几个候选加 `select_group` 与 `abort_keep`），用户也可以明确指定某个候选 `id`。
4. **只有用户明确选定后才执行对应动作**（`key` 映射规则）：
   - `resume`（断点续跑）：确认占用/缺失问题按用户说法已排除后，用**完全相同的 `-PlanPath` 和 `-JournalPath`** 重新运行 `recycle_files.ps1`（沙盒测试则连同原 `-SandboxRecycleBin` 一起传）。已完成项自动跳过。适用于文件被游戏或 S4TI 占用（`file_locked_or_access_denied`）等场景。
   - `replan`（重新生成计划）：重新运行 `ownership` 并在**新的 `$RunDir`** 运行 `plan`（不要复用已完成目录）。适用于预检失败（`precheck_failed`）等文件在生成计划后发生变动的场景。
   - `rollback`（回退已回收文件）：运行 `& $ps -NoProfile -ExecutionPolicy Bypass -File "$SkillDir\scripts\restore_recycled.ps1" -JournalPath '<journal全路径>'`（可加 `-WhatIf` 先给用户预览会还原哪些文件，再询问确认执行）。该脚本把已验证回收的文件从回收站（或沙盒回收文件夹）移回原路径并核对 SHA-256，**绝不覆盖原路径已存在的文件**（有冲突则跳过并记入冲突列表，报告写在 `<JournalPath>.restore.json`），结果 stdout 输出 JSON（`ok`、`restored_count`、`conflict_count`、`conflicts`）。若出现冲突，把冲突清单告诉用户并再次让用户选择处理方式。回滚完成后按用户意愿继续（例如用户还想删则走 `replan`）。
   - `select_candidate`：用用户选定的 `id`（优先取对应 option 上的 `id` 字段）作为 `--target <id>` 重新运行 `ownership`（全新 `$RunDir`）。
   - `select_group`：仅当用户明确选了按组处理，用全部候选的 `--target <id1> --target <id2> ...` 显式重跑 `ownership`（全新 `$RunDir`），并向用户再次确认组独占包数量后才执行回收。
   - `select_other_target`：请用户提供准确名字或数字 ID，再重新运行 `ownership` / `show`。
   - `abort_keep`（保持现状）：不再执行任何文件操作，如实告知用户当前已有多少文件在回收站/沙盒、哪些还在原位（如果已有部分文件被回收，提醒用户之后随时可以选择 `rollback` 还原）。

## 脚本与文件清单

| 路径 | 作用 |
|---|---|
| `scripts/s4ti-backend.ps1` | `doctor` / `list-tray` / `show` / `ownership`（`--engine fast|legacy`）/ `plan`（合并 Tray+MOD，`--no-tray` 可选）五个命令；`--out` 落盘 UTF-8 无 BOM JSON，`--json` 输出 JSON。 |
| `scripts/fast-usage.ps1` | fast 归属引擎内部实现（被 `ownership` 自动加载，不单独调用）。 |
| `scripts/recycle_files.ps1` | 全量预检 + Windows 回收站核验回收 + journal 断点续跑 + `run_result.json` 异常摘要 + `run.json` 更新与 N=3 保留清理调用。 |
| `scripts/restore_recycled.ps1` | 从回收站或沙盒文件夹按 journal 还原已验证文件（`-WhatIf` 预览、SHA-256 核验、防覆盖、幂等报告）。 |
| `scripts/prune_runs.ps1` | 独立的运行目录保留清理工具（`-RunRoot`、`-Window`，只清理有 `run.json` 标记且 journal 全部完成的运行目录）。 |
| `scripts/make_tray_plan.py` | 旧版纯 Python 显式文件名计划工具（仅特殊手工场景备用；正常流程一律用后端 `plan` 合并计划）。 |
| `tests/run-tests.ps1` | 只读回归测试（不移动任何真实文件；可选 `-CompareLegacy` 跑原版对照一致性）。 |
