# winget-install-scope Specification

## Purpose

PakageSync 需要明确 winget 包的首选安装 scope、失败后的跨 scope 重试、提升边界以及独立本地版本记录，确保离线部署无需访问 winget 源即可幂等同步。

## Requirements

### Requirement: 普通包统一采用 user-first scope

A 端普通包下载与 B 端普通包安装 SHALL 首先使用 user scope；首次成功后 MUST NOT 再发起 machine 尝试。旧配置中的 `winget.scope` MUST NOT 恢复 machine-first 行为。

#### Scenario: A 端 user 下载首次成功

- **WHEN** A 端以 user scope 成功下载普通包及清单
- **THEN** 导出使用该 user 载荷且不发起 machine 下载

#### Scenario: B 端 user 安装首次成功

- **WHEN** B 端以 user scope 成功安装普通包
- **THEN** 该包以实际 user scope 记入成功报告且不发起 machine 安装

#### Scenario: 旧配置仍含失效首选键

- **WHEN** B 端读取仍含 `winget.scope: machine` 的旧配置
- **THEN** 配置继续可解析且普通包仍先使用 user scope

### Requirement: 仅明确 scope 错误触发一次 machine 重试

普通包仅在无适用安装器或拒绝访问时 SHALL 以 machine 重试一次；portable 额外允许 `0x8A150052`、`0x8A150054`、`0x8A150057`。其他失败 MUST NOT 自动重试。

#### Scenario: 无适用安装器触发提升

- **WHEN** user scope 返回无适用安装器且清单未禁止 machine scope
- **THEN** 系统以 machine scope 重试一次并保留两次退出码

#### Scenario: portable 残破状态错误触发提升

- **WHEN** portable 包 user scope 返回 `0x8A150052`、`0x8A150054` 或 `0x8A150057`
- **THEN** 系统进入一次 machine 重试路径

#### Scenario: 确定性或未知失败不重试

- **WHEN** user scope 因版本不存在、下载失败、超时或普通安装器 `1603` 失败
- **THEN** 系统记录该次失败且不执行 machine 安装

#### Scenario: 清单禁止 machine scope

- **WHEN** 包显式声明 `Scope: user` 或类型为 MSIX/AppX
- **THEN** 系统不得以 machine scope 重试该包

### Requirement: machine 操作复用安全的提升边界

需要提升的安装或卸载在已有管理员令牌时 SHALL 直接执行；交互式非提升进程 SHALL 使用 `sudo --inline`；非交互非提升进程 MUST NOT 发起可能等待 UAC 的 sudo。

#### Scenario: 已提升进程直接重试

- **WHEN** User/Highest packages 任务需要执行 machine 安装或卸载
- **THEN** 系统在同一管理员 User 进程中直接执行，不调用 sudo、不切换 SYSTEM

#### Scenario: 普通交互 Shell 使用内联 sudo

- **WHEN** 非提升交互式 apply 需要执行 machine 操作且本机 sudo 可用
- **THEN** 系统以 `sudo --inline` 执行目标命令并回传输出与退出码
- **AND** 提升前后保持同一用户身份

#### Scenario: 非交互非提升进程不等待 UAC

- **WHEN** 非交互进程没有管理员令牌却需要 machine 操作
- **THEN** 系统记录需要手动提升的错误且不调用 sudo

### Requirement: Runtime winget 保持机器级安装

Python/Node runtime bootstrap SHALL 固定使用 machine scope，MUST NOT 先尝试 user scope，并继续验证机器 PATH 与解释器解析契约。

#### Scenario: Runtime 引导安装 Python 或 Node

- **WHEN** bootstrap 安装 runtime winget 清单中的 Python 或 Node
- **THEN** 首次安装即使用 machine scope
- **AND** 装后继续验证机器 PATH 与对应可执行文件可解析

### Requirement: 独立本地版本记录驱动所有增量跳过

系统 SHALL 以 `system-state.json` 中 PakageSync 自己写入的包 ID 与 `PackageVersion` 作为本地应用清单。state-match、同代 NO-OP、内容等价跳过和整轮快速 NO-OP MUST NOT 调用 `winget list`、查询 ARP/AppX 或比较安装器 SHA256。

#### Scenario: 本地版本匹配

- **WHEN** 当前清单包 ID 与 `PackageVersion` 和本地记录一致
- **THEN** 系统跳过该包且不解析或执行 winget
- **AND** 不读取安装器 SHA256、ARP、AppX 或实际 scope

#### Scenario: 同代或内容等价

- **WHEN** 当前代已应用或类别内容与已验证基线等价
- **THEN** 系统直接跳过，不因实际安装状态、scope 或本地注册表视图重新打开该类别

#### Scenario: 无网或没有任何 winget source

- **WHEN** B 端无网、源不可访问或已移除全部联网 source
- **THEN** 无更新的本地记录包仍正常跳过
- **AND** 不产生 winget list、源初始化、ARP 或 AppX 探测错误

### Requirement: 版本变化进入正常安装更新

本地无记录或清单 `PackageVersion` 与记录不同的包 SHALL 走正常 user-first 安装与既有 machine 重试逻辑；成功后更新本地版本记录。

#### Scenario: 无本地记录

- **WHEN** 清单包没有 PakageSync 本地应用记录
- **THEN** 系统执行正常安装，不通过额外探测决定是否安装

#### Scenario: 版本变化

- **WHEN** 清单版本与本地记录不同
- **THEN** 系统执行正常安装或更新并在成功后写入新版本

#### Scenario: 同版本安装器变化

- **WHEN** 包 ID 与版本未变但安装器 SHA256 或实际安装视图变化
- **THEN** 系统忽略该差异，不重装、不迁移 scope

### Requirement: 本地记录边界明确且可人工恢复

系统 MUST NOT 宣称能发现手动卸载、外部升级或 scope 漂移。需要重装同版本包时，运维 SHALL 删除对应本地记录或发布版本变化。

#### Scenario: 手动卸载同版本包

- **WHEN** 包被外部卸载但本地版本记录仍匹配
- **THEN** PakageSync 继续忽略该包
- **AND** 运维可删除该记录使下一轮进入正常安装

#### Scenario: WhatIf 预演

- **WHEN** 用户执行 WhatIf
- **THEN** 系统仅比较清单版本与本地记录并报告 recorded、update-available 或 not-recorded
- **AND** 不执行 winget、ARP、AppX、卸载或 sudo

### Requirement: portable 残破清理不引入健康状态探测

系统 MUST NOT 在无适用安装器或未留下残破状态时执行预防性卸载；portable 部分失败可采用既有 best-effort 清理，且清理失败不得阻断已获准的 machine 重试。

#### Scenario: Scope 不匹配但无残破安装

- **WHEN** user 安装返回无适用安装器
- **THEN** 系统直接进行符合条件的 machine 重试且不执行卸载清理或健康已装包查询

### Requirement: 安装决策和本地跳过可观测

报告与日志 SHALL 记录各次安装 scope 和退出码，以及基于本地版本记录的 skipped 条目；成功记录中的 SHA256 与 scope 仅作诊断，不参与后续跳过。

#### Scenario: 提升成功报告

- **WHEN** user 首次安装失败后 machine 重试成功
- **THEN** 成功条目包含实际 machine scope、提升标记及两次安装退出码

#### Scenario: 本地版本跳过报告

- **WHEN** 包因本地版本匹配被跳过
- **THEN** skipped 条目包含包 ID、版本和 state-match 原因，且不要求 SHA256 字段
