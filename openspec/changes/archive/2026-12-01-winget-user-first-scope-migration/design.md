# Design

## Context

当前 A/B 普通包和 runtime 都从 `config.winget.scope` 取得首选 scope，普通包已有 portable machine→user 反应式降级。B 的增量跳过只验证 state、版本/SHA256 和包是否仍存在，同代 NO-OP 也只看缺失包；它们都不知道实际安装 scope。A 的钉版复用同样没有 scope provenance，可能把旧 machine 载荷继续复用到新策略中。

本机只读验证已确认 Windows sudo 1.0.1 支持内联模式、保留工作目录并传回子进程退出码；提升前后均为同一管理员 User，而非 SYSTEM。winget v1.29.380 的 `list` 与 `uninstall` 均支持 `--scope user|machine`，且同一 ID 在一个 scope 中可能出现多条记录。

实现继续支持 Windows PowerShell 5.1，不引入第三方依赖。需求以两份 delta spec 为准。

## Goals / Non-Goals

**Goals:**

- 用单一 scope 决策路径贯穿普通包下载、安装、提升、迁移和报告。
- 让所有增量跳过都能发现 scope 漂移，同时不破坏 pip/npm、runtime 与仓库信任链。
- 健康包卸载必须经交互确认；无人值守与歧义状态始终保持非破坏方向。
- 让旧配置、旧导出代和旧 state 能安全进入新策略。

**Non-Goals:**

- 不为同一包同时导出 user/machine 两套载荷。
- 不自动处理双 scope、多实例或查询未知的安装状态。
- 不备份、保留或迁移应用配置与用户数据。
- 不改变 Python/Node runtime 的机器级安装和 PATH 契约。
- 不自动切换 SYSTEM，不优化 scope-only 漂移造成的工作副本重复物化。

## Decisions

### 1. 固定策略替代 `winget.scope` 首选键

普通包导出与 apply 的初始 scope 固定为 user；runtime bootstrap 固定为 machine。`Config.ps1` 不再要求或验证 `winget.scope`，随附配置删除该键，旧配置中的额外键自然被容忍但不被读取。

这样可以避免 B 的本地旧配置不被自刷新覆盖而永久停留在 machine-first。备选方案是把默认值改成 user 并继续允许 machine 覆盖，但无法保证“统一”策略在既有部署生效，因此不采用。

### 2. 共享 scope 分类与提升执行器

在 `Winget.Common.ps1` 中提供两组纯逻辑和一组执行边界：

- `Test-OSyncWingetNeedsMachineScopeRetry`：所有包识别无适用安装器与 `0x80070005`；portable 额外识别 052/054/057。调用方另行执行 portable 和 user-only/MSIX/AppX 门控。
- 已装 scope 分类器：合并两次精确 `winget list` 的退出码、超时和精确 ID 行数，输出 `user/machine/not-installed/both/multiple/unknown`。普通 `list` 即使不传 `--source` 也会先打开配置源；查询不可靠时改读 winget 自己写入的精确 `WinGetPackageIdentifier` ARP 元数据（HKCU=user、HKLM=machine），MSIX/AppX 则按清单 `PackageFamilyName` 查询当前用户 AppX。两条路径都不可靠或本地身份元数据不完整即不得做破坏性判断。
- 提升执行器：接收完整 winget 参数和是否需要 machine 提升。已有管理员令牌时沿用 `Invoke-OSyncWingetInstall`；否则仅交互路径允许 `sudo --inline <绝对winget路径> ...`，并复用现有 stdout/stderr 捕获、超时和退出码结构。

A 端 `winget download --scope machine` 不需要管理员令牌，直接走下载重试器。B 端 runtime 也继续走 bootstrap 原有机器级路径，不在普通包提升执行器中追加 sudo 行为。

备选方案是每个调用点自行拼接 sudo，但会造成参数转义、UAC 门控和报告字段漂移，因此不采用。

### 3. A 端反转向下兼容复用，并记录 scope provenance

普通包下载先 user；仅无适用安装器时清空首次部分目录并以 machine 重试，保留现有瞬时下载重试策略。`ok` 与 `reused` 报告增加实际 `Scope` 和 `ScopeAttempts`。

钉版复用增加 scope provenance 门禁：候选先前代必须能通过本轮新增的本地导出报告证明该包的 `ScopeAttempts` 始于 user，且报告 scope 与候选载荷一致。旧报告没有这些字段，共享 repo 也不发布类别报告，因此这些候选回退为真实下载一次；新本地成功代随后恢复复用。runtime 复用不受此门禁影响。

备选方案是给每个包新增 sidecar 元数据或永远关闭普通包复用。前者扩大仓库 schema，后者破坏既有传输优化；本地报告门禁只需一次性保守重下载，故采用。

### 4. 每轮缓存的实时 scope 检测是所有跳过的前置条件

新增结构化 winget drift 查询，按当前清单逐包执行 user/machine 精确 list，并在单轮内缓存结果。实时查询是权威；state 里新增的 `scope` 只用于诊断，不能替代 list。

将现有“记录包是否缺失”的编排检查扩展为统一 drift 结果：缺失、scope 不一致、双 scope、多实例和未知都会使对应 NO-OP/content-equivalent/state-match 跳过失效。缺失与明确 scope 漂移复用现有“强制本轮 apply”的路径；歧义与未知进入 attention/deferred，不自动安装或卸载。

安装、卸载后的验证必须绕过本轮缓存重新查询。WhatIf 复用同一只读检测并输出迁移计划，但不进入提示或执行器。

### 5. 目标 scope 可在首次失败后由 user 改为 machine

每包初始目标为 user。若已装 scope 与之不一致，先进入迁移决策，不先运行可能跨 scope 的 installer。若未安装或无需迁移，则执行 user 首次安装；命中白名单后把目标改为 machine。

如果首次 user 失败时还存在健康的旧版本 user 包，则 machine 重试也属于健康包迁移，必须先确认，不得被 best-effort cleanup 吞掉。无健康包且仅 portable 部分失败时，才保留一次 best-effort 清理；无适用安装器不执行清理。

该状态机避免把“提升重试”变成绕过用户确认的卸载通道。

### 6. 迁移事务采用卸载门禁与安装后验证

交互确认逐包进行，空输入和除明确肯定外的输入均视为拒绝。提示包含 ID、旧/新 scope 和“不备份或迁移配置”的警告。

确认后仅对单实例旧 scope 精确卸载。传统 ARP 包先读取该 scope 的精确产品码，执行 `winget uninstall --product-code <code> --scope <old> --disable-interactivity`，避免离线 B 的 `--id` 软件源解析；无产品码时保留 `winget uninstall --id <Id> --exact --scope <old> --disable-interactivity`。machine 卸载复用提升执行器。退出码成功后再次 list；旧 scope 仍存在或结果未知即停止，不安装新 scope。

卸载验证通过后安装目标 scope，再重新查询目标与旧 scope。只有退出码成功、目标存在且旧 scope 不再存在时才写 state。安装失败会明确记录“旧包已卸载、新包安装失败”；下一轮按未安装处理，不自动反向迁移。

不采用“先装新 scope 再卸旧 scope”，因为这会形成双 scope 并存并增加安装器冲突；配置丢失风险已在提示中显式接受。

### 7. Deferred 是一等类别结果，不伪装成功或硬失败

`Invoke-OSyncWingetApply` 对拒绝、非交互延迟、双 scope、多实例和未知返回含 `status='deferred'` 的完整报告；真实安装/卸载错误仍进入现有 failed 聚合。

`Invoke-OSyncApplyOneCategory` 和编排器识别 deferred：保留详细类别报告、继续其他类别、winget `lastApplied` 不变，整轮不得显示完全成功。入口将未完成同步映射为非零结果，但 deferred 使用 Warning/attention 文案，与真正安装错误区分。

成功包仍写包级 state；下一轮只因 winget 类别未盖章而重检，已符合目标 scope 的包会被实时检测和 state-match 跳过，被拒绝的包会再次等待手动确认。

### 8. 计划任务显式传递非交互，手动 apply 默认可提示

`Invoke-OfflineApply.ps1` 增加 `-NonInteractive` 并传入编排和 winget apply。`Register-SyncTasks.ps1` 的 packages action 显式附加该开关，同时把两处 `PackagesTaskPrincipal` 默认值改为 User；SYSTEM 分支保持原样。

手动 apply 在未传开关且 Windows 会话可交互时才允许 Read-Host/sudo。计划任务不依赖 `[Environment]::UserInteractive` 猜测，避免 S4U 会话错误等待输入。dotfiles 任务和交互式清单生成逻辑不变。

### 9. 报告扩展而非复用旧 Fallback 名称

普通包成功/失败条目使用 `Scope`、`ScopeEscalated`、`ScopeAttempts`；迁移条目使用 `InstalledScope`、`TargetScope`、`ScopeMigration`、`UninstallAttempt`。包级 state 增加可选 `scope`，旧记录缺字段可继续解析。

旧 `ScopeFallback` 不再生成；日志文本从 fallback/downgrade 改为 escalation/migration。JSONL 与 apply 报告保留每次尝试，聚合 throw 前也先写完整失败日志。

## Risks / Trade-offs

- **[旧 winget 不支持 scope list 或配置源打开失败]** → 仅改读 winget 自己写入的精确 ARP 身份或 MSIX family 记录，不凭 DisplayName 猜测；本地身份也不完整时归为 unknown/deferred并禁止自动卸载。
- **[本地化输出或重复 ID 解析错误]** → 退出码与精确 ID 行共同判定，多行即 multiple；不用“找不到”本地化文本作为唯一依据。
- **[sudo 被取消或 UAC 不可见]** → 仅交互路径调用，取消按失败返回；非交互未提升直接报可操作错误。
- **[卸载后新装失败导致包暂时缺失]** → 明确报告中间态、不写成功 state，下轮按未安装重试目标 scope；不做配置或数据回滚。
- **[每包两次 list 增加耗时]** → 单轮缓存、30 秒查询超时和精确 ID 查询；装后仅对变更包刷新，不做全量并行改动。
- **[旧增量载荷 scope 不明]** → 无新报告 provenance 即重下载一次，牺牲首轮网络量换取方向正确性。
- **[User/Highest 的 sudo 路径通常不会执行]** → 单测覆盖直接路径，fake sudo 覆盖内联路径，另做一次真实只读/假 winget 集成验证。
- **[计划任务仍需重注册才改变主体]** → 部署步骤显式重注册；自刷新只更新脚本，不静默改任务权限。

## Migration Plan

1. 发布新工具并在 A 端执行一次不跳过普通包 scope provenance 检查的导出；无法证明 user-first 的旧载荷会重新下载，runtime 保持 machine。
2. 在 B 端自刷新取得新脚本后，重新运行 `Register-SyncTasks.ps1 -Role B`，使 packages 任务成为管理员 User/S4U/Highest 并带非交互参数。
3. 先运行一次 `-WhatIf` 查看 scope 漂移，再在目标管理员用户的交互式会话运行 apply，逐包确认迁移；无人值守轮次只记录 deferred。
4. 回滚脚本时同时按需显式重注册旧主体；已完成的包 scope 迁移不自动逆转，需人工评估后处理。旧配置即使仍含 `winget.scope` 也无需先修复才能启动新工具。
