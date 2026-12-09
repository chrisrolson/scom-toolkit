<#
  Finds scheduled and agent activity on one server during a time window: what else was
  running when the Health Service went quiet.
  READ-ONLY. Run elevated from any box with WinRM to the target server.

  Checks, all on the target server:
    1. Scheduled tasks that last ran in the window, or have a daily/weekly trigger whose
       time of day falls in it (catches a job that runs at the same clock time every day)
    2. ConfigMgr client logs (C:\Windows\CCM\Logs): lines logged in the window, per log.
       Busy InventoryAgent / DCMAgent / ScanAgent logs mean inventory, compliance or
       update scanning.
    3. Microsoft Defender operational events in the window (scan start/finish etc.)
    4. Security and management agent logs (Rapid7, iboss and any -AgentLogRoots you add):
       text logs modified since the window started that contain a timestamp inside it.
       Recognized formats: yyyy-MM-dd HH:mm, yyyy-MM-ddTHH:mm, yyyy/MM/dd HH:mm,
       MM/dd/yyyy HH:mm (24-hour, with or without a leading zero on the hour).

  CrowdStrike Falcon keeps no readable local log; check the host timeline and any
  scheduled scans in the Falcon console for the same window.

  Examples:
    .\Find-WindowActivity.ps1 -ComputerName ms01.corp.contoso.com -Start '2026-12-09 08:00'
    .\Find-WindowActivity.ps1 -ComputerName ms01 -Start '2026-12-08 08:00' -Minutes 20
    .\Find-WindowActivity.ps1 -ComputerName ms01 -Start '2026-12-09 08:00' -AgentLogRoots 'D:\Agents\Logs'

  Output (C:\Temp\SCOMDiag\WindowActivity_<server>_<yyyyMMdd_HHmm>\):
    ScheduledTasks.csv   tasks that ran in, or are scheduled into, the window
    ConfigMgrLogs.csv    ConfigMgr client logs with line counts in the window
    Defender.csv         Defender events in the window
    AgentLogs.csv        agent log files with matching lines, count and first/last match
    AgentLogLines.txt    the matching lines themselves (first -MaxLinesPerFile per file)
#>
param(
    [Parameter(Mandatory)][string]$ComputerName,
    [Parameter(Mandatory)][datetime]$Start,
    [int]$Minutes = 20,
    [string[]]$AgentLogRoots = @(
        'C:\Program Files\Rapid7', 'C:\ProgramData\Rapid7',
        'C:\Program Files\iboss', 'C:\Program Files (x86)\iboss', 'C:\ProgramData\iboss'),
    [int]$MaxLinesPerFile = 40,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
$end = $Start.AddMinutes($Minutes)
$short = ($ComputerName -split '\.')[0]
$out = Join-Path $OutRoot ('WindowActivity_' + $short + '_' + $Start.ToString('yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null
Write-Host "Checking $ComputerName from $Start to $end ..."

$result = Invoke-Command -ComputerName $ComputerName -ArgumentList $Start, $end, $AgentLogRoots, $MaxLinesPerFile -ScriptBlock {
    param($Start, $End, $Roots, $MaxLines)
    $ErrorActionPreference = 'SilentlyContinue'
    $startTod = $Start.TimeOfDay; $endTod = $End.TimeOfDay

    # ---- 1. Scheduled tasks ----
    $tasks = foreach ($t in Get-ScheduledTask | Where-Object State -ne 'Disabled') {
        $info = $t | Get-ScheduledTaskInfo
        $ranIn = $info.LastRunTime -and $info.LastRunTime -ge $Start -and $info.LastRunTime -le $End
        $trigIn = @()
        foreach ($tr in @($t.Triggers)) {
            if (-not $tr.StartBoundary) { continue }
            $sb = [datetime]$tr.StartBoundary
            $kind = $tr.CimClass.CimClassName
            $repeats = $tr.Repetition -and $tr.Repetition.Interval
            if (($kind -match 'Daily|Weekly|Monthly' -or $repeats) -and $sb.TimeOfDay -ge $startTod -and $sb.TimeOfDay -le $endTod) {
                $trigIn += ('{0} at {1:HH:mm:ss}{2}' -f ($kind -replace 'MSFT_Task|Trigger', ''), $sb,
                    $(if ($repeats) { ", repeats every $($tr.Repetition.Interval)" } else { '' }))
            }
        }
        if ($ranIn -or $trigIn) {
            [pscustomobject]@{
                Task        = $t.TaskPath + $t.TaskName
                LastRun     = $info.LastRunTime
                LastResult  = $info.LastTaskResult
                NextRun     = $info.NextRunTime
                TriggerInWindow = ($trigIn -join '; ')
                RunAs       = $t.Principal.UserId
                Action      = (@($t.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join ' | '
            }
        }
    }

    # ---- 2. ConfigMgr client logs ----
    $ccm = @()
    if (Test-Path 'C:\Windows\CCM\Logs') {
        $rx = [regex]'time="(\d{2}:\d{2}:\d{2})[^"]*" date="(\d{2}-\d{2}-\d{4})"'
        foreach ($f in Get-ChildItem 'C:\Windows\CCM\Logs' -Filter *.log | Where-Object LastWriteTime -ge $Start.Date) {
            $n = 0
            try {
                foreach ($line in [IO.File]::ReadLines($f.FullName)) {
                    $m = $rx.Match($line)
                    if ($m.Success) {
                        $ts = [datetime]::ParseExact("$($m.Groups[2].Value) $($m.Groups[1].Value)", 'MM-dd-yyyy HH:mm:ss', $null)
                        if ($ts -ge $Start -and $ts -le $End) { $n++ }
                    }
                }
            } catch { continue }   # locked file
            if ($n) { $ccm += [pscustomobject]@{ Log = $f.Name; LinesInWindow = $n; SizeKB = [math]::Round($f.Length / 1KB) } }
        }
    } else { $ccm = @([pscustomobject]@{ Log = '(no ConfigMgr client: C:\Windows\CCM\Logs not found)'; LinesInWindow = 0; SizeKB = 0 }) }

    # ---- 3. Defender ----
    $def = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Windows Defender/Operational'; StartTime = $Start; EndTime = $End } |
        ForEach-Object { [pscustomobject]@{ Time = $_.TimeCreated; Id = $_.Id; Message = (($_.Message -split "`r?`n") | Where-Object { $_ } | Select-Object -First 1) } }

    # ---- 4. Agent logs ----
    $stamps = New-Object System.Collections.Generic.List[string]
    for ($t = $Start; $t -le $End; $t = $t.AddMinutes(1)) {
        foreach ($fmt in 'yyyy-MM-dd HH:mm', "yyyy-MM-dd'T'HH:mm", 'yyyy/MM/dd HH:mm', 'MM/dd/yyyy HH:mm', 'MM/dd/yyyy H:mm', 'M/d/yyyy H:mm', 'M/d/yyyy HH:mm') {
            $stamps.Add([regex]::Escape($t.ToString($fmt, [Globalization.CultureInfo]::InvariantCulture)))
        }
    }
    $winRx = [regex]('(' + (($stamps | Select-Object -Unique) -join '|') + ')')
    $agentFiles = @(); $agentLines = @()
    foreach ($r in $Roots | Where-Object { Test-Path $_ }) {
        $files = Get-ChildItem $r -Recurse -File |
            Where-Object { $_.LastWriteTime -ge $Start -and ($_.Extension -match '^\.(log|txt|out)$' -or $_.Name -match '\.log') }
        foreach ($f in $files) {
            $hits = @(); $count = 0; $first = $null; $last = $null
            try {
                foreach ($line in [IO.File]::ReadLines($f.FullName)) {
                    if ($winRx.IsMatch($line)) {
                        $count++
                        if (-not $first) { $first = $line }
                        $last = $line
                        if ($hits.Count -lt $MaxLines) { $hits += $line }
                    }
                }
            } catch { continue }   # locked file
            if ($first) {
                $agentFiles += [pscustomobject]@{ File = $f.FullName; Matches = $count; FirstMatch = $first; LastMatch = $last }
                $agentLines += "===== $($f.FullName)"; $agentLines += $hits; $agentLines += ''
            }
        }
    }
    $rootsFound = @($Roots | Where-Object { Test-Path $_ })

    [pscustomobject]@{ Tasks = @($tasks); Ccm = @($ccm); Defender = @($def); AgentFiles = $agentFiles; AgentLines = $agentLines; RootsFound = $rootsFound }
}

if (-not $result) { Write-Host "Could not run on $ComputerName (WinRM?)."; return }

$result.Tasks      | Export-Csv (Join-Path $out 'ScheduledTasks.csv') -NoTypeInformation
$result.Ccm        | Export-Csv (Join-Path $out 'ConfigMgrLogs.csv') -NoTypeInformation
$result.Defender   | Export-Csv (Join-Path $out 'Defender.csv') -NoTypeInformation
$result.AgentFiles | Export-Csv (Join-Path $out 'AgentLogs.csv') -NoTypeInformation
$result.AgentLines | Out-File (Join-Path $out 'AgentLogLines.txt') -Width 500

Write-Host ''
Write-Host '1. Scheduled tasks that ran in, or are scheduled into, the window:' -ForegroundColor Cyan
if ($result.Tasks) { $result.Tasks | Format-Table Task, LastRun, TriggerInWindow, RunAs -AutoSize -Wrap } else { Write-Host '   none' }
Write-Host '2. ConfigMgr client logs (lines in window):' -ForegroundColor Cyan
if ($result.Ccm) { $result.Ccm | Sort-Object LinesInWindow -Descending | Format-Table Log, LinesInWindow -AutoSize } else { Write-Host '   no ConfigMgr log lines in the window' }
Write-Host '3. Defender events:' -ForegroundColor Cyan
if ($result.Defender) { $result.Defender | Format-Table Time, Id, Message -AutoSize -Wrap } else { Write-Host '   none (or Defender not in use)' }
Write-Host '4. Agent logs with entries in the window:' -ForegroundColor Cyan
Write-Host ('   folders searched that exist: ' + $(if ($result.RootsFound) { $result.RootsFound -join ', ' } else { '(none of the -AgentLogRoots exist)' }))
if ($result.AgentFiles) { $result.AgentFiles | Format-Table File, Matches -AutoSize -Wrap } else { Write-Host '   no matching log lines' }
Write-Host ''
Write-Host 'CrowdStrike: check the Falcon host timeline and scheduled scans for this window in the console.'
Write-Host "Output: $out"
