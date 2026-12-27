# Windows Server RDS Grace Period Reset (Fixed)

For lab/test/temporary use only. This does not replace proper RDS CAL licensing.

## Fixes

- All `.bat` entrypoints are ASCII + CRLF, avoiding GBK/line-ending parsing failures.
- Core logic moved to `RDS_Grace_Reset.ps1` (PowerShell 5.1).
- Runs as SYSTEM (administrators self-elevate through a one-shot SYSTEM scheduled task), because `GracePeriod` ACL only grants Administrators `ReadKey`.
- Safe `TermService` restart: waits for graceful stop, verifies and terminates only the exact `svchost.exe -k termsvcs -s TermService` process if stuck in `STOP_PENDING`, waits for recovery or starts it explicitly, and restores `UmRdpService`/`SessionEnv`.
- Backs up the `RCM` registry key before changes; verifies a fresh GracePeriod value is rebuilt and grace days are around 120; returns non-zero on failure instead of reporting false success.
- Scheduled-task install/uninstall/status actions: SYSTEM, default every 60 days at 02:00, StartWhenAvailable, IgnoreNew, 10 minute time limit; installation restricts the data directory ACL to SYSTEM and Administrators FullControl.

## Usage

```bat
RDS_Grace_Period_Reset_NoReboot.bat
Check_GracePeriod.bat
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action Check
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action InstallTask -IntervalDays 60 -StartTime 02:00 -DataDirectory "C:\ProgramData\RDS-Grace-Reset"
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action TaskStatus
powershell -NoProfile -ExecutionPolicy Bypass -File .\RDS_Grace_Reset.ps1 -Action UninstallTask
```

Logs and registry backups are stored under `<DataDirectory>\logs` and `<DataDirectory>\backups` (latest 10 each). `last-result.json` records the latest result.

Test on Windows PowerShell 5.1:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\RDSGraceReset.Tests.ps1
```
