<#
  Run on a management server in the OLD management group. Read-only.
  Exports every maintenance schedule with full settings, and translates target
  object GUIDs to ClassName::DisplayName (GUIDs differ between management groups).
  Output: C:\Temp\MaintSchedules_Export.csv
#>
Import-Module OperationsManager -ErrorAction Stop
New-Item -ItemType Directory -Path C:\Temp -Force | Out-Null

$list = @(Get-SCOMMaintenanceScheduleList)
Write-Host ('Schedules found: ' + $list.Count)

# Raw dump of the first schedule, for reference if a property name differs
if ($list) { Get-SCOMMaintenanceSchedule -ID $list[0].ScheduleId | Format-List * | Out-File C:\Temp\MaintSchedule_Sample.txt }

$rows = foreach ($l in $list) {
    $s = Get-SCOMMaintenanceSchedule -ID $l.ScheduleId -ErrorAction SilentlyContinue
    if (-not $s) { Write-Warning ('Could not read schedule: ' + $l.ScheduleName); continue }
    $targets = @()
    foreach ($id in @($s.MonitoringObjects | Where-Object { $_ })) {
        $inst = Get-SCOMClassInstance -Id $id -ErrorAction SilentlyContinue
        if ($inst) {
            $cls = $inst.GetLeastDerivedNonAbstractClass().Name
            $targets += $cls + '::' + $inst.DisplayName
        } else { $targets += 'UNRESOLVED::' + $id }
    }
    [pscustomobject]@{
        Name                 = $s.ScheduleName
        Enabled              = $s.IsEnabled
        Recursive            = $s.Recursive
        ActiveStartTime      = $s.ActiveStartTime.ToString('o')
        ActiveEndDate        = $(if ($s.ActiveEndDate) { $s.ActiveEndDate.ToString('o') } else { '' })
        Duration             = $s.Duration
        ReasonCode           = $s.ReasonCode
        Comments             = $s.Comments
        FreqType             = $s.FreqType
        FreqInterval         = $s.FreqInterval
        FreqRecurrenceFactor = $s.FreqRecurrenceFactor
        FreqRelativeInterval = $s.FreqRelativeInterval
        Targets              = ($targets -join '|')
    }
}

$rows | Export-Csv C:\Temp\MaintSchedules_Export.csv -NoTypeInformation
$rows | Select-Object Name, Enabled, FreqType, Duration, @{n='Targets';e={@($_.Targets -split '\|').Count}} | Format-Table -AutoSize
Write-Host 'Written: C:\Temp\MaintSchedules_Export.csv'
