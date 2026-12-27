param(
    [ValidateSet('Check', 'Reset', 'InstallTask', 'UninstallTask', 'TaskStatus')]
    [string]$Action = 'Check',
    [string]$TaskName = 'RDS-Grace-Period-Reset',
    [ValidateRange(1, 365)]
    [int]$IntervalDays = 60,
    [ValidatePattern('^([01][0-9]|2[0-3]):[0-5][0-9]$')]
    [string]$StartTime = '02:00',
    [string]$DataDirectory = $PSScriptRoot,
    [ValidateRange(1, 100)]
    [int]$Retain = 10,
    [ValidateRange(1, 300)]
    [int]$StopTimeoutSeconds = 15,
    [ValidateRange(5, 600)]
    [int]$StartTimeoutSeconds = 60,
    [switch]$Quiet,
    [string]$ResultFile
)

$ErrorActionPreference = 'Stop'
$script:GraceRegPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\RCM\GracePeriod'
$script:RcmRegExePath = 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\RCM'
$script:LegacyTaskNames = @('RDS_Grace_Period_Reset', 'RDS_Grace_Period_Reset_NoReboot')
$script:WasDependentRunning = @{}

function Normalize-DirectoryPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = $PSScriptRoot }
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) { $full = $full.TrimEnd('\') }
    return $full
}

function Test-IsSystem {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        if ($identity.IsSystem) { return $true }
        return ($identity.User.Value -eq 'S-1-5-18')
    } catch {
        return $false
    }
}

function Test-IsElevatedAdmin {
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-ServiceStateText {
    param([string]$Name)
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $svc) { return 'Missing' }
    return $svc.Status.ToString()
}

function Get-GracePeriodSnapshot {
    $graceDays = $null
    $valueExists = $false
    $valueName = ''
    $valueSha256 = ''
    $valueBytes = 0
    try {
        $ts = Get-CimInstance -Namespace 'root/CIMV2/TerminalServices' -ClassName 'Win32_TerminalServiceSetting' -ErrorAction Stop
        $gp = Invoke-CimMethod -InputObject $ts -MethodName 'GetGracePeriodDays' -ErrorAction Stop
        if ($null -ne $gp -and $null -ne $gp.DaysLeft) { $graceDays = [int]$gp.DaysLeft }
    } catch {
        $graceDays = $null
    }
    if (Test-Path -LiteralPath $script:GraceRegPath) {
        $key = Get-Item -LiteralPath $script:GraceRegPath -ErrorAction SilentlyContinue
        if ($null -ne $key) {
            $names = @($key.GetValueNames() | Where-Object { $_ -like 'L$RTMTIMEBOMB*' })
            if ($names.Count -gt 0) {
                $name = $names[0]
                $raw = $key.GetValue($name)
                if ($raw -is [byte[]]) {
                    $sha = [Security.Cryptography.SHA256]::Create().ComputeHash($raw)
                    $valueExists = $true
                    $valueName = $name
                    $valueSha256 = ([BitConverter]::ToString($sha)).Replace('-', '').ToLowerInvariant()
                    $valueBytes = $raw.Length
                }
            }
        }
    }
    return [pscustomobject]@{
        GraceDays = $graceDays
        ValueExists = $valueExists
        ValueName = $valueName
        ValueSha256 = $valueSha256
        ValueBytes = $valueBytes
    }
}

function Protect-DataDirectory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) {
        [void]$acl.RemoveAccessRuleSpecific($rule)
    }
    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('NT AUTHORITY\SYSTEM', 'FullControl', $inherit, $prop, $allow)))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Administrators', 'FullControl', $inherit, $prop, $allow)))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Remove-OldFiles {
    param([string]$Directory, [string]$Pattern, [int]$Keep)
    if ($Keep -lt 1 -or -not (Test-Path -LiteralPath $Directory)) { return }
    $files = @(Get-ChildItem -LiteralPath $Directory -Filter $Pattern -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($files.Count -gt $Keep) {
        $files | Select-Object -Skip $Keep | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

function New-ProductionOperations {
    param([int]$StartTimeout)
    $script:OperationStartTimeout = $StartTimeout
    $ops = @{}
    $ops.GetStatus = {
        param([string]$Phase)
        $snap = Get-GracePeriodSnapshot
        [pscustomobject]@{
            GraceDays = $snap.GraceDays
            ValueExists = $snap.ValueExists
            ValueSha256 = $snap.ValueSha256
            ServiceState = Get-ServiceStateText 'TermService'
        }
    }
    $ops.BackupRegistry = {
        param([string]$Directory)
        if (-not (Test-Path -LiteralPath $Directory)) {
            New-Item -ItemType Directory -Path $Directory -Force | Out-Null
        }
        $fileName = 'RCM-' + (Get-Date).ToString('yyyyMMdd-HHmmssfff') + '.reg'
        $path = Join-Path $Directory $fileName
        $output = & reg.exe export $script:RcmRegExePath $path /y 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $path)) {
            throw 'registry_backup_failed'
        }
        return $path
    }
    $ops.StopTermService = {
        param([int]$TimeoutSeconds)
        $script:WasDependentRunning = @{}
        foreach ($dep in @('UmRdpService', 'SessionEnv')) {
            $d = Get-Service -Name $dep -ErrorAction SilentlyContinue
            $script:WasDependentRunning[$dep] = ($null -ne $d -and $d.Status -eq 'Running')
        }
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction SilentlyContinue
        if ($null -eq $svc) { throw 'term_service_missing' }
        if ($svc.State -eq 'Stopped') {
            return [pscustomobject]@{ State = 'Stopped'; Forced = $false }
        }
        foreach ($dep in @('UmRdpService', 'SessionEnv')) {
            if ($script:WasDependentRunning[$dep]) {
                $null = & sc.exe stop $dep 2>&1
            }
        }
        $depDeadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $depDeadline) {
            $stillRunning = $false
            foreach ($dep in @('UmRdpService', 'SessionEnv')) {
                if ($script:WasDependentRunning[$dep]) {
                    $d = Get-Service -Name $dep -ErrorAction SilentlyContinue
                    if ($null -ne $d -and $d.Status -eq 'Running') { $stillRunning = $true }
                }
            }
            if (-not $stillRunning) { break }
            Start-Sleep -Milliseconds 300
        }
        $null = & sc.exe stop TermService 2>&1
        $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSeconds))
        $retryAt = (Get-Date).AddSeconds(2)
        $canRetryStop = $true
        $state = (Get-Service -Name 'TermService').Status.ToString()
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
            $state = (Get-Service -Name 'TermService').Status.ToString()
            if ($state -eq 'Stopped') {
                return [pscustomobject]@{ State = 'Stopped'; Forced = $false }
            }
            if ($state -eq 'Running' -and $canRetryStop -and (Get-Date) -ge $retryAt) {
                $null = & sc.exe stop TermService 2>&1
                $canRetryStop = $false
            }
        }
        return [pscustomobject]@{ State = $state; Forced = $false }
    }
    $ops.RemoveGracePeriodKey = {
        if (Test-Path -LiteralPath $script:GraceRegPath) {
            Remove-Item -LiteralPath $script:GraceRegPath -Recurse -Force -ErrorAction Stop
        }
        return (-not (Test-Path -LiteralPath $script:GraceRegPath))
    }
    $ops.ForceTerminateTermService = {
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction Stop
        $processId = [int]$svc.ProcessId
        if ($processId -le 0) {
            throw 'term_process_missing'
        }
        $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $processId) -ErrorAction Stop
        if ($null -eq $proc -or $proc.Name -ne 'svchost.exe' -or $proc.CommandLine -notmatch 'termsvcs' -or $proc.CommandLine -notmatch 'TermService') {
            throw 'term_process_identity_mismatch'
        }
        $null = & taskkill.exe /f /pid $processId 2>&1
        $killDeadline = (Get-Date).AddSeconds(5)
        do {
            Start-Sleep -Milliseconds 200
            $alive = Get-Process -Id $processId -ErrorAction SilentlyContinue
        } while ($null -ne $alive -and (Get-Date) -lt $killDeadline)
        if ($null -ne $alive) {
            throw 'term_process_kill_failed'
        }
        return [pscustomobject]@{ Pid = $processId }
    }
    $ops.StartTermService = {
        $deadline = (Get-Date).AddSeconds([Math]::Max(5, $script:OperationStartTimeout))
        $state = Get-ServiceStateText 'TermService'
        while ((Get-Date) -lt $deadline -and $state -ne 'Running') {
            if ($state -eq 'Stopped') {
                $null = & sc.exe start TermService 2>&1
            }
            Start-Sleep -Milliseconds 500
            $state = Get-ServiceStateText 'TermService'
        }
        if ($state -ne 'Running') {
            $null = & sc.exe start TermService 2>&1
            $deadline2 = (Get-Date).AddSeconds(15)
            while ((Get-Date) -lt $deadline2 -and $state -ne 'Running') {
                Start-Sleep -Milliseconds 500
                $state = Get-ServiceStateText 'TermService'
            }
        }
        $dependentsOk = $true
        foreach ($dep in @('UmRdpService', 'SessionEnv')) {
            if ($script:WasDependentRunning.ContainsKey($dep) -and $script:WasDependentRunning[$dep]) {
                $d = Get-Service -Name $dep -ErrorAction SilentlyContinue
                if ($null -eq $d -or $d.Status -ne 'Running') {
                    try { Start-Service -Name $dep -ErrorAction Stop } catch { }
                }
                $depDeadline = (Get-Date).AddSeconds(10)
                do {
                    $d = Get-Service -Name $dep -ErrorAction SilentlyContinue
                    if ($null -ne $d -and $d.Status -eq 'Running') { break }
                    Start-Sleep -Milliseconds 500
                } while ((Get-Date) -lt $depDeadline)
                if ($null -eq $d -or $d.Status -ne 'Running') {
                    $dependentsOk = $false
                }
            }
        }
        if ($state -eq 'Running') {
            $valueDeadline = (Get-Date).AddSeconds(10)
            do {
                $snap = Get-GracePeriodSnapshot
                if ($snap.ValueExists) { break }
                Start-Sleep -Milliseconds 500
            } while ((Get-Date) -lt $valueDeadline)
        }
        return [pscustomobject]@{
            Running = ($state -eq 'Running')
            State = $state
            DependentsRestored = $dependentsOk
        }
    }
    return $ops
}
function Invoke-ResetWorkflow {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Operations,
        [Parameter(Mandatory = $true)][string]$BackupDirectory,
        [int]$Retain = 10,
        [int]$StopTimeoutSeconds = 15
    )
    $steps = New-Object System.Collections.ArrayList
    $result = [pscustomobject]@{
        Success = $false
        BeforeDays = $null
        AfterDays = $null
        ForcedStop = $false
        Error = $null
        BackupPath = $null
        Steps = @()
        CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
    }
    $stopFailed = $false
    $needRecovery = $false
    $startError = $null
    $dependentError = $null
    $deleteOk = $false
    $deleteError = $null
    $forceError = $null
    $stopResult = $null
    try {
        $before = & $Operations.GetStatus 'before'
        $result.BeforeDays = $before.GraceDays
        try {
            $backupPath = & $Operations.BackupRegistry $BackupDirectory
            if ([string]::IsNullOrWhiteSpace([string]$backupPath)) { throw 'registry_backup_failed' }
            $result.BackupPath = [string]$backupPath
            [void]$steps.Add('backup')
        } catch {
            $message = $_.Exception.Message
            if ([string]::IsNullOrWhiteSpace($message)) { $message = 'registry_backup_failed' }
            throw $message
        }
        $stopResult = & $Operations.StopTermService $StopTimeoutSeconds
        [void]$steps.Add('stop')
        if ($stopResult.State -eq 'Stopped' -or $stopResult.State -eq 'StopPending' -or $stopResult.State -eq 'StopPendingKill') {
            $needRecovery = $true
        } else {
            $stopFailed = $true
            $needRecovery = $true
        }
        if (-not $stopFailed) {
            try {
                $deleteOk = [bool](& $Operations.RemoveGracePeriodKey)
                [void]$steps.Add('remove')
            } catch {
                $deleteOk = $false
                $deleteError = $_.Exception.Message
                [void]$steps.Add('remove-failed')
            }
            if ($stopResult.State -eq 'StopPending') {
                try {
                    [void](& $Operations.ForceTerminateTermService)
                    $result.ForcedStop = $true
                    [void]$steps.Add('force')
                } catch {
                    $forceError = $_.Exception.Message
                    [void]$steps.Add('force-failed')
                }
                $needRecovery = $true
            }
        }
        if ($needRecovery) {
            try {
                $startResult = & $Operations.StartTermService
                [void]$steps.Add('start')
                if ($null -eq $startResult -or -not [bool]$startResult.Running) {
                    $startError = 'service_not_running_after_start'
                } elseif ($startResult.PSObject.Properties.Name -contains 'DependentsRestored' -and -not [bool]$startResult.DependentsRestored) {
                    $dependentError = 'dependent_service_not_running'
                }
            } catch {
                $startError = $_.Exception.Message
                if ([string]::IsNullOrWhiteSpace($startError)) { $startError = 'service_not_running_after_start' }
            }
        }
        if ($stopFailed) { throw 'service_stop_failed' }
        if ($null -ne $startError) { throw $startError }
        if ($null -ne $dependentError) { throw $dependentError }
        if ($null -ne $forceError) { throw $forceError }

        $after = & $Operations.GetStatus 'after'
        $valueFresh = ($after.ValueExists -and ((-not $before.ValueExists) -or ($after.ValueSha256 -ne $before.ValueSha256)))
        $daysOk = ($null -ne $after.GraceDays -and $after.GraceDays -ge 110 -and $after.GraceDays -le 120)
        $needsRetry = ((-not $deleteOk) -or ($null -ne $deleteError) -or (-not $valueFresh) -or (-not $daysOk))
        if ($after.ServiceState -ne 'Running') { throw 'service_not_running_after_start' }

        if ($needsRetry) {
            [void]$steps.Add('retry')
            $deleteOk = $false
            $deleteError = $null
            try {
                $deleteOk = [bool](& $Operations.RemoveGracePeriodKey)
                [void]$steps.Add('retry-remove')
            } catch {
                $deleteOk = $false
                $deleteError = $_.Exception.Message
                [void]$steps.Add('retry-remove-failed')
            }
            if (-not $deleteOk) {
                if ($deleteError) { throw $deleteError }
                throw 'grace_key_delete_failed'
            }
            $stop2 = & $Operations.StopTermService $StopTimeoutSeconds
            [void]$steps.Add('retry-stop')
            if ($stop2.State -eq 'StopPending') {
                try {
                    [void](& $Operations.ForceTerminateTermService)
                    $result.ForcedStop = $true
                    [void]$steps.Add('retry-force')
                } catch {
                    throw $_.Exception.Message
                }
            } elseif ($stop2.State -ne 'Stopped') {
                try { [void](& $Operations.StartTermService) } catch { }
                throw 'service_stop_failed'
            }
            $start2 = & $Operations.StartTermService
            [void]$steps.Add('retry-start')
            if ($null -eq $start2 -or -not [bool]$start2.Running) { throw 'service_not_running_after_start' }
            if ($start2.PSObject.Properties.Name -contains 'DependentsRestored' -and -not [bool]$start2.DependentsRestored) { throw 'dependent_service_not_running' }
            $after = & $Operations.GetStatus 'after'
        }

        $result.AfterDays = $after.GraceDays
        if ($after.ServiceState -ne 'Running') { throw 'service_not_running_after_start' }
        if (-not $deleteOk) {
            if ($deleteError) { throw $deleteError }
            throw 'grace_key_delete_failed'
        }
        if (-not $after.ValueExists) { throw 'grace_value_missing' }
        if ($before.ValueExists -and $after.ValueSha256 -eq $before.ValueSha256) { throw 'grace_value_unchanged' }
        if ($null -eq $after.GraceDays -or $after.GraceDays -lt 110 -or $after.GraceDays -gt 120) { throw 'grace_days_not_reset' }
        $result.Success = $true
        $result.Error = $null
    } catch {
        $result.Success = $false
        $message = $_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($message)) { $message = 'unknown_error' }
        $result.Error = $message
    }
    $result.Steps = @($steps.ToArray())
    $result.CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
    return $result
}
function Write-ResetResultFiles {
    param(
        [string]$DataDirectory,
        [int]$Retain,
        $Result
    )
    $logDir = Join-Path $DataDirectory 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $logPath = Join-Path $logDir ('reset-' + $stamp + '.log')
    $json = $Result | ConvertTo-Json -Depth 6
    $lines = @(
        'RDS Grace Period Reset',
        ('Timestamp: ' + (Get-Date).ToString('o')),
        ('Success: ' + [string]$Result.Success),
        ('BeforeDays: ' + [string]$Result.BeforeDays),
        ('AfterDays: ' + [string]$Result.AfterDays),
        ('ForcedStop: ' + [string]$Result.ForcedStop),
        ('Error: ' + [string]$Result.Error),
        ('BackupPath: ' + [string]$Result.BackupPath),
        ('Steps: ' + ($Result.Steps -join ',')),
        '',
        $json
    )
    [IO.File]::WriteAllLines($logPath, [string[]]$lines, [Text.Encoding]::UTF8)
    [IO.File]::WriteAllText((Join-Path $DataDirectory 'last-result.json'), $json + "`r`n", [Text.Encoding]::UTF8)
    Remove-OldFiles -Directory $logDir -Pattern 'reset-*.log' -Keep $Retain
    Remove-OldFiles -Directory (Join-Path $DataDirectory 'backups') -Pattern 'RCM-*.reg' -Keep $Retain
}

function Invoke-RdsGraceReset {
    param(
        [string]$DataDirectory,
        [int]$Retain,
        [int]$StopTimeoutSeconds,
        [int]$StartTimeoutSeconds,
        [switch]$Quiet
    )
    if (-not (Test-IsSystem)) { throw 'system_required' }
    $DataDirectory = Normalize-DirectoryPath $DataDirectory
    $logDir = Join-Path $DataDirectory 'logs'
    $backupDir = Join-Path $DataDirectory 'backups'
    foreach ($dir in @($logDir, $backupDir)) {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
    $ops = New-ProductionOperations -StartTimeout $StartTimeoutSeconds
    $result = Invoke-ResetWorkflow -Operations $ops -BackupDirectory $backupDir -Retain $Retain -StopTimeoutSeconds $StopTimeoutSeconds
    try { Write-ResetResultFiles -DataDirectory $DataDirectory -Retain $Retain -Result $result } catch { try { [Console]::Error.WriteLine('WARNING: result log write failed: ' + $_.Exception.Message) } catch { } }
    if (-not $Quiet) {
        Write-Output ('RDS grace reset: ' + $(if ($result.Success) { 'SUCCESS' } else { 'FAILED' }))
        Write-Output ('Before days: ' + [string]$result.BeforeDays + '; After days: ' + [string]$result.AfterDays)
        if ($result.ForcedStop) { Write-Output 'TermService required forced termination and recovery.' }
        if ($result.Error) { Write-Output ('Error: ' + $result.Error) }
    }
    return $result
}

function Invoke-SelfElevatedReset {
    param(
        [string]$DataDirectory,
        [int]$Retain,
        [int]$StopTimeoutSeconds,
        [int]$StartTimeoutSeconds
    )
    if (-not (Test-IsElevatedAdmin)) { throw 'administrator_required' }
    $DataDirectory = Normalize-DirectoryPath $DataDirectory
    $oneShotName = 'RDS-Grace-Reset-Oneshot-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $resultPath = Join-Path $DataDirectory ('oneshot-' + [guid]::NewGuid().ToString('N') + '.json')
    if (-not (Test-Path -LiteralPath $DataDirectory)) { New-Item -ItemType Directory -Path $DataDirectory -Force | Out-Null }
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Action Reset -DataDirectory "' + $DataDirectory + '" -Retain ' + $Retain + ' -StopTimeoutSeconds ' + $StopTimeoutSeconds + ' -StartTimeoutSeconds ' + $StartTimeoutSeconds + ' -Quiet -ResultFile "' + $resultPath + '"'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg -WorkingDirectory $DataDirectory
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $registered = $false
    try {
        Register-ScheduledTask -TaskName $oneShotName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        $registered = $true
        $startedLocal = Get-Date
        Start-ScheduledTask -TaskName $oneShotName
        Start-Sleep -Milliseconds 600
        $deadline = (Get-Date).AddSeconds(180)
        $completed = $false
        do {
            Start-Sleep -Milliseconds 500
            $task = Get-ScheduledTask -TaskName $oneShotName -ErrorAction SilentlyContinue
            $info = Get-ScheduledTaskInfo -TaskName $oneShotName -ErrorAction SilentlyContinue
            if ($null -eq $task -or $null -eq $info) { break }
            $runStarted = ($info.LastRunTime -ge $startedLocal.AddSeconds(-2))
            $notRunning = ($task.State -ne 'Running' -and $task.State -ne 'Queued')
            $finishedCode = ($info.LastTaskResult -ne 267009 -and $info.LastTaskResult -ne 267011)
            if ($runStarted -and $notRunning -and $finishedCode) {
                $completed = $true
                break
            }
        } while ((Get-Date) -lt $deadline)
        if ($completed) {
            $fileDeadline = (Get-Date).AddSeconds(5)
            while (-not (Test-Path -LiteralPath $resultPath) -and (Get-Date) -lt $fileDeadline) {
                Start-Sleep -Milliseconds 200
            }
        }
        if (Test-Path -LiteralPath $resultPath) {
            $text = [IO.File]::ReadAllText($resultPath, [Text.Encoding]::UTF8)
            return ($text | ConvertFrom-Json)
        }
        return [pscustomobject]@{ Success = $false; Error = 'oneshot_result_missing'; BeforeDays = $null; AfterDays = $null; ForcedStop = $false; Steps = @() }
    } finally {
        if ($registered) { Unregister-ScheduledTask -TaskName $oneShotName -Confirm:$false -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $resultPath) { Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue }
    }
}
function Get-RdsGraceTaskStatus {
    param([string]$TaskName)
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $task) {
        return [pscustomobject]@{ Exists = $false; TaskName = $TaskName }
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    $triggerTexts = @($task.Triggers | ForEach-Object { $_.CimClass.CimClassName })
    return [pscustomobject]@{
        Exists = $true
        TaskName = $TaskName
        State = $task.State.ToString()
        UserId = $task.Principal.UserId
        RunLevel = $task.Principal.RunLevel.ToString()
        Action = ($task.Actions | ForEach-Object { $_.Execute + ' ' + $_.Arguments }) -join '; '
        Triggers = $triggerTexts
        LastRunTime = if ($info) { $info.LastRunTime.ToString('o') } else { $null }
        LastTaskResult = if ($info) { [int]$info.LastTaskResult } else { $null }
        NextRunTime = if ($info) { $info.NextRunTime.ToString('o') } else { $null }
    }
}

function Install-RdsGraceTask {
    param(
        [string]$TaskName,
        [int]$IntervalDays,
        [string]$StartTime,
        [string]$DataDirectory,
        [int]$Retain,
        [int]$StopTimeoutSeconds,
        [int]$StartTimeoutSeconds
    )
    if (-not (Test-IsElevatedAdmin)) { throw 'administrator_required' }
    $DataDirectory = Normalize-DirectoryPath $DataDirectory
    $scriptPath = Join-Path $DataDirectory 'RDS_Grace_Reset.ps1'
    if (-not (Test-Path -LiteralPath $scriptPath)) { throw 'installed_script_missing' }
    Protect-DataDirectory -Path $DataDirectory
    foreach ($dir in @((Join-Path $DataDirectory 'logs'), (Join-Path $DataDirectory 'backups'))) {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '" -Action Reset -DataDirectory "' + $DataDirectory + '" -Retain ' + $Retain + ' -StopTimeoutSeconds ' + $StopTimeoutSeconds + ' -StartTimeoutSeconds ' + $StartTimeoutSeconds + ' -Quiet'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg -WorkingDirectory $DataDirectory
    $nextDate = (Get-Date).Date.AddDays($IntervalDays)
    $parts = $StartTime.Split(':')
    $startDate = $nextDate.AddHours([int]$parts[0]).AddMinutes([int]$parts[1])
    $trigger = New-ScheduledTaskTrigger -Daily -DaysInterval $IntervalDays -At $startDate
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Reset Windows Server RDS grace period safely' -Force | Out-Null
    return Get-RdsGraceTaskStatus -TaskName $TaskName
}

function Uninstall-RdsGraceTask {
    param([string]$TaskName)
    if (-not (Test-IsElevatedAdmin)) { throw 'administrator_required' }
    $names = @($TaskName) + $script:LegacyTaskNames
    $removed = @()
    foreach ($name in ($names | Select-Object -Unique)) {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if ($null -ne $task) {
            Unregister-ScheduledTask -TaskName $name -Confirm:$false
            $removed += $name
        }
    }
    return [pscustomobject]@{ Removed = $removed; Remaining = @($removed | ForEach-Object { if (Get-ScheduledTask -TaskName $_ -ErrorAction SilentlyContinue) { $_ } }) }
}

function Invoke-CheckAction {
    param([switch]$Quiet)
    $snap = Get-GracePeriodSnapshot
    $services = [ordered]@{}
    foreach ($name in @('TermService', 'UmRdpService', 'SessionEnv')) {
        $services[$name] = Get-ServiceStateText $name
    }
    $output = [pscustomobject]@{
        ComputerName = $env:COMPUTERNAME
        Timestamp = (Get-Date).ToUniversalTime().ToString('o')
        RunAsSystem = (Test-IsSystem)
        ElevatedAdmin = (Test-IsElevatedAdmin)
        RdsGraceDays = $snap.GraceDays
        GracePeriodValueExists = $snap.ValueExists
        GracePeriodValueName = $snap.ValueName
        GracePeriodValueBytes = $snap.ValueBytes
        GracePeriodValueSha256 = $snap.ValueSha256
        Services = [pscustomobject]$services
    }
    if ($Quiet) {
        Write-Output ($output | ConvertTo-Json -Depth 4 -Compress)
    } else {
        Write-Output ('Computer: ' + $output.ComputerName)
        Write-Output ('RDS grace days: ' + [string]$output.RdsGraceDays)
        Write-Output ('GracePeriod value present: ' + [string]$output.GracePeriodValueExists)
        if ($output.GracePeriodValueExists) {
            Write-Output ('GracePeriod value: ' + $output.GracePeriodValueName + ' (' + $output.GracePeriodValueBytes + ' bytes, sha256 ' + $output.GracePeriodValueSha256 + ')')
        }
        Write-Output ('TermService: ' + $services['TermService'])
        Write-Output ('UmRdpService: ' + $services['UmRdpService'])
        Write-Output ('SessionEnv: ' + $services['SessionEnv'])
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = 0
    try {
        $DataDirectory = Normalize-DirectoryPath $DataDirectory
        switch ($Action) {
            'Check' { Invoke-CheckAction -Quiet:$Quiet }
            'Reset' {
                if (Test-IsSystem) {
                    $result = Invoke-RdsGraceReset -DataDirectory $DataDirectory -Retain $Retain -StopTimeoutSeconds $StopTimeoutSeconds -StartTimeoutSeconds $StartTimeoutSeconds -Quiet:$Quiet
                } else {
                    $result = Invoke-SelfElevatedReset -DataDirectory $DataDirectory -Retain $Retain -StopTimeoutSeconds $StopTimeoutSeconds -StartTimeoutSeconds $StartTimeoutSeconds
                    if (-not $Quiet) {
                        Write-Output ('RDS grace reset: ' + $(if ($result.Success) { 'SUCCESS' } else { 'FAILED' }))
                        Write-Output ('Before days: ' + [string]$result.BeforeDays + '; After days: ' + [string]$result.AfterDays)
                        if ($result.Error) { Write-Output ('Error: ' + $result.Error) }
                    }
                }
                if ($ResultFile) {
                    $json = $result | ConvertTo-Json -Depth 6
                    $parent = Split-Path -Parent $ResultFile
                    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                    [IO.File]::WriteAllText($ResultFile, $json, [Text.Encoding]::UTF8)
                }
                if (-not $result.Success) { $exitCode = 1 }
            }
            'InstallTask' {
                $info = Install-RdsGraceTask -TaskName $TaskName -IntervalDays $IntervalDays -StartTime $StartTime -DataDirectory $DataDirectory -Retain $Retain -StopTimeoutSeconds $StopTimeoutSeconds -StartTimeoutSeconds $StartTimeoutSeconds
                if ($Quiet) { Write-Output ($info | ConvertTo-Json -Depth 4 -Compress) } else { Write-Output ('Installed task: ' + $info.TaskName + '; state=' + $info.State + '; next=' + [string]$info.NextRunTime) }
            }
            'UninstallTask' {
                $info = Uninstall-RdsGraceTask -TaskName $TaskName
                if ($Quiet) { Write-Output ($info | ConvertTo-Json -Depth 4 -Compress) } else { Write-Output ('Removed tasks: ' + ($info.Removed -join ', ')) }
            }
            'TaskStatus' {
                $info = Get-RdsGraceTaskStatus -TaskName $TaskName
                if ($Quiet) { Write-Output ($info | ConvertTo-Json -Depth 4 -Compress) } else { Write-Output ($info | Format-List | Out-String) }
            }
        }
    } catch {
        $message = $_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($message)) { $message = 'unknown_error' }
        if ($Quiet) { Write-Output ((@{ Success = $false; Error = $message; Action = $Action } | ConvertTo-Json -Compress)) }
        else { Write-Error ('ERROR: ' + $message) }
        $exitCode = 1
    }
    exit $exitCode
}
