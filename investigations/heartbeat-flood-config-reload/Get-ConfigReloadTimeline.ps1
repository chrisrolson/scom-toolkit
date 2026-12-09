<#
  Shows how often each management server's Health Service receives new configuration,
  how long each reload takes, which management packs were downloaded, and when pool
  leases were lost or regained.
  READ-ONLY. Run on a management server, elevated. Reads remote event logs.

  Events read from the Operations Manager log:
    21025  new configuration received from the config service
    1210   new configuration became active (reload finished)
    1201   new management pack received (message names the MP and version)
    5009   ESE store: instance table deleted (objects dropped from config)
    7023   secure configuration (Run As) downloaded
    15002  pool member lost lease: half or fewer members acknowledged initialization
    15003  pool member regained / pool ownership restored
    15004  pool member unloaded workflows for the pool's objects (quorum lost)
    15005  pool lease event (see message)

  Reload duration = time from a 21025 to the next 1210 on the same server. A reload that
  takes minutes while every other hour takes seconds is the stall to chase.

  Examples:
    .\Get-ConfigReloadTimeline.ps1                                 # all non-gateway MSs, last 30 hours
    .\Get-ConfigReloadTimeline.ps1 -Hours 72 -SlowSeconds 30
    .\Get-ConfigReloadTimeline.ps1 -ManagementServers ms01.corp.contoso.com,ms02.corp.contoso.com

  Output (C:\Temp\SCOMDiag\ConfigReload_<time>\):
    Hourly.txt         per server, per hour: first event time and count of each event ID
    Reloads.csv        every reload with its duration; Slow = longer than -SlowSeconds
    MPsReceived.csv    every 1201, with MP name and version parsed out
    PoolEvents.csv     every 1500x event with the first lines of its message
#>
param(
    [string[]]$ManagementServers,
    [int]$Hours = 30,
    [int]$SlowSeconds = 60,
    [int[]]$EventIds = @(21025, 1210, 1201, 5009, 7023, 15002, 15003, 15004, 15005),
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
if (-not $ManagementServers) {
    Import-Module OperationsManager -ErrorAction Stop
    $ManagementServers = @(Get-SCOMManagementServer | Where-Object { -not $_.IsGateway } | ForEach-Object DisplayName)
}
$out = Join-Path $OutRoot ('ConfigReload_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null
$start = (Get-Date).AddHours(-$Hours)

$hourly = @(); $reloads = @(); $mpRows = @(); $poolRows = @()
foreach ($ms in $ManagementServers) {
    Write-Host "Reading $ms ..."
    $ev = @(Get-WinEvent -ComputerName $ms -FilterHashtable @{
            LogName = 'Operations Manager'; StartTime = $start; Id = $EventIds } -ErrorAction SilentlyContinue |
          Sort-Object TimeCreated)
    if ($ev.Count -eq 0) { Write-Host "  no matching events (or log not reachable)"; continue }

    # Per hour
    $hourly += $ev | Group-Object { $_.TimeCreated.ToString('MM-dd HH') } | Sort-Object Name | ForEach-Object {
        $g = $_.Group | Sort-Object TimeCreated
        [pscustomobject]@{
            Server = $ms
            Hour   = $_.Name
            First  = $g[0].TimeCreated.ToString('HH:mm:ss')
            Events = ($g | Group-Object Id | Sort-Object { [int]$_.Name } |
                      ForEach-Object { "$($_.Name)x$($_.Count)" }) -join ' '
        }
    }

    # Reload durations: first 21025 -> next 1210
    $recv = $null; $recvCount = 0
    foreach ($e in $ev) {
        if ($e.Id -eq 21025) { if (-not $recv) { $recv = $e.TimeCreated }; $recvCount++ }
        elseif ($e.Id -eq 1210 -and $recv) {
            $sec = [int]($e.TimeCreated - $recv).TotalSeconds
            $reloads += [pscustomobject]@{
                Server        = $ms
                Received      = $recv.ToString('yyyy-MM-dd HH:mm:ss')
                Active        = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
                Seconds       = $sec
                ConfigsQueued = $recvCount
                Slow          = ($sec -gt $SlowSeconds)
            }
            $recv = $null; $recvCount = 0
        }
    }
    if ($recv) {
        $reloads += [pscustomobject]@{ Server = $ms; Received = $recv.ToString('yyyy-MM-dd HH:mm:ss')
            Active = '(no 1210 yet)'; Seconds = $null; ConfigsQueued = $recvCount; Slow = $true }
    }

    # MPs received
    foreach ($e in $ev | Where-Object Id -eq 1201) {
        $name = ''; $ver = ''
        if ($e.Message -match 'id:"([^"]+)"') { $name = $Matches[1] }
        if ($e.Message -match 'version:"([^"]+)"') { $ver = $Matches[1] }
        $mpRows += [pscustomobject]@{ Server = $ms; Time = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'); MP = $name; Version = $ver }
    }

    # Pool events
    foreach ($e in $ev | Where-Object { $_.Id -ge 15002 -and $_.Id -le 15005 }) {
        $pool = ''
        if ($e.Message -match 'Pool Name:\s*(.+)') { $pool = $Matches[1].Trim() }
        $poolRows += [pscustomobject]@{
            Server  = $ms
            Time    = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
            Id      = $e.Id
            Pool    = $pool
            Message = (($e.Message -split "`r?`n") | Where-Object { $_ } | Select-Object -First 1)
        }
    }
}

$hourly   | Format-Table -AutoSize | Out-File (Join-Path $out 'Hourly.txt') -Width 400
$reloads  | Export-Csv (Join-Path $out 'Reloads.csv') -NoTypeInformation
$mpRows   | Export-Csv (Join-Path $out 'MPsReceived.csv') -NoTypeInformation
$poolRows | Export-Csv (Join-Path $out 'PoolEvents.csv') -NoTypeInformation

Write-Host ''
Write-Host 'Per hour:'
$hourly | Format-Table -AutoSize
Write-Host "Reloads longer than $SlowSeconds seconds:"
$slow = @($reloads | Where-Object Slow)
if ($slow) { $slow | Format-Table Server, Received, Active, Seconds, ConfigsQueued -AutoSize } else { Write-Host '  none' }
Write-Host 'Reload duration by server (seconds):'
$reloads | Where-Object { $_.Seconds -ne $null } | Group-Object Server | ForEach-Object {
    $m = $_.Group | Measure-Object Seconds -Average -Maximum
    [pscustomobject]@{ Server = $_.Name; Reloads = $m.Count; AvgSec = [math]::Round($m.Average, 1); MaxSec = $m.Maximum }
} | Format-Table -AutoSize
Write-Host 'MPs received (count per MP):'
$mpRows | Group-Object MP | Sort-Object Count -Descending |
    Select-Object Count, @{n='MP';e={$_.Name}} | Format-Table -AutoSize
if ($poolRows) {
    Write-Host 'Pool events:'
    $poolRows | Format-Table Server, Time, Id, Pool -AutoSize
}
Write-Host "Output: $out"
