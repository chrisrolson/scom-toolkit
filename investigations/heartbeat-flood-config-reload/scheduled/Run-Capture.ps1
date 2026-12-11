<#
  Scheduled-task wrapper: saves the morning's evidence before the logs roll over (the Security
  log may keep only hours; the Operations Manager log a couple of days).
  READ-ONLY. Registered by Register-NotificationWindow.ps1. Run on a management server.

  For today, from -WindowStart for -Minutes, it runs:
    Get-ProcessLaunches.ps1        process starts with RunAs (this server)
    Get-MSEventWindow.ps1          Operations Manager log + gaps (non-gateway management servers,
                                   or -Computers)
    Get-HeartbeatAlertSummary.ps1  heartbeat alerts in the window
    Get-ConfigReloadTimeline.ps1   reloads and pool events, last -Minutes/60 + 2 hours
  Each writes its usual dated folder under C:\Temp\SCOMDiag. Output is also appended to -LogFile.

  Examples:
    .\Run-Capture.ps1
    .\Run-Capture.ps1 -WindowStart '07:00' -Minutes 180 -Computers ms01.corp.contoso.com,ms02.corp.contoso.com
#>
param(
    [string]$WindowStart = '07:30',
    [int]$Minutes = 120,
    [string[]]$Computers,
    [string]$ScriptDir,
    [string]$LogFile = 'C:\Temp\SCOMDiag\ScheduledCapture.log'
)
if (-not $ScriptDir) {
    $ScriptDir = @($PSScriptRoot, (Split-Path $PSScriptRoot -Parent)) |
        Where-Object { Test-Path (Join-Path $_ 'Get-MSEventWindow.ps1') } | Select-Object -First 1
}
New-Item -ItemType Directory -Path (Split-Path $LogFile -Parent) -Force | Out-Null
Start-Transcript -Path $LogFile -Append | Out-Null
try {
    $start = [datetime]((Get-Date -Format 'yyyy-MM-dd') + ' ' + $WindowStart)
    $end = $start.AddMinutes($Minutes)
    Write-Host "===== Run-Capture $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') window $start to $end ====="
    if (-not $ScriptDir) { throw 'Collection scripts not found next to this script or one folder up (use -ScriptDir).' }

    $steps = @(
        @{ Name = 'Get-ProcessLaunches.ps1';       Args = @{ Start = $start; Minutes = $Minutes } },
        @{ Name = 'Get-MSEventWindow.ps1';         Args = @{ Start = $start; Minutes = $Minutes; LogNames = @('Operations Manager') } },
        @{ Name = 'Get-HeartbeatAlertSummary.ps1'; Args = @{ Since = $start; Until = $end } },
        @{ Name = 'Get-ConfigReloadTimeline.ps1';  Args = @{ Hours = [math]::Ceiling($Minutes / 60) + 2 } }
    )
    if ($Computers) { $steps[1].Args.Computers = $Computers }
    foreach ($s in $steps) {
        Write-Host "----- $($s.Name)"
        try { $a = $s.Args; & (Join-Path $ScriptDir $s.Name) @a | Out-Null }
        catch { Write-Host "ERROR in $($s.Name): $($_.Exception.Message)" }
    }
    Write-Host 'Capture finished. Results are in the dated folders under C:\Temp\SCOMDiag.'
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
} finally {
    Stop-Transcript | Out-Null
}
