# ============================================================================
#  Find-HealthyWatcher.ps1 - find agents whose Health Service AND Health Service
#  Watcher are both healthy, to use as a "known good" comparison agent.
#  READ-ONLY. Paste into an elevated Operations Manager Shell, or run as a script.
#  Edit the two lines below first (or leave them empty).
# ============================================================================
$MatchAgent = ''   # optional: FQDN of the grey agent you are comparing against.
                   # Results are then limited to its management server and sorted
                   # so agents with the same OS come first.
$MgmtServer = ''   # optional: limit to one management server, e.g. 'ms01*'. Ignored if $MatchAgent is set.
$OutRoot    = 'C:\Temp\SCOMDiag'
# ============================================================================

Import-Module OperationsManager -ErrorAction Stop
New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
$out = Join-Path $OutRoot ('HealthyWatchers_' + (Get-Date -Format 'yyyyMMdd_HHmm') + '.csv')

Write-Host 'Reading Health Service, watcher and OS instances (can take a minute)...'
$hs = @{}
foreach ($i in (Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthService' | Get-SCOMClassInstance)) { $hs[$i.DisplayName] = $i }
$wa = @{}
foreach ($i in (Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthServiceWatcher' | Get-SCOMClassInstance)) { $wa[$i.DisplayName] = $i }
$os = @{}
try {
    foreach ($i in (Get-SCOMClass -Name 'Microsoft.Windows.OperatingSystem' | Get-SCOMClassInstance)) { if ($i.Path) { $os[$i.Path] = $i.DisplayName } }
} catch { Write-Host 'OS lookup skipped.' }

$agents = @(Get-SCOMAgent)

# Target agent (optional)
$target = $null
if ($MatchAgent) {
    $target = @($agents | Where-Object { $_.DisplayName -eq $MatchAgent -or $_.DisplayName -like "$MatchAgent*" })[0]
    if (-not $target) { Write-Host "Agent not found: $MatchAgent" ; return }
    $MgmtServer = $target.PrimaryManagementServerName
    $t = $target.DisplayName
    Write-Host ''
    Write-Host 'Target agent:'
    [pscustomobject]@{
        Agent       = $t
        PrimaryMS   = $MgmtServer
        Version     = $target.Version
        OS          = $os[$t]
        HS_Health   = $hs[$t].HealthState
        HS_Available= $hs[$t].IsAvailable
        Watcher     = $wa[$t].HealthState
    } | Format-List
}

# Every agent, with both states
$rows = foreach ($a in $agents) {
    $n = $a.DisplayName
    [pscustomobject]@{
        Agent        = $n
        PrimaryMS    = $a.PrimaryManagementServerName
        Version      = $a.Version
        OS           = $os[$n]
        HS_Health    = $hs[$n].HealthState
        HS_Available = $hs[$n].IsAvailable
        Watcher      = $wa[$n].HealthState
        SameOS       = $(if ($target) { $os[$n] -eq $os[$target.DisplayName] } else { $null })
    }
}
$rows | Sort-Object PrimaryMS, Agent | Export-Csv $out -NoTypeInformation

# Watcher state summary per management server (useful finding on its own)
Write-Host 'Watcher states by management server:'
$rows | Group-Object PrimaryMS, Watcher | Sort-Object Name | Select-Object Name, Count | Format-Table -AutoSize

# Candidates: Health Service available + Success AND watcher Success
$cand = $rows | Where-Object { $_.HS_Available -eq $true -and $_.HS_Health -eq 'Success' -and $_.Watcher -eq 'Success' }
if ($MgmtServer) { $cand = $cand | Where-Object { $_.PrimaryMS -like $MgmtServer } }
$cand = @($cand | Sort-Object @{e='SameOS';Descending=$true}, Agent)

Write-Host ''
if ($cand.Count) {
    Write-Host "Healthy-watcher candidates$(if ($MgmtServer) { ' on ' + $MgmtServer }): $($cand.Count)"
    $cand | Select-Object -First 25 Agent, Version, OS, SameOS | Format-Table -AutoSize
} else {
    Write-Host "No agent with both a healthy Health Service and a healthy watcher$(if ($MgmtServer) { ' on ' + $MgmtServer })."
    Write-Host 'Check the summary above; if no watcher anywhere is Success, that is a finding to report.'
}
Write-Host "Full list: $out"
