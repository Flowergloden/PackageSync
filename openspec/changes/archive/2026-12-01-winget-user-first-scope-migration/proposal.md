# Proposal

## Why

B 端 packages 任务默认以 SYSTEM 身份运行且普通 winget 包优先使用 machine scope；已有实测表明 SYSTEM 下 winget 可能挂起，而 user scope 又可能落入错误的 profile。需要统一改为管理员 User 上下文中的 user-first 策略，并在明确 scope 错误时安全提升，同时让已安装包能够经用户确认迁移到目标 scope。

## What Changes

- 将 `PakageSync-Apply-Packages` 的默认主体改为执行注册的管理员 User（S4U、RunLevel Highest），保留显式 SYSTEM 注册选项，不自动切换 SYSTEM。
- A 端普通包下载与 B 端普通包安装统一先使用 `user` scope；仅命中明确的 scope 错误白名单时，以 `machine` scope 重试一次。Python/Node runtime bootstrap 继续使用 machine scope。
- machine 安装或卸载需要提升时，已有管理员令牌的进程直接执行；交互式非提升进程使用 Windows `sudo --inline`；非交互非提升进程不得发起可能等待 UAC 的调用。
- 在包级 state-match、同代 NO-OP 和内容等价跳过之前检测实际已装 scope。普通 `winget list` 隐式打开配置源失败时，改读 winget 精确 ARP 身份或 MSIX/AppX family 安装记录；本地身份不完整仍按 unknown 处理。目标 scope 与已装 scope 不一致时，交互式 apply 逐包询问是否卸载旧 scope 并安装新 scope，默认拒绝；无人值守任务跳过迁移并等待手动确认。
- 已确认迁移必须按旧 scope 精确卸载，卸载成功后再安装并验证新 scope；双 scope、多实例或检测结果未知时不得自动卸载。拒绝、延迟或失败的迁移不得推进 winget `lastApplied`。
- 报告与日志记录实际已装 scope、目标 scope、每次安装/卸载尝试及迁移结果。配置备份、配置迁移和数据保留不在本变更范围内。
- **BREAKING**：以 user→machine 策略取代现有 portable machine→user 降级；`winget.scope` 不再选择普通包或 runtime 的首选 scope，旧配置中的该键仍可解析，避免已有 B 本地配置失效。

## Capabilities

### New Capabilities

- `package-apply-principal`: 定义 B 端 packages 计划任务的默认 User 主体、高权限语义、显式 SYSTEM 覆盖及无人值守交互边界。

### Modified Capabilities

- `winget-install-scope`: 将普通包导出和安装改为 user-first，定义白名单 machine 重试、sudo 提升、runtime 例外、已装 scope 检测及经确认的迁移行为。

## Impact

- 代码：`src/Register-SyncTasks.ps1`、`src/Invoke-OfflineApply.ps1`、`src/lib/WingetExport.ps1`、`src/lib/WingetApply.ps1`、`src/lib/Winget.Common.ps1`、`src/lib/Bootstrap.ps1`、`src/lib/ApplyOrchestrator.ps1`、`src/lib/Config.ps1` 与状态报告结构。
- 配置与文档：随附 A/B 配置移除失效的 scope 首选键；README 更新任务注册、提升、迁移、无人值守和已知限制说明。
- 测试：winget 导出/apply、bootstrap、配置、apply 编排、任务注册与相关 E2E；使用 fake winget/sudo 验证参数、退出码、提示和状态推进，真实包迁移不在单元测试中执行。
- 兼容性：保留旧配置解析和显式 SYSTEM 运维出口；普通包安装方向及 scope 报告语义发生行为变化，不引入新的第三方依赖。
