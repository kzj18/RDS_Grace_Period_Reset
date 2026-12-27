# Windows Server RDS 宽限期重置工具（修复版）

> 仅用于实验室、测试或临时应急环境；不能替代正式 RDS CAL 授权。Windows 系统激活（KMS）与 RDS CAL 是不同许可。

## 修复内容

- 批处理入口全部使用 ASCII + CRLF，避免 GBK/换行导致的 `cmd.exe` 解析错误。
- 核心逻辑改为 PowerShell 5.1 脚本 `RDS_Grace_Reset.ps1`。
- 自动以 SYSTEM 执行（管理员运行时通过一次性 SYSTEM 计划任务），满足 `GracePeriod` 键 ACL 要求。
- 安全停止并重启 `TermService`：等待超时后精确校验并终止对应服务 `svchost.exe -k termsvcs -s TermService`，再等待失败恢复或显式启动，并恢复 `UmRdpService`、`SessionEnv`。
- 删除前自动备份 `RCM` 注册表；验证宽限期值已重建且内容变化；失败时返回非零并写日志，不再误报成功。
- 新增 SYSTEM 计划任务安装/卸载/状态查询，默认每 60 天 02:00 执行，错过可补跑、实例互斥；安装时将数据目录 ACL 限制为 SYSTEM 与 Administrators 完全控制。

## 要求

- 核心重置面向具备 PowerShell 5.1 的 Windows Server；计划任务安装/自提升使用 ScheduledTasks 模块，需要 Windows Server 2012 及以上（已在 Windows Server 2022 Standard 实测）。
- 以管理员身份运行；核心操作需要 SYSTEM 权限。
- PowerShell 5.1。

## 推荐用法

### 手动重置（无重启）

```bat
RDS_Grace_Period_Reset_NoReboot.bat
```

批处理会调用 `RDS_Grace_Reset.ps1 -Action Reset`；管理员身份下会自动创建一次性 SYSTEM 任务执行并回收结果。重置通常会导致约 15–60 秒的 RDP 重连，正在运行的 RDP 会话会断开。

### 查看状态

```bat
Check_GracePeriod.bat
Check_GracePeriod_Simple.bat
```

或直接运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action Check
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action Check -Quiet
```

### 持久化计划任务

在安装目录（推荐 `C:\ProgramData\RDS-Grace-Reset`）以管理员身份运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action InstallTask -IntervalDays 60 -StartTime 02:00 -DataDirectory "C:\ProgramData\RDS-Grace-Reset"
```

任务名 `RDS-Grace-Period-Reset`，以 `NT AUTHORITY\SYSTEM` 最高权限运行，默认上次运行后 60 天的 02:00 首次执行；启用错过后补跑、互斥实例、10 分钟执行上限。也可运行 `Create_Scheduled_Task_NoReboot.bat [间隔天数] [HH:mm]`。

查看/删除：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action TaskStatus
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action UninstallTask
```

`Delete_Scheduled_Tasks.bat` 同时清理本工具和旧任务名。

### 日志与备份

默认在数据目录（安装目录）的 `logs/`、`backups/`（默认各保留最新 10 份），并更新 `last-result.json`。

## 参数

```text
-Action Check|Reset|InstallTask|UninstallTask|TaskStatus
-TaskName RDS-Grace-Period-Reset
-IntervalDays 60
-StartTime 02:00
-DataDirectory <脚本目录>
-Retain 10
-StopTimeoutSeconds 15
-StartTimeoutSeconds 60
-Quiet
```

## 标准版入口

`RDS_Grace_Period_Reset.bat` 执行安全重置后询问是否重启服务器；传入 `auto` 参数会自动重启（计划任务模式兼容）。

## 测试

在 Windows PowerShell 5.1 中运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\RDSGraceReset.Tests.ps1
```

测试覆盖批处理换行/ASCII、PowerShell 语法解析，以及正常重置、服务启动失败、删除失败、停服务挂起强杀、停服务失败、宽限期值未变化/缺失、备份失败等流程（使用注入操作，不修改系统服务）。

## 许可与免责声明

本工具只重置 RDS 宽限期计时器，不安装 CAL，不改变 Windows 版本或激活状态。可能不符合 Microsoft 许可协议；长期请购买并配置正式 RDS CAL。使用风险自负。
