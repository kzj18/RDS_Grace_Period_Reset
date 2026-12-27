# RDS Grace Period Reset Fix Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the RDS grace-period reset reliable on Windows Server 2022 and deploy it as a SYSTEM scheduled task.

**Architecture:** Replace fragile batch business logic with one PowerShell 5.1 core script, keep original batch filenames as ASCII wrappers, enforce CRLF for batch files, add self-contained PowerShell tests, then deploy under `C:\ProgramData\RDS-Grace-Reset` with a SYSTEM scheduled task.

**Tech Stack:** Windows PowerShell 5.1, Batch, Windows Task Scheduler, DISM/slmgr (separate KMS ops)

**Spec:** `docs/superpowers/specs/2026-12-28-fix-rds-grace-reset-design.md`

## Global Constraints

- `.bat` files must be CRLF-only; `.ps1` files must parse with zero errors on PowerShell 5.1.
- Core reset must never report success unless service is running and GracePeriod was rebuilt with a fresh value.
- No credentials, tokens or private keys in repository or logs.
- Scheduled task runs as `NT AUTHORITY\SYSTEM` every 60 days at 02:00 local time.

## Review Focus

- `TermService` stuck in `STOP_PENDING`: force-kill only the verified service PID, then restore service and dependents.
- Service restart failure: exit non-zero and persist failure result; never print success.
- GracePeriod delete failure or stale value after restart: report failure and leave service running.
- Batch encoding/line endings on Windows: CRLF, ASCII wrappers, no GBK parsing errors.
- Running as non-SYSTEM administrator: elevate via one-shot SYSTEM task or return explicit error.

---

### Task 1: Core script and tests

**Files:**
- Create: `RDS_Grace_Reset.ps1`
- Create: `tests/RDSGraceReset.Tests.ps1`
- Create: `.gitattributes`
- Modify: `.bat` wrappers, `Check_GracePeriod.ps1`, `README.md`, `README.en.md`

**Interfaces:**
- `RDS_Grace_Reset.ps1 -Action Check|Reset|InstallTask|UninstallTask|TaskStatus`
- `Invoke-ResetWorkflow -Operations <hashtable> -BackupDirectory <string> -Retain <int>` returns result object with `Success`, `BeforeDays`, `AfterDays`, `Error`.

- [ ] **Step 1: Write failing tests** in `tests/RDSGraceReset.Tests.ps1` for CRLF batch files, AST parsing, and five workflow scenarios (success, start failure, delete failure, stop failure, stale value).
- [ ] **Step 2: Run tests on Windows PowerShell 5.1** and verify they fail because core script is missing and batch files are LF.
- [ ] **Step 3: Implement `RDS_Grace_Reset.ps1`** and rewrite `.bat` wrappers as ASCII CRLF entrypoints calling it.
- [ ] **Step 4: Run tests** and verify all pass; update check script and README.
- [ ] **Step 5: Commit** branch changes.

### Task 2: Deploy and verify on win-ie-rds-01

**Files:**
- Deploy: `C:\ProgramData\RDS-Grace-Reset\`
- Task: `RDS-Grace-Period-Reset`

- [ ] **Step 1: Copy scripts** to `win-ie-rds-01` via PowerShell Direct.
- [ ] **Step 2: Run `-Action InstallTask`** and verify task principal/trigger/settings.
- [ ] **Step 3: Trigger the real scheduled task** and verify exit code 0, GracePeriod changed, service/dependents Running, grace days ~120, Hub slots/Native recovered.
- [ ] **Step 4: Save evidence** under project private output.

### Task 3: Configure internal KMS on win-ie-rds-01

- [ ] **Step 1: Convert edition** from ServerStandardEval to ServerStandard using DISM with GVLK and reboot.
- [ ] **Step 2: Set KMS** to `kms.production.internal.itifashion.com:1688`, run `/ato`, verify license status and KMS server.
- [ ] **Step 3: Verify Hub slots and RDS grace** after reboot.
