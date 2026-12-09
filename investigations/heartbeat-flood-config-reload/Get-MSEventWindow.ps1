<#
  Builds one merged, time-sorted event timeline across several servers for a short window,
  so you can see what happened on each management server (and the OpsDB SQL server) in
  the minutes before and after a drop.
  READ-ONLY. Run elevated from any box that can read the servers' event logs.

  Look for: the last event before a server goes quiet, gaps in the Operations Manager log,
  service stops/starts (System 7036/7031), and anything that appears in the same window
  on two different days.

  Examples:
    .\Get-MSEventWindow.ps1 -Start '2026-12-09 08:00'                        # MSs, 25 minutes
    .\Get-MSEventWindow.ps1 -Start '2026-12-08 07:59' -Minutes 30
    .\Get-MSEventWindow.ps1 -Start '2026-12-09 08:00' -Computers ms01,ms02,sql01 -WarningsOnly
    .\Get-MSEventWindow.ps1 -Start '2026-12-09 08:00' -LogNames 'Operations Manager' -Ids 21025,1210,15002,15004

  Output (C:\Temp\SCOMDiag\EventWindow_<yyyyMMdd_HHmm of -Start>\):
    Timeline.csv    every event: server, time, log, level, ID, source, first message line
    Gaps.txt        per server, Operations Manager log gaps longer than -GapSeconds
#>
param(
    [Parameter(Mandatory)][datetime]$Start,
    [int]$Minutes = 25,
    [string[]]$Computers,                 # default: non-gateway management servers
    [string[]]$LogNames = @('Operations Manager', 'System', 'Application'),
    [int[]]$Ids,                          # optional: only these event IDs
    [switch]$WarningsOnly,                # only Critical, Error, Warning
    [int]$GapSeconds = 120,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
if (-not $Computers) {
    Import-Module OperationsManager -ErrorAction Stop
    $Computers = @(Get-SCOMManagementServer | Where-Object { -not $_.IsGateway } | ForEach-Object DisplayName)
}
$end = $Start.AddMinutes($Minutes)
$out = Join-Path $OutRoot ('EventWindow_' + $Start.ToString('yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null

$rows = foreach ($c in $Computers) {
    foreach ($log in $LogNames) {
        $f = @{ LogName = $log; StartTime = $Start; EndTime = $end }
        if ($Ids) { $f.Id = $Ids }
        if ($WarningsOnly) { $f.Level = 1, 2, 3 }
        Get-WinEvent -ComputerName $c -FilterHashtable $f -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{
                Server  = ($c -split '\.')[0]
                Time    = $_.TimeCreated
                Log     = $log
                Level   = $_.LevelDisplayName
                Id      = $_.Id
                Source  = $_.ProviderName
                Message = (($_.Message -split "`r?`n") | Where-Object { $_ } | Select-Object -First 1)
            }
        }
    }
}
$rows = @($rows | Sort-Object Time)
if ($rows.Count -eq 0) { Write-Host "No events between $Start and $end."; return }
$rows | Select-Object Server, @{n='Time';e={$_.Time.ToString('yyyy-MM-dd HH:mm:ss')}}, Log, Level, Id, Source, Message |
    Export-Csv (Join-Path $out 'Timeline.csv') -NoTypeInformation

# Gaps in the Operations Manager log (a busy MS normally logs every minute or two)
$gapLines = foreach ($g in $rows | Where-Object Log -eq 'Operations Manager' | Group-Object Server) {
    $t = @($g.Group | Sort-Object Time | ForEach-Object Time)
    for ($i = 1; $i -lt $t.Count; $i++) {
        $d = ($t[$i] - $t[$i - 1]).TotalSeconds
        if ($d -gt $GapSeconds) { '{0}: no Operations Manager events from {1:HH:mm:ss} to {2:HH:mm:ss} ({3:N0}s)' -f $g.Name, $t[$i - 1], $t[$i], $d }
    }
}
if (-not $gapLines) { $gapLines = "No Operations Manager log gaps over $GapSeconds seconds." }
$gapLines | Out-File (Join-Path $out 'Gaps.txt')

$rows | Format-Table Server, @{n='Time';e={$_.Time.ToString('HH:mm:ss')}}, Log, Level, Id, Source, Message -AutoSize -Wrap
Write-Host ''
$gapLines | ForEach-Object { Write-Host $_ }
Write-Host "Events: $($rows.Count)   Output: $out"
