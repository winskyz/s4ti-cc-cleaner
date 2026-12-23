# s4ti-cc-cleaner

豆包（Doubao Work）技能 `s4ti-cc-cleaner` **v1.1.0** 的核心源码工程。用于 Windows 版《模拟人生 4》（The Sims 4）按 Tray 角色清理其独占 `.package` MOD 与 Tray 文件：**只删目标独占 MOD，保留共享 MOD 与依赖；全程进入 Windows 回收站（可还原），绝不永久删除。**

原版为 `s4ti-character-mods`。本版本重构了执行流程与后端调用方式，并通过了真实环境（含真实角色端到端删除与还原）验证。

## 核心特性

- **快速索引引擎**：默认 `--engine fast`，单次扫描建立 `CC索引 / 包索引 / 角色引用` 反向索引并批量分组；实测全流程（归属 → 计划 → 预检 → 回收站）从原版约 **43 秒**降至 **约 6 秒**；`legacy` 引擎保留作回退与对拍。
- **合并计划与双根支持**：`plan` 直接合并 Tray 伴随文件与独占 MOD 为同一份 `mods_plan.json`；支持显式指定 `--mods-root` / `--tray-root`（含沙盒测试）。
- **严格安全边界**：只处理已打开且归属明确的目标；同名/多实例歧义返回 `ambiguous_selector` 与结构化 `options`；共享 MOD 与依赖一律保留；禁止硬链接、永久删除与路径越界。
- **全量预检 + 断点续传 + 自动回滚**：回收前全量核对大小与 SHA-256，任一不符零移动；逐项写 `recycle_journal.json`，失败立即停止，可 `resume` 续跑或 `rollback` 回滚已删项。
- **可验证还原**：`restore_recycled.ps1` 按日志从回收站还原并逐个校验 SHA-256，冲突时不覆盖原文件；支持 `-WhatIf` 预演。
- **运行目录 N=3 保留策略**：`prune_runs.ps1` 只清理已完成且已验证的旧运行目录（默认窗口 N=3），失败/预检失败/日志不全的目录一律跳过。
- **中文路径与编码安全**：PowerShell 脚本带 UTF-8 BOM，跨进程调用使用 UTF-8 输出与纯 .NET SHA-256。

## 仓库结构

```text
s4ti-cc-cleaner/
├── SKILL.md                        # 豆包技能主说明（v1.1.0）
├── docs/
│   └── output-schema.md            # JSON 输出字段规范
├── scripts/
│   ├── s4ti-backend.ps1            # 后端统一入口（doctor/list-tray/show/ownership/plan）
│   ├── recycle_files.ps1           # 全量预检 + 回收站回收 + 日志
│   ├── restore_recycled.ps1        # 从回收站还原 + 哈希核验
│   ├── prune_runs.ps1              # N=3 运行目录保留清理
│   ├── make_tray_plan.py           # 兼容用 Tray 计划辅助脚本
│   └── fast-usage.ps1              # 快速引擎用法示例
├── tests/
│   ├── run-tests.ps1               # 单元测试与后端回归
│   └── test_ownership_rules.py     # 归属规则测试
├── tools/
│   └── update-manifest.ps1         # 补齐本地 backend/ 后重新生成 manifest.json
└── verify-s4ti-character-mods/     # 可选：端到端验证技能与测试台
    ├── SKILL.md
    ├── features/                   # 各特性的验证规范（Given/When/Then）
    └── scripts/verify.ps1          # 自动化验证脚本（5 大场景）
```

## 为什么仓库里没有 `backend/` 和 `manifest.json`？

- `backend/`（约 39 MB）包含 S4TI（S4TrayImporter）第三方专有运行库 DLL（`backend/runtime/S4TI_250831`）及反编译参考源码，属于第三方专有二进制/派生资料，且体积较大，因此不入库（已在 `.gitignore` 中忽略）。请从完整技能包中获取，或自行放入本地对应目录。
- `doctor` 健康检查直接校验 `backend/runtime.sha256` 中列出的 **64 个运行时文件哈希**，技能运行本身**不依赖**根目录 `manifest.json`。
- 若在本地补齐了 `backend/` 并希望重新生成完整的 `manifest.json`，可运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\update-manifest.ps1 -SkillDir .
```

## 安装到豆包用户技能目录

1. 从完整技能包获取 `backend/` 目录并放入本仓库根目录（保留 `backend/runtime/S4TI_250831` 与 `backend/runtime.sha256`）。
2. 将整个文件夹复制为豆包用户技能目录下的 `s4ti-cc-cleaner`：

```text
<用户目录>\AppData\Local\DoubaoWork\User Data\Default\.doubaowork\agent_mode\workspace\.user_skills\s4ti-cc-cleaner
```

例如本仓库作者机器上的路径为：

```text
C:\Users\Administrator\AppData\Local\DoubaoWork\User Data\Default\.doubaowork\agent_mode\workspace\.user_skills\s4ti-cc-cleaner
```

3. 验证安装（在 PowerShell 中运行）：

```powershell
powershell -ExecutionPolicy Bypass -File "<安装目录>\scripts\s4ti-backend.ps1" doctor
```

`doctor` 返回 `"ok": true`、64/64 运行时哈希匹配即表示可正常使用。重启或新开会话后，豆包会自动加载该技能。

## 运行端到端验证（可选）

`verify-s4ti-character-mods/` 是独立的验证技能与测试脚本。运行 `verify.ps1` 时请用 `-SkillDir` 显式指定被测技能目录（脚本内默认路径是作者的开发目录）：

```powershell
powershell -ExecutionPolicy Bypass -File .\verify-s4ti-character-mods\scripts\verify.ps1 `
  -SkillDir "<s4ti-cc-cleaner 安装目录>" `
  -EvidenceDir ".\evidence" `
  -WorkRoot ".\test-work" `
  -Scenario all
```

默认测试只写入沙盒目录（`-SandboxRecycleBin`），不会触碰真实游戏库或真实回收站；只有显式加 `-LiveRecycleBinSmoke` 才会用单个假文件做一次真实回收站冒烟测试（测完立即还原）。

## 安全声明

本工具只把文件移入 Windows 回收站或指定的沙盒回收目录，不做永久删除；但清理 MOD 仍可能影响游戏存档外观。操作前建议先备份 Tray 与 Mods 目录。使用第三方 `S4TI` 运行库请遵守其原始许可条款。
