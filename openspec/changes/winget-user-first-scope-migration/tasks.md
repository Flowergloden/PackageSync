# Tasks

## 1. 固定配置与 runtime scope

- [x] 1.1 在 `Config.ps1` 移除 `winget.scope` 的必填与枚举约束，并从随附 A/B 配置删除该键；在 `Config.Tests.ps1` 覆盖新配置无此键及旧配置保留此键均可解析，运行 `Invoke-Pester tests\Config.Tests.ps1 -PassThru` 通过。
- [x] 1.2 将 `Bootstrap.ps1` 的 runtime winget 安装固定为 machine scope并更新相关注释，在 `Bootstrap.Tests.ps1` 断言首次调用即为 machine 且机器 PATH 校验不变，运行 `Invoke-Pester tests\Bootstrap.Tests.ps1 -PassThru` 通过。
- [x] 1.3 更新 README 的 runtime machine 例外与旧配置兼容说明，运行 `Invoke-Pester tests\Readme.Tests.ps1 -PassThru` 通过。

## 2. 共享 scope 识别与提升执行器

- [x] 2.1 在 `Winget.Common.ps1` 新增 user→machine 白名单识别与 user-only/MSIX/AppX 门控，替换旧 machine→user 识别测试；验证无适用安装器、访问拒绝、portable 052/054/057 及非重试错误分支，运行相关 `WingetApply.Tests.ps1` 纯函数用例通过。
- [x] 2.2 实现基于两次精确 `winget list --scope` 的已装 scope 查询和分类，覆盖 user/machine/not-installed/both/multiple/unknown、超时、非零退出和同 ID 多行；用模拟输出验证不依赖本地化“未找到”文本，运行 `Invoke-Pester tests\WingetApply.Tests.ps1 -PassThru` 通过。
- [x] 2.3 实现统一提升执行器：已提升直接调用、交互未提升使用绝对 winget 路径的 `sudo --inline`、非交互未提升拒绝 sudo；用 fake sudo 验证参数转义、工作目录、stdout/stderr、退出码和 UAC 取消传播，运行相关单元测试通过。

## 3. A 端 user-first 导出与安全复用

- [x] 3.1 将 `WingetExport.ps1` 普通包下载改为 user 首次、仅无适用安装器时 machine 重试，报告 `Scope/ScopeAttempts`；更新 fake winget 测试断言两种方向及首次成功不重试，运行 `Invoke-Pester tests\WingetExport.Tests.ps1 -PassThru` 通过。
- [x] 3.2 为钉版复用增加本地先前报告 scope provenance 门禁：旧报告和无本地报告的共享候选回退下载，新 user-first 报告允许复用，runtime 复用不受影响；在 `WingetExport.Tests.ps1`/`RuntimeExport.Tests.ps1` 覆盖并运行通过。
- [x] 3.3 更新 README 的 A 端 user-first、首轮保守重下载和导出报告说明，运行 `Invoke-Pester tests\Readme.Tests.ps1 -PassThru` 通过。

## 4. B 端安装状态机与交互迁移

- [x] 4.1 将 `WingetApply.ps1` 普通包首次安装固定为 user，并接入白名单 machine 重试、提升执行器和 `ScopeEscalated/ScopeAttempts` 报告；替换旧 portable machine→user 测试，验证 user-only/MSIX/AppX 禁止提升、无适用安装器不清理，运行 `Invoke-Pester tests\WingetApply.Tests.ps1 -PassThru` 通过。
- [x] 4.2 在 state-match 前接入实时 scope 检测与目标 scope 决策，实现逐包确认提示、默认拒绝和配置丢失警告；测试 machine→user 与 user→machine、空输入拒绝及健康包不得走残破清理，运行相关测试通过。
- [x] 4.3 实现确认后的精确 scope 卸载、卸载后复查、目标安装及双侧复查；测试卸载失败不安装、新装失败不写成功 state、成功后写实际 scope，以及 both/multiple/unknown 不执行任何卸载，运行相关测试通过。
- [x] 4.4 为 winget apply 增加 NonInteractive/deferred 行为与完整迁移报告字段，验证计划任务语义下不提示、不卸载并继续其他包，运行 `Invoke-Pester tests\WingetApply.Tests.ps1 -PassThru` 通过。
- [x] 4.5 在 `State.ps1` 的包记录中增加可选实际 scope 且保持旧记录兼容，在 `State.Tests.ps1` 覆盖读写与缺字段记录并运行通过。
- [x] 4.6 更新 README 的交互确认、默认拒绝、配置不保留、迁移失败中间态和报告字段说明，运行 `Invoke-Pester tests\Readme.Tests.ps1 -PassThru` 通过。

## 5. 增量漂移与 deferred 编排

- [x] 5.1 将现有缺失包检查扩展为结构化 winget drift，使 state-match、同代 NO-OP 和内容等价跳过均响应缺失、scope 不一致及异常查询；在 `ApplyOrchestrator.Tests.ps1` 覆盖同代 scope 漂移不得 NO-OP，运行相关测试通过。
- [x] 5.2 让 `Invoke-OSyncApplyOneCategory` 和编排器识别 deferred：winget `lastApplied` 不变、其他类别继续、整轮不得完全成功且入口返回非零；测试 declined/deferred/ambiguous 与硬失败的区分，运行 `Invoke-Pester tests\ApplyOrchestrator.Tests.ps1 -PassThru` 通过。
- [x] 5.3 让 WhatIf 输出已装/目标 scope 和预计迁移但不提示或执行写操作，在 `ApplyOrchestrator.Tests.ps1` 验证无 uninstall/install/sudo 调用并运行通过。
- [x] 5.4 更新 README 的无人值守 deferred、手动重试和 `lastApplied` 不推进说明，运行 `Invoke-Pester tests\Readme.Tests.ps1 -PassThru` 通过。

## 6. 计划任务主体与入口交互边界

- [x] 6.1 在 `Invoke-OfflineApply.ps1` 增加并贯通 `-NonInteractive`，验证手动默认与显式非交互的参数传递，运行相关 apply 入口/编排测试通过。
- [x] 6.2 将 `Register-SyncTasks.ps1` 两处 packages 主体默认值改为 User，并在 packages action 附加 `-NonInteractive`；新增任务注册单元测试，mock 计划任务 cmdlets 验证默认 User/S4U/Highest、显式 SYSTEM/ServiceAccount/Highest、类别和参数，运行新测试通过。
- [x] 6.3 更新 `tests\e2e\Invoke-E2EWinget.ps1` 中原 SYSTEM 默认/User 降级假设，覆盖新默认 User 与显式 SYSTEM 注册且不在测试中自动卸载真实包；完成静态断言及相关可控任务注册验证。
- [x] 6.4 更新 README 的默认 User 注册、手动重注册、sudo 适用场景、SYSTEM 仅显式选择及 L18/L27 旧结论，运行 `Invoke-Pester tests\Readme.Tests.ps1 -PassThru` 通过。

## 7. 集成验证

- [x] 7.1 全量扫描并更新仍描述 machine-first、portable 降级或 SYSTEM 默认的源码注释与测试说明，确认无旧行为文案残留，运行 `Invoke-Pester tests -PassThru` 全量单元测试通过。
- [x] 7.2 用 fake winget 经真实 `sudo --inline` 做集成探测，验证内联输出、工作目录和非零退出码回传；只执行合成命令，不安装或卸载真实包，并将结果记录到测试输出。
- [x] 7.3 运行 openspec strict 校验与最终 git diff/status 审查，确认所有规格场景均有对应实现测试、仅预期文件变化且无测试临时产物。
- [x] 7.4 修复无网时普通 `winget list` 隐式打开配置源失败导致的全部 unknown：源失败后读取 winget 精确 ARP 身份与 MSIX/AppX family 安装记录恢复 scope 分类，两条路径均失败仍禁止破坏性操作；覆盖离线恢复、多实例与 fail-closed 回归并运行 winget/编排测试。
- [x] 7.5 修复无网时确认迁移的 `winget uninstall --id` 软件源解析失败：传统 ARP 包按旧 scope 读取精确产品码并优先使用 `winget uninstall --product-code`，无产品码时保留精确 ID 路径；覆盖 scope 隔离、离线卸载参数与原迁移事务回归。
