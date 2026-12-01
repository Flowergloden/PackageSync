# package-apply-principal Specification

## Purpose

定义 B 端 packages 计划任务以哪个 Windows 主体运行，以及该主体如何提供高权限、正确用户 profile 和无人值守非交互执行语义。

## Requirements

### Requirement: Packages 任务默认使用管理员 User 主体

注册 B 端 packages 计划任务且未显式指定主体时，系统 SHALL 使用执行注册的管理员账户，并采用 S4U 与 RunLevel Highest，使任务在注销后仍可运行且普通包 user scope 落入该用户 profile。

#### Scenario: 默认注册使用当前管理员

- **WHEN** 管理员注册 B 端任务且未提供 `-PackagesTaskPrincipal`
- **THEN** `PakageSync-Apply-Packages` 的主体是该管理员 User
- **AND** LogonType 为 S4U、RunLevel 为 Highest
- **AND** 任务继续应用 `winget,pip,npm` 类别

### Requirement: SYSTEM 仅由显式运维选择

系统 SHALL 保留显式注册 SYSTEM 主体的运维出口，且 MUST NOT 因 winget 安装、卸载或 scope 迁移失败而自动把任务主体改为 SYSTEM。

#### Scenario: 显式选择 SYSTEM

- **WHEN** 管理员以 `-PackagesTaskPrincipal SYSTEM` 注册 B 端 packages 任务
- **THEN** 任务主体为 SYSTEM、LogonType 为 ServiceAccount、RunLevel 为 Highest

#### Scenario: 安装失败不自动改变主体

- **WHEN** 默认 User 主体任务发生 winget 安装或迁移失败
- **THEN** 系统记录失败且保持后续任务主体不变
- **AND** 不自动创建或重注册 SYSTEM packages 任务

### Requirement: Packages 任务显式采用非交互 apply

由 packages 计划任务启动的 apply SHALL 被标记为非交互执行，MUST NOT 显示控制台确认提示或等待用户输入。

#### Scenario: 无人值守轮次遇到待确认操作

- **WHEN** packages 计划任务发现需要用户确认的 scope 迁移
- **THEN** 任务按非交互规则延迟该迁移并记录待处理状态
- **AND** 不显示提示、不卸载旧包、不等待控制台输入
