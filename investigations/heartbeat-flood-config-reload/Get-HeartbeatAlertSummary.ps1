<#
  Summarizes Health Service Heartbeat Failure alerts: when they fired, which objects went
  first, and which management server or gateway the affected agents report to.
  READ-ONLY. Run on a management server (OperationsManager module).

  Answers:
    - Exactly when does the flood start each day? (per-minute counts)
    - Did a management server drop first, or its agents? (first N alerts)
    - Is it one management server's agents, or every server's? (grouped by primary MS)

  Examples:
    .\Get-HeartbeatAlertSummary.ps1                                  # last 2 days
    .\Get-HeartbeatAlertSummary.ps1 -Since '2026-12-09 08:00' -Until '2026-12-09 08:30'
    .\Get-HeartbeatAlertSummary.ps1 -First 25

  Output (C:\Temp\SCOMDiag\HeartbeatAlerts_<time>\):
    Alerts.csv        every matching alert, local times
    ByMinute.txt      alert count per minute
    FirstAlerts.txt   the first -First alerts in the window
    ByPrimaryMS.txt   affected objects grouped by primary management server
#>
param(
    [datetime]$Since = (Get-Date).AddDays(-2),
    [datetime]$Until = (Get-Date),
    [int]$First = 15,
    [string]$AlertName = 'Health Service Heartbeat Failure',
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
Import-Module OperationsManager -ErrorAction Stop
$out = Join-Path $OutRoot ('HeartbeatAlerts_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null

Write-Host "Reading '$AlertName' alerts from $Since to $Until..."
$alerts = @(Get-SCOMAlert -Criteria "Name = '$AlertName'" |
    Where-Object { $t = $_.TimeRaised.ToLocalTime(); $t -ge $Since -and $t -le $Until } |
    Sort-Object TimeRaised)
if ($alerts.Count -eq 0) { Write-Host 'No matching alerts.'; return }

$rows = @(foreach ($a in $alerts) {
    [pscustomobject]@{
        Raised          = $a.TimeRaised.ToLocalTime()
        Resolved        = if ($a.TimeResolved) { $a.TimeResolved.ToLocalTime() } else { $null }
        Object          = $a.MonitoringObjectDisplayName
        ResolutionState = $a.ResolutionState
        RepeatCount     = $a.RepeatCount
    }
})
$rows | Export-Csv (Join-Path $out 'Alerts.csv') -NoTypeInformation

# ---- Per minute ----
$byMinute = $rows | Group-Object { $_.Raised.ToString('yyyy-MM-dd HH:mm') } |
    Sort-Object Name | Select-Object @{n='Minute';e={$_.Name}}, Count
$byMinute | Format-Table -AutoSize | Out-File (Join-Path $out 'ByMinute.txt') -Width 300

# ---- First alerts ----
$firstRows = $rows | Select-Object -First $First |
    Select-Object @{n='Raised';e={$_.Raised.ToString('yyyy-MM-dd HH:mm:ss')}},
                  @{n='Resolved';e={ if ($_.Resolved) { $_.Resolved.ToString('HH:mm:ss') } }},
                  Object
$firstRows | Format-Table -AutoSize | Out-File (Join-Path $out 'FirstAlerts.txt') -Width 300

# ---- Grouped by primary management server ----
$msNames = @(Get-SCOMManagementServer | ForEach-Object DisplayName)
$primary = @{}
foreach ($ag in Get-SCOMAgent) { $primary[$ag.DisplayName] = $ag.PrimaryManagementServerName }
$byMs = $rows | Select-Object -ExpandProperty Object -Unique | ForEach-Object {
    $p = if ($msNames -contains $_) { '(is a management server or gateway)' }
         elseif ($primary.ContainsKey($_)) { $primary[$_] }
         else { '(not found as an agent)' }
    [pscustomobject]@{ Object = $_; PrimaryMS = $p }
} | Group-Object PrimaryMS | Sort-Object Count -Descending |
    Select-Object Count, @{n='PrimaryMS';e={$_.Name}}
$byMs | Format-Table -AutoSize | Out-File (Join-Path $out 'ByPrimaryMS.txt') -Width 300

# ---- Console ----
Write-Host ''
Write-Host "Alerts: $($rows.Count)   First: $($rows[0].Raised)   Last: $($rows[-1].Raised)"
Write-Host ''
Write-Host "First $First alerts:"
$firstRows | Format-Table -AutoSize
Write-Host 'Busiest minutes:'
$byMinute | Sort-Object Count -Descending | Select-Object -First 10 | Format-Table -AutoSize
Write-Host 'Affected objects by primary management server:'
$byMs | Format-Table -AutoSize
Write-Host "Output: $out"
