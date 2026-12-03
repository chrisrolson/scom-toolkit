<#
  Synchronized capture comparing grey (unavailable) agents with healthy ones.
  Run on a management server (OperationsManager module), elevated. Actions:

    -Action Select  : picks agents by -Filter (Gray = heartbeat lost / IsAvailable False,
                      NotMonitored = Uninitialized, Healthy) -PerServer N per management server,
                      or exactly the names in -Agents. Records primary MS, version, availability,
                      watcher state, management groups -> Capture_Agents.csv. Use -Append to add
                      to the existing list instead of overwriting it. Examples:
                        -Action Select -Filter Gray -PerServer 2
                        -Action Select -Filter Healthy -Append
                        -Action Select -Agents srv1.fqdn,srv2.fqdn -Append
    -Action Start   : starts perf counter logging on each management server
                      (OpsMgr DB Write Action Modules, OpsMgr DW Writer Module, Health Service)
    -Action Watch   : polls the selected agents every 5 min and logs every state change
                      (agent + Health Service Watcher) with local and UTC time. Ctrl+C to stop.
    -Action Stop    : stops perf logging and exports Operations Manager logs from each
                      management servers and the selected agents, plus App/System from the SQL servers
                      (best effort; anything that fails is logged so it can be collected by hand).

  Nothing here restarts services or clears caches.
#>
param(
    [Parameter(Mandatory)][ValidateSet('Select','Start','Watch','Stop')][string]$Action,
    [string[]]$ManagementServers,   # default: every non-gateway management server in the MG
    [string[]]$SqlServers,          # default: OpsDB and DW servers from this server's registry
    [string[]]$Agents,
    [ValidateSet('Gray','NotMonitored','Healthy')][string]$Filter = 'Gray',
    [int]$PerServer = 1,
    [switch]$Append,
    [string]$OutRoot = 'C:\Temp\SCOMDiag\Capture',
    [int]$PollMinutes = 5
)
$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
$agentCsv = Join-Path $OutRoot 'Capture_Agents.csv'
$runLog = Join-Path $OutRoot 'Capture_RunLog.txt'
function TS { $n = Get-Date; $n.ToString('yyyy-MM-dd HH:mm:ss zzz') + ' | ' + $n.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z' }
function L([string]$m) { $line = (TS) + '  ' + $m; Add-Content $runLog $line; Write-Host $line }
$setName = 'SCOMDiag_Capture'

if (-not $ManagementServers) {
    Import-Module OperationsManager
    $ManagementServers = @(Get-SCOMManagementServer | Where-Object { -not $_.IsGateway } | ForEach-Object DisplayName)
}
if (-not $SqlServers) {
    $setup = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft Operations Manager\3.0\Setup' -ErrorAction SilentlyContinue
    $SqlServers = @($setup.DatabaseServerName, $setup.DataWarehouseDBServerName | Where-Object { $_ } |
                    ForEach-Object { ($_ -split '[\\,]')[0] } | Select-Object -Unique)
}

switch ($Action) {
'Select' {
    Import-Module OperationsManager
    $all = Get-SCOMAgent
    $hs  = Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthService' | Get-SCOMClassInstance
    $hsw = Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthServiceWatcher' | Get-SCOMClassInstance
    $hsIdx = @{}; foreach ($h in $hs) { $hsIdx[$h.DisplayName] = $h }
    function Test-Match($a) {
        $h = $hsIdx[$a.DisplayName]
        switch ($Filter) {
            'Gray'         { return ($h -and -not $h.IsAvailable) }
            'NotMonitored' { return ($a.HealthState -eq 'Uninitialized' -and (-not $h -or $h.IsAvailable)) }
            'Healthy'      { return ($a.HealthState -eq 'Success' -and $h -and $h.IsAvailable) }
        }
    }
    if ($Agents) { $pick = @($all | Where-Object { $Agents -contains $_.DisplayName }) }
    else {
        $pick = @()
        if ($Filter -eq 'Healthy') { $pick += $all | Where-Object { Test-Match $_ } | Select-Object -First $PerServer }
        else { foreach ($ms in $ManagementServers) { $pick += $all | Where-Object { $_.PrimaryManagementServerName -eq $ms -and (Test-Match $_) } | Select-Object -First $PerServer } }
    }
    $existing = @(); if ($Append -and (Test-Path $agentCsv)) { $existing = @(Import-Csv $agentCsv) }
    $pick = @($pick | Where-Object { $existing.Agent -notcontains $_.DisplayName })
    $rows = foreach ($a in $pick) {
        $h = $hsIdx[$a.DisplayName]
        $w = $hsw | Where-Object { $_.DisplayName -eq $a.DisplayName } | Select-Object -First 1
        $mgs = try { Invoke-Command -ComputerName $a.DisplayName -ErrorAction Stop -ScriptBlock {
                    (New-Object -ComObject AgentConfigManager.MgmtSvcCfg).GetManagementGroups() | ForEach-Object { $_.ManagementGroupName + '@' + $_.ManagementServer } } } catch { 'REMOTE QUERY FAILED' }
        [pscustomobject]@{ Agent = $a.DisplayName; Category = $(if ($Agents) { 'Named' } else { $Filter }); PrimaryMS = $a.PrimaryManagementServerName; Version = $a.Version
                           AgentState = $a.HealthState; IsAvailable = $(if ($h) { $h.IsAvailable } else { 'unknown' })
                           WatcherState = $(if ($w) { $w.HealthState } else { 'not found' })
                           ManagementGroups = ($mgs -join '; '); RecordedAt = (TS) }
    }
    @($existing) + @($rows) | Export-Csv $agentCsv -NoTypeInformation
    Import-Csv $agentCsv | Format-Table Agent, Category, PrimaryMS, AgentState, IsAvailable, WatcherState -AutoSize
    L ('Added ' + @($rows).Count + ' (' + $Filter + ') agents; list now ' + @(Import-Csv $agentCsv).Count + ' -> ' + $agentCsv)
}
'Start' {
    foreach ($ms in $ManagementServers) {
        $r = Invoke-Command -ComputerName $ms -ArgumentList $setName -ScriptBlock { param($n)
            New-Item -ItemType Directory -Path 'C:\PerfLogs\SCOMDiag' -Force | Out-Null
            logman delete $n 2>$null | Out-Null
            $sets = Get-Counter -ListSet 'OpsMgr DB Write*','OpsMgr DW Writer*','Health Service*' -ErrorAction SilentlyContinue
            $paths = foreach ($cs in $sets) { if ($cs.CounterSetType -eq 'MultiInstance') { '\' + $cs.CounterSetName + '(*)\*' } else { '\' + $cs.CounterSetName + '\*' } }
            'Counter sets: ' + (($sets.CounterSetName) -join ', ')
            $cf = 'C:\PerfLogs\SCOMDiag\counters.txt'; $paths | Set-Content $cf
            logman create counter $n -cf $cf -si 00:00:15 -f bincirc -max 1024 -o ('C:\PerfLogs\SCOMDiag\' + $n) 2>&1
            logman start $n 2>&1
            logman query $n 2>&1 } 2>&1
        L ('Perf logging start on ' + $ms + ': ' + (($r | Out-String) -replace '\s+',' '))
    }
}
'Watch' {
    Import-Module OperationsManager
    $sel = Import-Csv $agentCsv
    $last = @{}
    L ('Watching ' + @($sel).Count + ' agents every ' + $PollMinutes + ' min. Ctrl+C to stop.')
    while ($true) {
        $hsw = Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthServiceWatcher' | Get-SCOMClassInstance
        $hs  = Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthService' | Get-SCOMClassInstance
        $allA = Get-SCOMAgent
        foreach ($s in $sel) {
            $a = $allA | Where-Object { $_.DisplayName -eq $s.Agent } | Select-Object -First 1
            $w = $hsw | Where-Object { $_.DisplayName -eq $s.Agent } | Select-Object -First 1
            $h = $hs  | Where-Object { $_.DisplayName -eq $s.Agent } | Select-Object -First 1
            $state = 'Agent=' + $(if ($a) { $a.HealthState } else { '?' }) + ' Available=' + $(if ($h) { $h.IsAvailable } else { '?' }) + ' Watcher=' + $(if ($w) { $w.HealthState } else { '?' })
            if ($last[$s.Agent] -ne $state) { L ($s.Agent + '  ' + $state + $(if ($last[$s.Agent]) { '  (was ' + $last[$s.Agent] + ')' } else { '' })); $last[$s.Agent] = $state }
        }
        Start-Sleep -Seconds ($PollMinutes * 60)
    }
}
'Stop' {
    $sel = @(); if (Test-Path $agentCsv) { $sel = (Import-Csv $agentCsv).Agent }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $dest = Join-Path $OutRoot ('Capture_' + $stamp)
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    foreach ($ms in $ManagementServers) {
        Invoke-Command -ComputerName $ms -ArgumentList $setName -ScriptBlock { param($n) logman stop $n 2>&1 } | Out-Null
        L ('Perf logging stopped on ' + $ms)
    }
    $targets = @()
    foreach ($m in $ManagementServers) { $targets += [pscustomobject]@{ Host = $m; Logs = @('Operations Manager','System','Application') } }
    foreach ($a in $sel)              { $targets += [pscustomobject]@{ Host = $a; Logs = @('Operations Manager','System','Application') } }
    foreach ($q in $SqlServers)       { $targets += [pscustomobject]@{ Host = $q; Logs = @('System','Application') } }
    foreach ($t in $targets) {
        $short = ($t.Host -split '\.')[0]
        try {
            Invoke-Command -ComputerName $t.Host -ErrorAction Stop -ArgumentList (,$t.Logs) -ScriptBlock { param($logs)
                $d = 'C:\Temp\SCOMDiag_Export'; New-Item -ItemType Directory -Path $d -Force | Out-Null
                foreach ($lg in $logs) { wevtutil epl $lg (Join-Path $d (($lg -replace ' ','') + '.evtx')) /ow:true } }
            $src = '\\' + $t.Host + '\c$\Temp\SCOMDiag_Export'
            $to = Join-Path $dest $short; New-Item -ItemType Directory -Path $to -Force | Out-Null
            Copy-Item (Join-Path $src '*.evtx') $to -ErrorAction Stop
            if ($ManagementServers -contains $t.Host) { Copy-Item ('\\' + $t.Host + '\c$\PerfLogs\SCOMDiag\*') $to -ErrorAction SilentlyContinue }
            L ('Collected ' + ($t.Logs -join ', ') + ' from ' + $t.Host)
        } catch { L ('COLLECT FAILED for ' + $t.Host + ': ' + $_.Exception.Message + '  -> export by hand') }
    }
    Copy-Item $agentCsv, $runLog $dest -ErrorAction SilentlyContinue
    Compress-Archive -Path (Join-Path $dest '*') -DestinationPath ($dest + '.zip') -Force
    L ('Capture package: ' + $dest + '.zip')
}
}
