# s4ti-cc-cleaner

面向 Windows AI Agent 的《模拟人生 4》（The Sims 4）Tray 角色与独占 MOD/CC 清理技能（Agent Skill，遵循 `SKILL.md` 技能规范）。只删目标角色**独占**的 `.package` MOD 及其 Tray 伴随文件，**保留共享 MOD 与依赖；全程进入 Windows 回收站（可还原），绝不永久删除**。

原版为 `s4ti-character-mods`。`s4ti-cc-cleaner` v1.1.0 重构成了快速索引引擎与合并计划流程，并通过真实环境（含真实角色端到端删除与还原）验证。技能本身不绑定任何特定 Agent 宿主。

## 核心特性

- **快速索引引擎**：默认 `--engine fast`，单次扫描建立 CC 索引 / 包索引 / 角色引用反向索引并批量分组；实测全流程（归属 → 计划 → 预检 → 回收站）从原版约 **43 秒**降至 **约 6 秒**；`legacy` 引擎保留作回退与对拍。
- **合并计划**：`plan` 直接合并 Tray 伴随文件与独占 MOD 为同一份 `mods_plan.json`；支持 `--mods-root` / `--tray-root` 显式指定（便于沙盒测试）。
- **严格安全边界**：只处理已打开且归属明确的目标；同名/多实例歧义返回 `ambiguous_selector` 与结构化 `options`，绝不自动合并；共享 MOD 与纯依赖一律保留；禁止硬链接与永久删除。
- **全量预检 + 断点续传 + 自动回滚**：回收前全量核对大小与 SHA-256，任一不符零移动；逐项写 `recycle_journal.json`，失败立即停止，可 `resume` 续跑或 `rollback` 回滚已删项。
- **可验证还原**：`restore_recycled.ps1` 按日志从回收站还原并逐个校验 SHA-256，冲突时不覆盖原文件；支持 `-WhatIf` 预演。
- **运行目录 N=3 保留策略**：`prune_runs.ps1` 只清理已完成且已验证的旧运行目录（默认窗口 N=3），失败/预检失败/日志不全的目录一律跳过。

## 运行环境

- Windows（依赖 Windows PowerShell 5.1 / .NET CLR4 与 Windows 回收站）。
- 自带 S4TI 后端运行库：`backend/runtime/S4TI_250831`（64 个文件）与 `backend/runtime.sha256` 哈希清单。
- `doctor` 直接校验 `backend/runtime.sha256` 中的 64 项运行时哈希，运行不依赖根目录 `manifest.json`（Release 完整包中已包含 `manifest.json`，也可用 `tools/update-manifest.ps1` 重新生成）。

## 仓库与 Release 的区别

- **Git 源码仓库**：包含全部源码、脚本和测试。S4TI 第三方运行库 DLL（`backend/`）因属第三方专有组件不入库。
- **Release 附件 `s4ti-cc-cleaner-1.1.0.zip`**：**解压即用的完整包**，已包含 `backend/`（64 个运行库文件）、`manifest.json`、全部脚本与文档，无需再手动配置运行库。

## 安装到 Agent（通用）

解压 Release zip（或复制技能文件夹），使目录名为 `s4ti-cc-cleaner`，放到你所使用的 Agent 宿主的技能目录下即可。常见位置示例：

| Agent 宿主 | 用户技能目录示例 |
| --- | --- |
| 通用 Agent Skills 目录 | `~/.agents/skills/s4ti-cc-cleaner/` |
| Claude Code | `~/.claude/skills/s4ti-cc-cleaner/` |
| Cursor | `~/.cursor/skills/s4ti-cc-cleaner/` |
| 其他支持 `SKILL.md` 的宿主 | 复制到该宿主的技能扫描目录下的 `s4ti-cc-cleaner/` |

本机已运行的 Agent 会话也能直接通过脚本路径调用，无需安装：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<技能目录>\scripts\s4ti-backend.ps1" doctor
```

返回 `ok=true` 且 `runtime_hash_verified=64` 即表示后端可用。主要命令：

```powershell
# 列出 Tray 角色
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\s4ti-backend.ps1 list-tray --json
# 计算指定角色（名字或数字 ID）的独占归属
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\s4ti-backend.ps1 ownership --target <名字或ID> --engine fast --json
# 生成合并清理计划（不执行移动）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\s4ti-backend.ps1 plan --ownership <ownership.json> --out-dir <run-dir> --json
```

具体安全语义与执行协议见 `SKILL.md`。

## 仓库结构

```text
s4ti-cc-cleaner/
├── SKILL.md                        # 技能入口与安全语义规范
├── README.md                       # 项目与使用说明
├── manifest.json                   # 文件清单（Release 包含；源码库用 tools 生成）
├── backend/                        # S4TI 运行库（Release 包内含；git 源码库不含）
├── docs/output-schema.md           # JSON 输出字段规范
├── scripts/                        # 后端、回收、还原、清理等 PowerShell/Python 脚本
├── tests/                          # 单元测试与后端回归
├── tools/update-manifest.ps1       # 重新生成 manifest.json
└── verify-s4ti-character-mods/     # 可选：端到端验证规范与测试台（git 源码库内）
```

## 运行端到端验证（可选）

`verify-s4ti-character-mods/` 是配套的验证技能与测试台（位于 git 源码库中）。用 `-SkillDir` 指定被测技能目录：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\verify-s4ti-character-mods\scripts\verify.ps1 `
  -SkillDir "<s4ti-cc-cleaner 目录>" `
  -EvidenceDir ".\evidence" `
  -WorkRoot ".\test-work" `
  -Scenario all
```

默认测试只写入沙盒目录，不触碰真实游戏库或真实回收站；只有显式加 `-LiveRecycleBinSmoke` 才会用单个假文件做一次真实回收站冒烟测试（测完立即还原）。

## 第三方组件与安全声明

- `backend/` 内含 S4TI（S4TrayImporter）后端运行程序集，仅调用其只读接口，版权归原作者所有；请遵守其许可条款。
- 本工具只把文件移入 Windows 回收站（或指定沙盒回收目录），不做永久删除；清理 MOD 仍可能影响游戏外观，操作前建议备份 Tray 与 Mods。
