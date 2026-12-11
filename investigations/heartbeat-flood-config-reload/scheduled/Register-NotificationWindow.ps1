<#
  Registers one-time Windows scheduled tasks that mute SCOM notifications for a morning window on
  the days you list, turn them back on (with retries), and capture the morning's evidence.
  CHANGES THIS SERVER (creates scheduled tasks). The tasks it creates change SCOM when they run.
  Run elevated on a management server. Use -DryRun first.

  Tasks created (all one-time triggers, one per listed day):
    SCOM-NotifWindow-Suspend   at -SuspendAt     runs Run-Suspend.ps1 [-Keep]
    SCOM-NotifWindow-Resume    at each -ResumeAt runs Run-Resume.ps1 (extra runs are harmless:
                                                  nothing saved = "nothing to resume")
    SCOM-NotifWindow-Capture   at -CaptureAt     runs Run-Capture.ps1 (skip with -NoCapture)

  The tasks run as -Credential, which must be in the SCOM Operations Manager Administrators role
  (Local System usually isn't). The password is stored with the task: if it changes before the
  last listed day, the tasks fail.

  Examples:
    .\Register-NotificationWindow.ps1 -Days 2026-12-12,2026-12-13 -Keep 'CAD|911' -DryRun
    .\Register-NotificationWindow.ps1 -Days 2026-12-12,2026-12-13,2026-12-14 -Keep 'CAD|911'
    .\Register-NotificationWindow.ps1 -Days 2026-12-15 -SuspendAt 07:45 -ResumeAt 09:15,09:40,12:00
    .\Register-NotificationWindow.ps1 -Unregister          # remove all three tasks
    .\Register-NotificationWindow.ps1 -Show                # list the tasks and their next run times
#>
param(
    [string[]]$Days,
    [string]$SuspendAt = '07:50',
    [string[]]$ResumeAt = @('09:00', '09:20', '12:00'),
    [string]$CaptureAt = '09:35',
    [string]$CaptureWindowStart = '07:30',
    [int]$CaptureMinutes = 120,
    [string]$Keep,
    [switch]$NoCapture,
    [pscredential]$Credential,
    [string]$WrapperDir = $PSScriptRoot,
    [switch]$Unregister,
    [switch]$Show,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$prefix = 'SCOM-NotifWindow-'

if ($Show -or $Unregister) {
    $tasks = @(Get-ScheduledTask -TaskName "$prefix*" -ErrorAction SilentlyContinue)
    if (-not $tasks) { Write-Host 'No SCOM-NotifWindow tasks found.'; return }
    $tasks | ForEach-Object {
        $i = $_ | Get-ScheduledTaskInfo
        [pscustomobject]@{ Task = $_.TaskName; State = $_.State; RunAs = $_.Principal.UserId
                           LastRun = $i.LastRunTime; LastResult = $i.LastTaskResult; NextRun = $i.NextRunTime }
    } | Format-Table -AutoSize
    if ($Unregister) {
        if ($DryRun) { Write-Host 'DRY RUN - would remove the tasks above.' -ForegroundColor Yellow; return }
        $tasks | Unregister-ScheduledTask -Confirm:$false
        Write-Host "Removed $($tasks.Count) task(s)." -ForegroundColor Green
        $cur = 'C:\Temp\SCOMDiag\NotificationSuspend\Current.csv'
        if (Test-Path $cur) { Write-Host "WARNING: $cur exists - notifications may still be suspended. Run Resume-AllNotifications.ps1." -ForegroundColor Red }
    }
    return
}

if (-not $Days) { throw 'Give -Days (e.g. -Days 2026-12-12,2026-12-13), or -Show / -Unregister.' }

# ---- Checks ----
$wrappers = 'Run-Suspend.ps1', 'Run-Resume.ps1', 'Run-Capture.ps1'
foreach ($w in $wrappers) {
    if (-not (Test-Path (Join-Path $WrapperDir $w))) { throw "$w not found in $WrapperDir (use -WrapperDir)." }
}
$need = 'Suspend-AllNotifications.ps1', 'Resume-AllNotifications.ps1'
if (-not $NoCapture) { $need += 'Get-ProcessLaunches.ps1', 'Get-MSEventWindow.ps1', 'Get-HeartbeatAlertSummary.ps1', 'Get-ConfigReloadTimeline.ps1' }
$scriptDir = @($WrapperDir, (Split-Path $WrapperDir -Parent)) |
    Where-Object { Test-Path (Join-Path $_ 'Suspend-AllNotifications.ps1') } | Select-Object -First 1
if (-not $scriptDir) { throw 'Suspend-AllNotifications.ps1 not found next to the wrappers or one folder up.' }
$missing = @($need | Where-Object { -not (Test-Path (Join-Path $scriptDir $_)) })
if ($missing) { throw "Missing in ${scriptDir}: $($missing -join ', ')" }

$dates = foreach ($d in $Days) { [datetime]::ParseExact($d, 'yyyy-MM-dd', $null) }
function At([datetime]$day, [string]$hhmm) { [datetime]::ParseExact($day.ToString('yyyy-MM-dd') + ' ' + $hhmm, 'yyyy-MM-dd HH:mm', $null) }

$plan = foreach ($day in $dates) {
    [pscustomobject]@{ Day = $day.ToString('ddd yyyy-MM-dd'); Task = 'Suspend'; At = (At $day $SuspendAt) }
    foreach ($r in $ResumeAt) { [pscustomobject]@{ Day = $day.ToString('ddd yyyy-MM-dd'); Task = 'Resume'; At = (At $day $r) } }
    if (-not $NoCapture) { [pscustomobject]@{ Day = $day.ToString('ddd yyyy-MM-dd'); Task = 'Capture'; At = (At $day $CaptureAt) } }
}
$past = @($plan | Where-Object { $_.At -le (Get-Date) })
if ($past) { throw "These times are already past: $(($past | ForEach-Object { $_.At.ToString('yyyy-MM-dd HH:mm') }) -join ', ')" }
$firstResume = ($ResumeAt | ForEach-Object { [timespan]$_ } | Sort-Object | Select-Object -First 1)
if ($firstResume -le [timespan]$SuspendAt) { throw "The first -ResumeAt ($firstResume) must be after -SuspendAt ($SuspendAt)." }

Write-Host 'Schedule:' -ForegroundColor Cyan
$plan | Sort-Object At | Format-Table Day, @{n='Time';e={$_.At.ToString('HH:mm')}}, Task -AutoSize
Write-Host ("Keep running: {0}" -f $(if ($Keep) { $Keep } else { '(nothing - every enabled subscription is muted)' }))
Write-Host "Scripts: $scriptDir   Wrappers: $WrapperDir"

if (Get-ScheduledTask -TaskName "$prefix*" -ErrorAction SilentlyContinue) {
    Write-Host 'Existing SCOM-NotifWindow tasks will be replaced.' -ForegroundColor Yellow
}
if ($DryRun) { Write-Host 'DRY RUN - no tasks created.' -ForegroundColor Yellow; return }

if (-not $Credential) { $Credential = Get-Credential -Message 'Account in the SCOM Operations Manager Administrators role (the tasks run as this account)' }
$user = $Credential.UserName
$pw = $Credential.GetNetworkCredential().Password

function Act([string]$file, [string]$extra) {
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $WrapperDir $file)`" -ScriptDir `"$scriptDir`" $extra".Trim()
    New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argLine
}
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
$keepArg = if ($Keep) { "-Keep `"$Keep`"" } else { '' }

$defs = @(
    @{ Name = 'Suspend'; Action = (Act 'Run-Suspend.ps1' $keepArg); Triggers = @($plan | Where-Object Task -eq 'Suspend') },
    @{ Name = 'Resume';  Action = (Act 'Run-Resume.ps1' '');        Triggers = @($plan | Where-Object Task -eq 'Resume') }
)
if (-not $NoCapture) {
    $defs += @{ Name = 'Capture'; Action = (Act 'Run-Capture.ps1' "-WindowStart $CaptureWindowStart -Minutes $CaptureMinutes")
                Triggers = @($plan | Where-Object Task -eq 'Capture') }
}

foreach ($def in $defs) {
    $name = $prefix + $def.Name
    $trig = @($def.Triggers | ForEach-Object { New-ScheduledTaskTrigger -Once -At $_.At })
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    Register-ScheduledTask -TaskName $name -Action $def.Action -Trigger $trig -Settings $settings `
        -User $user -Password $pw -RunLevel Highest | Out-Null
    Write-Host "Registered $name ($($trig.Count) run(s))" -ForegroundColor Green
}
Write-Host ''
Write-Host 'Check with: .\Register-NotificationWindow.ps1 -Show'
Write-Host 'Logs: C:\Temp\SCOMDiag\NotificationSuspend\ScheduledRuns.log and C:\Temp\SCOMDiag\ScheduledCapture.log'
