<#
  Ranks management packs by how often they show up in workflow / config failure events.
  READ-ONLY. Run on a management server (OperationsManager module), elevated.

  What it does:
    1. Pulls Operations Manager events (default IDs below) from every non-gateway management
       server and a sample of grey agents (HealthService IsAvailable = False).
    2. Pulls every dotted name out of each event message and resolves it to a management
       pack, either directly (an MP name) or through a rule / monitor / discovery name.
    3. Counts events per MP: how many, on how many servers, which event IDs, first/last seen.
    4. Adds each MP's version, sealed state and last-modified date, and (optional) flags
       from Fix-MPReferences output (MP_Reference_Fixes.csv).

  The MP at the top is the one failing on the most machines - a lead, not proof.
  Open its events in SuspectMP_Events.csv and read the messages before acting.

  Examples:
    .\Find-SuspectMP.ps1
    .\Find-SuspectMP.ps1 -GreyAgentSample 10 -Days 14
    .\Find-SuspectMP.ps1 -ReferenceFixCsv C:\temp\SCOM2022_Export_x\MP_Reference_Fixes.csv
    .\Find-SuspectMP.ps1 -Computers agent1.fqdn,agent2.fqdn   # check specific machines only

  Output (C:\Temp\SCOMDiag\SuspectMP_<time>\):
    SuspectMP_Ranking.csv   one row per MP, most widespread first
    SuspectMP_Events.csv    every matched event: server, time, ID, MP, message
    SuspectMP_Unmatched.csv events whose message named no known MP or workflow
    RecentMPs.csv           MPs imported or changed in the last -RecentDays days
    Collection.txt          which machines were read and any that failed
#>
param(
    [string[]]$Computers,                  # default: management servers + grey agent sample
    [int]$GreyAgentSample = 5,
    [int]$Days = 7,
    [int]$RecentDays = 90,
    [int[]]$EventIds = @(1102, 1103, 1108, 10801, 29181, 33333),
    [string]$ReferenceFixCsv,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
Import-Module OperationsManager -ErrorAction Stop
$out = Join-Path $OutRoot ('SuspectMP_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null
$col = Join-Path $out 'Collection.txt'
function C([string]$m) { Add-Content $col $m; Write-Host $m }

# ---- Targets ----
if (-not $Computers) {
    $ms = @(Get-SCOMManagementServer | Where-Object { -not $_.IsGateway } | ForEach-Object DisplayName)
    $grey = @(Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthService' | Get-SCOMClassInstance |
              Where-Object { -not $_.IsAvailable } | Get-Random -Count $GreyAgentSample -ErrorAction SilentlyContinue |
              ForEach-Object DisplayName)
    $Computers = @($ms + $grey | Where-Object { $_ } | Select-Object -Unique)
    C ('Management servers: ' + ($ms -join ', '))
    C ('Grey agent sample : ' + ($grey -join ', '))
}

# ---- Lookup tables: MP names, and workflow name -> MP ----
Write-Host 'Loading management packs and workflows...'
$mps = @{}; foreach ($m in Get-SCOMManagementPack) { $mps[$m.Name] = $m }
$wf = @{}
foreach ($set in @((Get-SCOMRule), (Get-SCOMMonitor), (Get-SCOMDiscovery))) {
    foreach ($w in $set) { if (-not $wf.ContainsKey($w.Name)) { try { $wf[$w.Name] = $w.GetManagementPack().Name } catch { } } }
}
C ("Loaded $($mps.Count) MPs and $($wf.Count) workflows")

$refFlags = @{}
if ($ReferenceFixCsv -and (Test-Path $ReferenceFixCsv)) {
    foreach ($r in Import-Csv $ReferenceFixCsv) {
        $mpName = [IO.Path]::GetFileNameWithoutExtension($r.File)
        if ($r.Action -ne 'Removed (unused)') { $refFlags[$mpName] = @($refFlags[$mpName]) + ($r.Action + ': ' + $r.MP) | Where-Object { $_ } }
    }
}

# ---- Collect events ----
$start = (Get-Date).AddDays(-$Days)
$events = New-Object System.Collections.Generic.List[object]
foreach ($c in $Computers) {
    try {
        $ev = Invoke-Command -ComputerName $c -ErrorAction Stop -ArgumentList $EventIds, $start -ScriptBlock {
            param($ids, $since)
            Get-WinEvent -FilterHashtable @{ LogName = 'Operations Manager'; Id = $ids; StartTime = $since } -ErrorAction SilentlyContinue |
                Select-Object TimeCreated, Id, Message
        }
        if (-not $ev) { C ("$c : 0 events (check: Get-WinEvent -LogName 'Operations Manager' -MaxEvents 1 works on that machine)") }
        foreach ($e in $ev) { $events.Add([pscustomobject]@{ Computer = $c; Time = $e.TimeCreated; Id = $e.Id; Message = $e.Message }) }
        if ($ev) { C ("$c : $(@($ev).Count) events") }
    } catch { C ("$c : FAILED - $($_.Exception.Message.Split([Environment]::NewLine)[0])") }
}

# ---- Match events to MPs ----
$matched = New-Object System.Collections.Generic.List[object]
$unmatched = New-Object System.Collections.Generic.List[object]
$tokenRx = [regex]'[A-Za-z_][\w]*(?:\.[\w]+){1,}'
foreach ($e in $events) {
    $hits = @{}
    foreach ($t in ($tokenRx.Matches($e.Message) | ForEach-Object Value | Select-Object -Unique)) {
        if ($mps.ContainsKey($t)) { $hits[$t] = 'MP named' }
        elseif ($wf.ContainsKey($t)) { $hits[$wf[$t]] = 'via workflow ' + $t }
    }
    $msg = ($e.Message -replace '\s+', ' ')
    if (-not $hits.Count) { $unmatched.Add([pscustomobject]@{ Computer = $e.Computer; Time = $e.Time; Id = $e.Id; Message = $msg }); continue }
    foreach ($k in $hits.Keys) {
        $matched.Add([pscustomobject]@{ MP = $k; Computer = $e.Computer; Time = $e.Time; Id = $e.Id; How = $hits[$k]; Message = $msg })
    }
}

# ---- Rank ----
$ranking = $matched | Group-Object MP | ForEach-Object {
    $m = $mps[$_.Name]
    [pscustomobject]@{
        MP            = $_.Name
        Servers       = @($_.Group | Select-Object -ExpandProperty Computer -Unique).Count
        Events        = $_.Count
        EventIds      = (($_.Group | Select-Object -ExpandProperty Id -Unique | Sort-Object) -join ',')
        FirstSeen     = ($_.Group | Sort-Object Time | Select-Object -First 1).Time
        LastSeen      = ($_.Group | Sort-Object Time | Select-Object -Last 1).Time
        Version       = $(if ($m) { $m.Version } else { '' })
        Sealed        = $(if ($m) { $m.Sealed } else { '' })
        LastModified  = $(if ($m) { $m.LastModified } else { '' })
        ReferenceFix  = (@($refFlags[$_.Name]) -join '; ')
    }
} | Sort-Object @{e='Servers';Descending=$true}, @{e='Events';Descending=$true}

$ranking   | Export-Csv (Join-Path $out 'SuspectMP_Ranking.csv') -NoTypeInformation
$matched   | Sort-Object MP, Time | Export-Csv (Join-Path $out 'SuspectMP_Events.csv') -NoTypeInformation
$unmatched | Sort-Object Id, Time | Export-Csv (Join-Path $out 'SuspectMP_Unmatched.csv') -NoTypeInformation
$mps.Values | Where-Object { $_.LastModified -gt (Get-Date).AddDays(-$RecentDays) } |
    Sort-Object LastModified -Descending | Select-Object Name, DisplayName, Version, Sealed, LastModified |
    Export-Csv (Join-Path $out 'RecentMPs.csv') -NoTypeInformation

Write-Host ''
Write-Host "Events read: $($events.Count)   Matched to an MP: $(@($matched | Select-Object Computer, Time, Id -Unique).Count)   Unmatched: $($unmatched.Count)"
Write-Host 'Top suspects (most machines first):'
$ranking | Select-Object -First 15 MP, Servers, Events, EventIds, Sealed, LastModified, ReferenceFix | Format-Table -AutoSize -Wrap
Write-Host "Results: $out"
