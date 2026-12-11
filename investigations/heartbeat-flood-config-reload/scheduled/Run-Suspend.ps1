<#
  Scheduled-task wrapper: runs Suspend-AllNotifications.ps1 and appends the output to a log.
  CHANGES SCOM (turns notification subscriptions off). Registered by Register-NotificationWindow.ps1.

  Finds Suspend-AllNotifications.ps1 next to this file or one folder up, so it works both in the
  repo layout and with everything copied into one folder.

  Examples:
    .\Run-Suspend.ps1 -Keep 'CAD|911'
    .\Run-Suspend.ps1 -Only '^Test Subscription$'      # test on one subscription
#>
param(
    [string]$Keep,
    [string]$Only,
    [string]$ScriptDir,
    [string]$LogFile = 'C:\Temp\SCOMDiag\NotificationSuspend\ScheduledRuns.log'
)
if (-not $ScriptDir) {
    $ScriptDir = @($PSScriptRoot, (Split-Path $PSScriptRoot -Parent)) |
        Where-Object { Test-Path (Join-Path $_ 'Suspend-AllNotifications.ps1') } | Select-Object -First 1
}
New-Item -ItemType Directory -Path (Split-Path $LogFile -Parent) -Force | Out-Null
Start-Transcript -Path $LogFile -Append | Out-Null
try {
    Write-Host "===== Run-Suspend $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') as $env:USERDOMAIN\$env:USERNAME ====="
    if (-not $ScriptDir) { throw 'Suspend-AllNotifications.ps1 not found next to this script or one folder up (use -ScriptDir).' }
    $a = @{}
    if ($Keep) { $a.Keep = $Keep }
    if ($Only) { $a.Only = $Only }
    & (Join-Path $ScriptDir 'Suspend-AllNotifications.ps1') @a
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
} finally {
    Stop-Transcript | Out-Null
}
