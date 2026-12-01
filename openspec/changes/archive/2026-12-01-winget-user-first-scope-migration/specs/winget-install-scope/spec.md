# Spec Delta

## REMOVED Requirements

### Requirement: Portable 包 machine scope 失败时降级 user scope

**Reason**: 普通包的首选方向统一反转为 user scope，原 machine-first 降级契约不再成立。

**Migration**: 普通包改用 user-first 与白名单 machine 重试；已装 machine 包按确认迁移流程处理。

### Requirement: 仅对权限与 portable 类错误触发降级

**Reason**: 原白名单仅描述 machine→user，缺少无适用安装器等 user→machine 信号。

**Migration**: 使用新的 scope 错误白名单与包类型门控，其他失败不自动重试。

### Requirement: 降级前执行 best-effort 残破状态清理

**Reason**: 健康已装包的卸载必须经用户确认，不能与失败后的残破状态清理混为同一自动路径。

**Migration**: 健康包进入确认迁移；无健康已装包的 portable 部分失败才使用 best-effort 清理。

### Requirement: 降级事实在报告与日志中可观测

**Reason**: 报告需要同时描述提升、卸载和迁移，不再只有降级标记。

**Migration**: 使用统一的 scope attempts、已装/目标 scope 和迁移结果报告。

## ADDED Requirements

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

### Requirement: 已装 scope 检测优先于所有增量跳过

系统 SHALL 在 state-match、同代 NO-OP 和内容等价跳过前分别查询 user 与 machine 已装视图，结果 SHALL 区分 user、machine、未安装、双 scope、多实例和未知。

#### Scenario: state 匹配但 scope 不一致

- **WHEN** state 与当前清单匹配且目标为 user，但精确查询仅发现 machine 已装包
- **THEN** 系统不得按 state-match 跳过
- **AND** 进入 scope 迁移决策

#### Scenario: 同代 NO-OP 前发现 scope 漂移

- **WHEN** 当前代已全部应用但某个记录包的实际 scope 与目标不一致
- **THEN** 系统不得直接返回 NO-OP
- **AND** 保持 winget 类别待处理

#### Scenario: 无网时配置源打开失败

- **WHEN** 精确 `winget list` 在读取本地已安装视图前因打开配置源失败而退出
- **THEN** 系统改读 winget 写入的精确 `WinGetPackageIdentifier` ARP 元数据，MSIX/AppX 按清单 `PackageFamilyName` 查询本机安装记录并重新分类
- **AND** 不得通过添加或删除 `--source` 参数假定可绕过源初始化
- **AND** 本地身份元数据不可读或不完整时不得推断为未安装

#### Scenario: 查询结果不明确

- **WHEN** scope 查询与本地目录降级均超时或失败、双 scope 命中或同一 scope 返回多条记录
- **THEN** 系统记录 attention-required 且不得自动卸载或宣称同步完成

### Requirement: 健康已装包迁移必须逐包确认

交互式 apply 发现健康已装包与目标 scope 不一致时，SHALL 展示旧/新 scope 和配置可能丢失的警告，并逐包询问，默认答案 MUST 为拒绝。

#### Scenario: 用户确认迁移

- **WHEN** 用户在提示中明确确认 machine→user 或 user→machine 迁移
- **THEN** 系统按旧 scope 精确卸载，成功后再安装并验证目标 scope

#### Scenario: 无网时按本地产品码卸载传统 ARP 包
- **WHEN** 用户已确认迁移且旧 scope 的唯一 ARP 记录带有匹配包 ID 的产品码
- **THEN** 系统使用该 scope 的产品码执行 `winget uninstall --product-code`，不得依赖 `--id` 的在线软件源解析
- **AND** 没有产品码时才保留精确 `--id` 卸载路径

#### Scenario: 用户拒绝迁移

- **WHEN** 用户直接回车或回答拒绝
- **THEN** 旧包保持不变且不安装目标 scope
- **AND** 记录 `scope-migration-declined` 且不推进 winget `lastApplied`

#### Scenario: 卸载失败

- **WHEN** 用户已确认但旧 scope 卸载失败或结果无法确认
- **THEN** 系统不得安装目标 scope
- **AND** 记录卸载失败且不推进 winget `lastApplied`

#### Scenario: 新安装失败

- **WHEN** 旧 scope 已成功卸载而目标 scope 安装失败
- **THEN** 报告明确说明旧包已卸载且新包安装失败
- **AND** 不写入成功 state 或推进 winget `lastApplied`

### Requirement: 无人值守迁移延迟且不推进完成状态

非交互 apply 发现需确认的迁移时 SHALL 保留旧包并记录 deferred；该类别 MUST NOT 推进 `lastApplied`，其他类别继续按自身结果处理。

#### Scenario: 计划任务发现 scope 不一致

- **WHEN** packages 计划任务发现健康 machine 包需要迁移到 user
- **THEN** 不询问、不卸载、不安装新 scope
- **AND** 记录待手动确认且保持 winget `lastApplied` 不变

#### Scenario: WhatIf 预演

- **WHEN** 以 WhatIf 检测到已装 scope 与目标 scope 不一致
- **THEN** 报告预计迁移操作但不提示、不卸载、不安装

### Requirement: 健康迁移与残破状态清理分离

系统 MUST NOT 在无适用安装器或未留下残破状态时执行预防性卸载；无健康已装包的 portable 部分失败可采用 best-effort 清理，且清理失败不得阻断已获准的 machine 重试。

#### Scenario: Scope 不匹配但无残破安装

- **WHEN** user 安装返回无适用安装器且没有健康已装包或部分状态
- **THEN** 系统直接进行符合条件的 machine 重试且不执行卸载清理

#### Scenario: 健康旧包需要换 scope

- **WHEN** machine 重试前发现健康的 user 已装包
- **THEN** 系统必须先取得迁移确认，不得把该包当作残破状态自动清理

### Requirement: Scope 决策和迁移结果可观测

报告与日志 SHALL 记录已装 scope、目标 scope、各次安装与卸载的 scope 和退出码，以及 confirmed、declined、deferred、ambiguous、failed 或 completed 的迁移结果。

#### Scenario: 提升成功报告

- **WHEN** user 首次安装失败后 machine 重试成功
- **THEN** 成功条目包含实际 machine scope、提升标记及两次安装退出码

#### Scenario: 迁移延迟报告

- **WHEN** 非交互轮次延迟一个 scope 迁移并继续处理其他包
- **THEN** 日志和报告可定位该包、旧/新 scope、延迟原因及未推进的完成状态
