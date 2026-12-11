<#
  Scheduled-task wrapper: runs Resume-AllNotifications.ps1 and appends the output to a log.
  CHANGES SCOM (turns notification subscriptions back on). Registered by Register-NotificationWindow.ps1.
  Safe to run more than once: with nothing saved to resume it only logs "nothing to resume".
#>
param(
    [string]$ScriptDir,
    [string]$LogFile = 'C:\Temp\SCOMDiag\NotificationSuspend\ScheduledRuns.log'
)
if (-not $ScriptDir) {
    $ScriptDir = @($PSScriptRoot, (Split-Path $PSScriptRoot -Parent)) |
        Where-Object { Test-Path (Join-Path $_ 'Resume-AllNotifications.ps1') } | Select-Object -First 1
}
New-Item -ItemType Directory -Path (Split-Path $LogFile -Parent) -Force | Out-Null
Start-Transcript -Path $LogFile -Append | Out-Null
try {
    Write-Host "===== Run-Resume $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') as $env:USERDOMAIN\$env:USERNAME ====="
    if (-not $ScriptDir) { throw 'Resume-AllNotifications.ps1 not found next to this script or one folder up (use -ScriptDir).' }
    & (Join-Path $ScriptDir 'Resume-AllNotifications.ps1')
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
} finally {
    Stop-Transcript | Out-Null
}
