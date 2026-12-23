## s4ti-cc-cleaner v1.1.0（解压即用完整包）

下载下方附件 **`s4ti-cc-cleaner-1.1.0.zip`**（约 9.49 MB），解压后顶层目录即为 `s4ti-cc-cleaner/`，已内置全部 S4TI 后端运行库（64 个文件）和 `manifest.json`，**无需额外配置运行库，放到任意支持 `SKILL.md` 规范的 Windows Agent 技能目录即可使用**（也可直接在本地通过 `scripts/s4ti-backend.ps1` 调用）。

### 核心能力
- **极速归属索引**：默认 `--engine fast`，全流程（归属 → 计划 → 预检 → 回收站）实测从约 43 秒降至约 6 秒；保留 `legacy` 对照。
- **只删独占 MOD**：基于 S4TI `ResourceUsage.Owners` 判定直接归属，共享 MOD、纯依赖与 `DoNotDelete`/`globaltuning` 调谐包一律保留；同名/多实例歧义只列候选不自动合并。
- **合并计划 + 全量预检**：单份 `mods_plan.json` 同时包含角色 Tray 伴随文件与独占 MOD；执行前全量核对大小与 SHA-256，任一不符零移动。
- **只进回收站，可还原**：文件进入 Windows 回收站并逐项核验，支持断点续跑（`resume`）、失败回滚（`rollback`）与按日志哈希校验还原（`restore_recycled.ps1`）。
- **N=3 运行目录保留清理**：自动清理已完成的旧运行目录，失败/未验证目录绝不触碰。

### 安装与自检
1. 解压到任意 Agent 用户技能目录（例如 `~/.agents/skills/s4ti-cc-cleaner/`，目录名保持为 `s4ti-cc-cleaner`）。
2. 自检命令：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<技能目录>\scripts\s4ti-backend.ps1" doctor
```

返回 `"ok": true` 且 `"runtime_hash_verified": 64` 即正常。

### 完整性校验
- 文件大小：`9,946,751` 字节（约 9.49 MB）
- SHA-256：`3ad290a7362e7006672c34adb936f88881814ccd23350bf9de256604d14da872`
- 本包在发布前已于本机及 GitHub Actions `windows-latest` 云端分别解压实测 `doctor` 64/64 运行时哈希全部通过。

### 第三方组件说明
`backend/runtime/S4TI_250831` 为 S4TI（S4TrayImporter）后端运行程序集，仅调用其只读接口；版权归原作者所有，请遵守其许可条款。本工具永不执行永久删除，只将文件送入 Windows 回收站。
