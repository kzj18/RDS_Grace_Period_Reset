$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$script:passed = 0
$script:failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) { $script:passed++; Write-Output "PASS: $Message" }
    else { $script:failed++; Write-Output "FAIL: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ([string]$Expected -eq [string]$Actual) { $script:passed++; Write-Output "PASS: $Message" }
    else { $script:failed++; Write-Output "FAIL: $Message (expected '$Expected', got '$Actual')" }
}

function Get-BatchFiles {
    @(Get-ChildItem -LiteralPath $repoRoot -Filter '*.bat' -File | Sort-Object Name)
}

Write-Output '--- File policy tests ---'
$batFiles = Get-BatchFiles
Assert-True ($batFiles.Count -ge 8) 'all legacy .bat entrypoints are present'
foreach ($file in $batFiles) {
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    $bareLf = $false
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -eq 0x0A -and ($i -eq 0 -or $bytes[$i - 1] -ne 0x0D)) { $bareLf = $true; break }
    }
    Assert-True (-not $bareLf) "$($file.Name) uses CRLF only"
    $ascii = $true
    foreach ($b in $bytes) { if ($b -gt 0x7F) { $ascii = $false; break } }
    Assert-True $ascii "$($file.Name) is ASCII-safe"
}

$wrappers = @('RDS_Grace_Period_Reset_NoReboot.bat','RDS_Grace_Period_Reset.bat','Check_GracePeriod.bat','Check_GracePeriod_Simple.bat','Create_Scheduled_Task.bat','Create_Scheduled_Task_NoReboot.bat','Delete_Scheduled_Tasks.bat')
foreach ($name in $wrappers) {
    $path = Join-Path $repoRoot $name
    $text = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
    Assert-True ($text -match 'RDS_Grace_Reset\.ps1') "$name delegates to RDS_Grace_Reset.ps1"
    Assert-True ($text -notmatch '-DataDirectory "%~dp0"') "$name avoids trailing-backslash quoted path"
}

$psFiles = @(Get-ChildItem -LiteralPath $repoRoot -Filter '*.ps1' -File)
Assert-True (Test-Path -LiteralPath (Join-Path $repoRoot 'RDS_Grace_Reset.ps1')) 'RDS_Grace_Reset.ps1 exists'
foreach ($file in $psFiles) {
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    Assert-Equal 0 $errors.Count "$($file.Name) parses without syntax errors"
}

$corePath = Join-Path $repoRoot 'RDS_Grace_Reset.ps1'
if (-not (Test-Path -LiteralPath $corePath)) {
    Write-Output "FAIL: core script missing at $corePath"
    $script:failed++
    Write-Output "RESULT: $($script:passed) passed, $($script:failed) failed"
    exit 1
}
. $corePath

$normalized = Normalize-DirectoryPath ((Join-Path $env:TEMP 'rds-grace-normalize') + '\')
Assert-Equal (Join-Path $env:TEMP 'rds-grace-normalize') $normalized 'trailing backslash is removed from DataDirectory'
Assert-Equal 'C:\' (Normalize-DirectoryPath 'C:\') 'drive root keeps trailing backslash'

Write-Output '--- Workflow tests ---'
function New-TestOps {
    param([hashtable]$Config)
    $global:RdsTestCallLog = New-Object System.Collections.ArrayList
    $state = @{
        GetStatus = ({
            param([string]$Phase)
            $obj = if ($Phase -eq 'before') { $Config.Before } else { $Config.After }
            [pscustomobject]$obj
        }).GetNewClosure()
        BackupRegistry = ({
            param([string]$Directory)
            [void]$global:RdsTestCallLog.Add('backup')
            if ($Config.BackupThrows) { throw 'registry_backup_failed' }
            Join-Path $Directory 'backup.reg'
        }).GetNewClosure()
        StopTermService = ({
            param([int]$TimeoutSeconds)
            [void]$global:RdsTestCallLog.Add('stop')
            if ($Config.StopThrows) { throw 'service_stop_failed' }
            [pscustomobject]@{ State = $Config.StopState; Forced = $false }
        }).GetNewClosure()
        RemoveGracePeriodKey = ({
            [void]$global:RdsTestCallLog.Add('remove')
            if ($Config.RemoveThrows) { throw 'grace_key_delete_failed' }
            [bool]$Config.RemoveResult
        }).GetNewClosure()
        ForceTerminateTermService = ({
            [void]$global:RdsTestCallLog.Add('force')
            if ($Config.ForceThrows) { throw 'force_stop_failed' }
            [pscustomobject]@{ Pid = 1234 }
        }).GetNewClosure()
        StartTermService = ({
            [void]$global:RdsTestCallLog.Add('start')
            if ($Config.StartThrows) { throw 'service_start_failed' }
            [pscustomobject]@{ Running = [bool]$Config.StartRunning; State = if ($Config.StartRunning) { 'Running' } else { 'Stopped' }; DependentsRestored = if ($Config.ContainsKey('DependentsRestored')) { [bool]$Config.DependentsRestored } else { [bool]$Config.StartRunning } }
        }).GetNewClosure()
    }
    return $state
}

$tempDir = Join-Path $env:TEMP ('rds-grace-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir | Out-Null

$baseBefore = @{ GraceDays = 72; ValueExists = $true; ValueSha256 = 'oldhash'; ServiceState = 'Running' }
$baseAfter = @{ GraceDays = 119; ValueExists = $true; ValueSha256 = 'newhash'; ServiceState = 'Running' }

# 1. Happy path
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; BackupThrows = $false; StopState = 'Stopped'; RemoveResult = $true; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True ([bool]$r.Success) 'happy path succeeds'
Assert-Equal 72 $r.BeforeDays 'happy path records before days'
Assert-Equal 119 $r.AfterDays 'happy path records after days'
Assert-Equal 'backup,stop,remove,start' ($global:RdsTestCallLog -join ',') 'happy path call order'

# 2. Start failure must not report success
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; StopState = 'Stopped'; RemoveResult = $true; StartRunning = $false }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'start failure reports failure'
Assert-Equal 'service_not_running_after_start' $r.Error 'start failure error code'

# 3. Delete failure restores service
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; StopState = 'Stopped'; RemoveResult = $false; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'delete failure reports failure'
Assert-Equal 'grace_key_delete_failed' $r.Error 'delete failure error code'
Assert-True ($global:RdsTestCallLog -contains 'start') 'delete failure still restores service'

# 4. Stop pending path deletes before forcing and restarts
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; StopState = 'StopPending'; RemoveResult = $true; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True ([bool]$r.Success) 'stop pending path succeeds'
Assert-True ([bool]$r.ForcedStop) 'stop pending path records forced stop'
Assert-Equal 'backup,stop,remove,force,start' ($global:RdsTestCallLog -join ',') 'stop pending call order'

# 5. Service still running after stop request must not delete key
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; StopState = 'Running'; RemoveResult = $true; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'service_stop_failure reports failure'
Assert-Equal 'service_stop_failed' $r.Error 'service_stop_failure error code'
Assert-True (-not ($global:RdsTestCallLog -contains 'remove')) 'service_stop_failure does not delete key'
Assert-True ($global:RdsTestCallLog -contains 'start') 'service_stop_failure restores dependents'

# 5b. Dependent service failure reports failure
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; StopState = 'Stopped'; RemoveResult = $true; StartRunning = $true; DependentsRestored = $false }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'dependent restart failure reports failure'
Assert-Equal 'dependent_service_not_running' $r.Error 'dependent restart failure error code'

# 6. Stale grace value after restart is failure
$staleAfter = @{ GraceDays = 119; ValueExists = $true; ValueSha256 = 'oldhash'; ServiceState = 'Running' }
$ops = New-TestOps @{ Before = $baseBefore; After = $staleAfter; StopState = 'Stopped'; RemoveResult = $true; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'stale value reports failure'
Assert-Equal 'grace_value_unchanged' $r.Error 'stale value error code'

# 7. Missing grace value after restart is failure
$missingAfter = @{ GraceDays = 0; ValueExists = $false; ValueSha256 = ''; ServiceState = 'Running' }
$ops = New-TestOps @{ Before = $baseBefore; After = $missingAfter; StopState = 'Stopped'; RemoveResult = $true; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'missing value reports failure'
Assert-Equal 'grace_value_missing' $r.Error 'missing value error code'

# 8. Backup failure aborts before touching service
$ops = New-TestOps @{ Before = $baseBefore; After = $baseAfter; BackupThrows = $true; StopState = 'Stopped'; RemoveResult = $true; StartRunning = $true }
$r = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $tempDir -Retain 5 -StopTimeoutSeconds 10
Assert-True (-not [bool]$r.Success) 'backup failure reports failure'
Assert-Equal 'registry_backup_failed' $r.Error 'backup failure error code'
Assert-True (-not ($global:RdsTestCallLog -contains 'stop')) 'backup failure does not stop service'

Write-Output '--- Data directory ACL test ---'
$aclTestDir = Join-Path $env:TEMP ('rds-grace-acl-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $aclTestDir -Force | Out-Null
& icacls.exe $aclTestDir /grant 'BUILTIN\Users:(OI)(CI)W' | Out-Null
Protect-DataDirectory -Path $aclTestDir
$acl = Get-Acl -LiteralPath $aclTestDir
$userRules = @($acl.Access | Where-Object { $_.IdentityReference.Value -eq 'BUILTIN\Users' })
$systemFull = @($acl.Access | Where-Object { $_.IdentityReference.Value -eq 'NT AUTHORITY\SYSTEM' -and $_.FileSystemRights -eq 'FullControl' })
$adminFull = @($acl.Access | Where-Object { $_.IdentityReference.Value -eq 'BUILTIN\Administrators' -and $_.FileSystemRights -eq 'FullControl' })
$protected = $acl.AreAccessRulesProtected
Assert-Equal 0 $userRules.Count 'data directory removes BUILTIN\Users access'
Assert-True ($systemFull.Count -ge 1) 'data directory grants SYSTEM FullControl'
Assert-True ($adminFull.Count -ge 1) 'data directory grants Administrators FullControl'
Assert-True $protected 'data directory disables inherited ACLs'
Remove-Item -LiteralPath $aclTestDir -Recurse -Force -ErrorAction SilentlyContinue

Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "RESULT: $($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
