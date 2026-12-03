<#
  Run on a management server in the NEW management group.
  Recreates maintenance schedules from C:\Temp\MaintSchedules_Export.csv as DISABLED PLACEHOLDERS:
    - correct name, targets (matched by class + display name), duration, recursive setting, reason, comments
    - one-time schedule, disabled, start date set in the future so it can never run
  Owners open the schedule in the console, set the real time/recurrence, and enable it.
  Skips schedules that already exist by name, and schedules where no target was found on the new MG.

  Examples:
    .\Import-MaintSchedules.ps1 -DryRun
    .\Import-MaintSchedules.ps1 -Only 'File server patching'
    .\Import-MaintSchedules.ps1
#>
param(
    [string]$CsvPath = 'C:\Temp\MaintSchedules_Export.csv',
    [switch]$DryRun,
    [string]$Only
)
Import-Module OperationsManager -ErrorAction Stop

$rows = Import-Csv $CsvPath
if ($Only) { $rows = $rows | Where-Object { $_.Name -eq $Only } }
$existing = @(Get-SCOMMaintenanceScheduleList | ForEach-Object { $_.ScheduleName })
$start = (Get-Date).Date.AddYears(1)
$classCache = @{}
$out = @()

foreach ($row in $rows) {
    if ($existing -contains $row.Name) { $out += $row.Name + ' -- SKIP: already exists'; continue }

    $ids = @(); $missing = @()
    foreach ($t in ($row.Targets -split '\|' | Where-Object { $_ })) {
        $cls, $dn = $t -split '::', 2
        if ($cls -eq 'UNRESOLVED') { $missing += $t; continue }
        if (-not $classCache.ContainsKey($cls)) {
            $c = Get-SCOMClass -Name $cls -ErrorAction SilentlyContinue
            $classCache[$cls] = $(if ($c) { @(Get-SCOMClassInstance -Class $c) } else { @() })
        }
        $hit = $classCache[$cls] | Where-Object { $_.DisplayName -eq $dn } | Select-Object -First 1
        if ($hit) { $ids += $hit.Id } else { $missing += $t }
    }

    $note = ''
    if ($missing) { $note = ' [not found on new MG: ' + ($missing -join ', ') + ']' }
    if (-not $ids) { $out += $row.Name + ' -- SKIP: no targets found' + $note; continue }

    $dur = 60; if ($row.Duration -match '^\d+$' -and [int]$row.Duration -gt 0) { $dur = [int]$row.Duration }
    $cmt = 'Migrated from old management group - placeholder. Set the schedule and recurrence, then enable.'
    if ($row.Comments) { $cmt = $cmt + ' Original: ' + $row.Comments }

    $p = @{
        Name                 = $row.Name
        Recursive            = ($row.Recursive -eq 'True')
        Enabled              = $false
        MonitoringObjects    = [guid[]]$ids
        ActiveStartTime      = $start
        Duration             = $dur
        ReasonCode           = $(if ($row.ReasonCode) { $row.ReasonCode } else { 'PlannedOther' })
        Comments             = $cmt
        FreqType             = 1
        FreqInterval         = 0
        FreqRecurrenceFactor = 0
        FreqRelativeInterval = 0
        ErrorAction          = 'Stop'
    }

    if ($DryRun) { $out += $row.Name + ' -- DRYRUN: would create placeholder, ' + $ids.Count + ' targets, ' + $dur + ' min' + $note; continue }
    try {
        New-SCOMMaintenanceSchedule @p | Out-Null
        $out += $row.Name + ' -- CREATED (disabled placeholder), ' + $ids.Count + ' targets' + $note
    } catch { $out += $row.Name + ' -- ERROR: ' + $_.Exception.Message + $note }
}

$mode = 'LIVE'; if ($DryRun) { $mode = 'DRYRUN' }
$log = 'C:\Temp\ImportMaintSchedules_' + $mode + '_' + (Get-Date -Format HHmm) + '.txt'
$out | Out-File $log
Write-Host ('Log: ' + $log)
notepad $log
