# RDS Grace Period Reset Server 2022 修复设计

## 目标

修复 `shellsec/RDS_Grace_Period_Reset` 在 Windows Server 2022 实测中发现的问题，使其能在 SYSTEM 权限下可靠完成 RDS 宽限期重置，并能安全地持久化为定期计划任务。

## 实测问题

1. Git 中的 `.bat` 为 LF，GBK 环境下 `cmd.exe` 错位解析。
2. `GracePeriod` 键 ACL 只给 Administrators `ReadKey`，需要 SYSTEM。
3. 活动 RDP 会话下 `net stop TermService /y` 停在 `STOP_PENDING`，脚本随后启动服务失败，却仍打印“重置完成”并返回 0。
4. 原脚本备份、验证和清理逻辑分散在 GBK 批处理中，难以可靠判断失败。

## 方案

采用 development 模式，用单一 PowerShell 5.1 核心脚本替代易错的批处理业务逻辑，保留原批处理文件名作为薄入口。

### 核心脚本 `RDS_Grace_Reset.ps1`

支持动作：
- `Check`：只读查询宽限期天数、注册表值、TermService 及依赖服务状态。
- `Reset`：备份 `RCM` 注册表；在 SYSTEM 下删除 `GracePeriod` 键；安全停止并重启 `TermService`（等待超时后精确校验并终止对应 `svchost.exe -k termsvcs -s TermService`，再等待恢复或显式启动）；恢复原本运行的依赖服务；验证注册表值已重建、宽限期约 120 天且值内容变化。任一步失败均返回非零并记录失败结果。
- `InstallTask`：注册 SYSTEM 计划任务，默认每 60 天 02:00 执行，启用 StartWhenAvailable、互斥实例与 10 分钟执行上限。
- `UninstallTask`：删除本工具创建的计划任务。
- `TaskStatus`：只读返回计划任务信息。

非 SYSTEM 且具备管理员权限时，`Reset` 可通过一次性 SYSTEM 计划任务自提升并回收结果；非管理员明确报错。

### 兼容入口

保留所有原 `.bat` 文件名，文件只含 ASCII 并通过 PowerShell 调用核心脚本；`.gitattributes` 强制 `.bat` CRLF。所有 PowerShell 脚本仅使用 ASCII 文本，避免 PS 5.1 无 BOM UTF-8 解析问题。

### 日志与备份

默认保存在脚本目录的 `logs/` 与 `backups/`（安装到 `C:\ProgramData\RDS-Grace-Reset` 时即在该目录下），默认各保留最新 10 份，并写入 `last-result.json`。

## 非目标

- 不改变 RDS CAL 授权合规性；KMS 仅用于 Windows 系统激活，由独立运维步骤执行。
- 不自动重启整机；重置通过重启 TermService 完成。保留标准批处理入口执行后可选重启提示。

## 测试

- Windows PowerShell 5.1 运行自包含测试 `tests/RDSGraceReset.Tests.ps1`：
  - 所有 `.bat` 使用 CRLF 且无裸 LF；关键入口调用 PowerShell 核心。
  - 所有 `.ps1` 通过 PowerShell AST 解析，无语法错误。
  - 注入模拟操作测试重置流程：成功路径；启动失败不得误报成功；删除失败仍恢复服务；停止失败不继续；验证失败返回失败。
- 实机在 `win-ie-rds-01` 上部署并通过计划任务真实执行一次，核验宽限期、服务、RDS 会话及 Windows Desktop Hub 槽位恢复。
