# ============================================================================
#  Compare-AgentConfig.ps1 - healthy vs grey agent: effective config (overrides),
#  management packs the agent actually holds, and full Operations Manager logs.
#  READ-ONLY. Paste into an elevated Operations Manager Shell on a management server,
#  or run as a script. It asks for the agent names when it starts.
# ============================================================================
$OutRoot = 'C:\Temp\SCOMDiag'

Import-Module OperationsManager -ErrorAction Stop
$allAgents = @(Get-SCOMAgent)
function Ask-Agent([string]$prompt) {
    while ($true) {
        $n = (Read-Host $prompt).Trim()
        if (-not $n) { continue }
        $m = @($allAgents | Where-Object { $_.DisplayName -eq $n -or $_.DisplayName -like "$n.*" })
        if ($m.Count -eq 1) { Write-Host ('  -> ' + $m[0].DisplayName + '  (MS: ' + $m[0].PrimaryManagementServerName + ')'); return $m[0].DisplayName }
        if ($m.Count -gt 1) { Write-Host ('  More than one match: ' + (($m | ForEach-Object DisplayName) -join ', ') + '. Type the full name.') }
        else { Write-Host '  Not found as a SCOM agent. Check the name and try again.' }
    }
}
$HealthyAgent = Ask-Agent 'Healthy agent (short name or FQDN)'
$GreyAgent    = Ask-Agent 'Grey agent (short name or FQDN)'
$extra = (Read-Host 'Extra servers for full Operations Manager log export (comma-separated, Enter for none)').Trim()
$LogServers = @($GreyAgent) + @($extra -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
Write-Host ''
Write-Host "Healthy: $HealthyAgent"
Write-Host "Grey   : $GreyAgent"
Write-Host ('Logs   : ' + ($LogServers -join ', ') + ' (plus both agents)')
if ((Read-Host 'Run? (Y/N)') -notmatch '^[Yy]') { Write-Host 'Cancelled.'; return }

$out = Join-Path $OutRoot ('AgentCompare_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null
$runLog = Join-Path $out 'RunLog.txt'
function L([string]$m) { $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz') + '  ' + $m; Add-Content $runLog $line; Write-Host $line }

# ---------- 1. SCOM's view of each agent ----------
$hsIdx = @{}; Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthService' | Get-SCOMClassInstance | ForEach-Object { $hsIdx[$_.DisplayName] = $_ }
$summary = foreach ($a in @($HealthyAgent, $GreyAgent)) {
    $ag = Get-SCOMAgent -DNSHostName $a -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Agent       = $a
        Role        = $(if ($a -eq $HealthyAgent) { 'Healthy' } else { 'Grey' })
        Found       = [bool]$ag
        Version     = $ag.Version
        HealthState = $ag.HealthState
        IsAvailable = $(if ($hsIdx[$a]) { $hsIdx[$a].IsAvailable } else { 'not found' })
        PrimaryMS   = $ag.PrimaryManagementServerName
    }
}
$summary | Export-Csv (Join-Path $out 'Agents_SCOMView.csv') -NoTypeInformation
$summary | Format-Table -AutoSize

# ---------- 2. Effective monitoring configuration (includes overrides) ----------
$cfg = @{}
foreach ($a in @($HealthyAgent, $GreyAgent)) {
    $short = ($a -split '\.')[0]
    $comp = @(Get-SCOMClass -Name 'Microsoft.Windows.Computer' | Get-SCOMClassInstance | Where-Object { $_.DisplayName -eq $a })[0]
    if (-not $comp) { L "$a : Windows Computer object not found - effective config skipped"; continue }
    $file = Join-Path $out ($short + '_EffectiveConfig.csv')
    L "$a : exporting effective configuration (can take several minutes)..."
    try {
        Export-SCOMEffectiveMonitoringConfiguration -Instance $comp -Path $file -RecurseContainedObjects -ErrorAction Stop
        $cfg[$a] = $file
        L "$a : effective config -> $file ($([math]::Round((Get-Item $file).Length/1KB)) KB)"
    } catch { L "$a : effective config FAILED - $($_.Exception.Message)" }
}
if ($cfg.Count -eq 2) {
    # Replace each agent's own name with AGENT so the two files line up, then diff
    $norm = {
        param($file, $fqdn)
        $short = ($fqdn -split '\.')[0]
        Get-Content $file | ForEach-Object { $_ -replace [regex]::Escape($fqdn), 'AGENT' -replace ('\b' + [regex]::Escape($short) + '\b'), 'AGENT' }
    }
    $h = & $norm $cfg[$HealthyAgent] $HealthyAgent
    $g = & $norm $cfg[$GreyAgent] $GreyAgent
    $diff = Compare-Object $h $g | ForEach-Object {
        [pscustomobject]@{ OnlyOn = $(if ($_.SideIndicator -eq '<=') { 'Healthy' } else { 'Grey' }); Line = $_.InputObject }
    }
    $diff | Export-Csv (Join-Path $out 'EffectiveConfig_Diff.csv') -NoTypeInformation
    L ("Effective config lines: healthy $($h.Count), grey $($g.Count). Different lines: $(@($diff).Count) -> EffectiveConfig_Diff.csv")
}

# ---------- 3. Management packs each agent actually holds ----------
$mpLists = @{}
foreach ($a in @($HealthyAgent, $GreyAgent)) {
    try {
        $r = Invoke-Command -ComputerName $a -ErrorAction Stop -ScriptBlock {
            $state = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\HealthService\Parameters' -ErrorAction SilentlyContinue).'State Directory'
            $svc = Get-Service HealthService -ErrorAction SilentlyContinue
            $mgs = try { ((New-Object -ComObject AgentConfigManager.MgmtSvcCfg).GetManagementGroups() | ForEach-Object { $_.ManagementGroupName + '@' + $_.ManagementServer }) -join '; ' } catch { 'unreadable' }
            $cache = Get-ChildItem (Join-Path $state 'Connector Configuration Cache') -Recurse -File -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTime -Descending | Select-Object -First 1
            $mps = foreach ($f in Get-ChildItem (Join-Path $state 'Management Packs') -Filter *.xml -ErrorAction SilentlyContinue) {
                $head = ''
                try { $sr = New-Object IO.StreamReader($f.FullName); $buf = New-Object char[] 8000; $n = $sr.Read($buf, 0, 8000); $sr.Close(); if ($n -gt 0) { $head = -join $buf[0..($n - 1)] } } catch { }
                $id  = if ($head -match '<Identity>\s*<ID>([^<]+)</ID>\s*<Version>([^<]+)</Version>') { $Matches[1] } else { $f.BaseName }
                $ver = if ($head -match '<Identity>\s*<ID>[^<]+</ID>\s*<Version>([^<]+)</Version>') { $Matches[1] } else { '' }
                [pscustomobject]@{ MP = $id; Version = $ver; FileTime = $f.LastWriteTime; Bytes = $f.Length }
            }
            [pscustomobject]@{
                StateDir = $state; Service = $svc.Status; MGs = $mgs
                ConfigCacheLastWrite = $(if ($cache) { $cache.LastWriteTime } else { 'none' })
                NewestMPFile = ($mps | Sort-Object FileTime -Descending | Select-Object -First 1).FileTime
                MPs = $mps
            }
        }
        $mpLists[$a] = @($r.MPs)
        $r.MPs | Select-Object MP, Version, FileTime, Bytes | Sort-Object MP |
            Export-Csv (Join-Path $out ((($a -split '\.')[0]) + '_AgentMPs.csv')) -NoTypeInformation
        L ("$a : HealthService $($r.Service); MGs $($r.MGs); MPs held $(@($r.MPs).Count); newest MP file $($r.NewestMPFile); config cache last write $($r.ConfigCacheLastWrite)")
    } catch { L "$a : agent MP read FAILED - $($_.Exception.Message.Split([Environment]::NewLine)[0])" }
}
if ($mpLists.Count -eq 2) {
    $hIdx = @{}; $mpLists[$HealthyAgent] | ForEach-Object { $hIdx[$_.MP] = $_.Version }
    $gIdx = @{}; $mpLists[$GreyAgent]    | ForEach-Object { $gIdx[$_.MP] = $_.Version }
    $cmp = foreach ($k in (@($hIdx.Keys) + @($gIdx.Keys) | Sort-Object -Unique)) {
        $hv = $hIdx[$k]; $gv = $gIdx[$k]
        $status = if (-not $gv) { 'Only on healthy' } elseif (-not $hv) { 'Only on grey' } elseif ($hv -ne $gv) { 'Version differs' } else { 'Same' }
        [pscustomobject]@{ MP = $k; Healthy = $hv; Grey = $gv; Status = $status }
    }
    $cmp | Sort-Object Status, MP | Export-Csv (Join-Path $out 'AgentMPs_Compare.csv') -NoTypeInformation
    $cmp | Group-Object Status | Select-Object Name, Count | Format-Table -AutoSize
    $cmp | Where-Object Status -ne 'Same' | Select-Object -First 30 | Format-Table -AutoSize
}

# ---------- 4. Full Operations Manager logs ----------
foreach ($s in @($LogServers + $HealthyAgent + $GreyAgent | Select-Object -Unique)) {
    $short = ($s -split '\.')[0]
    try {
        Invoke-Command -ComputerName $s -ErrorAction Stop -ScriptBlock {
            New-Item -ItemType Directory -Path 'C:\Temp\SCOMDiag_Export' -Force | Out-Null
            wevtutil epl 'Operations Manager' 'C:\Temp\SCOMDiag_Export\OperationsManager.evtx' /ow:true
        }
        Copy-Item "\\$s\c$\Temp\SCOMDiag_Export\OperationsManager.evtx" (Join-Path $out ($short + '_OperationsManager.evtx')) -ErrorAction Stop
        L "$s : Operations Manager log exported"
    } catch { L "$s : log export FAILED - $($_.Exception.Message.Split([Environment]::NewLine)[0]). On that server run: wevtutil epl ""Operations Manager"" C:\Temp\$($short)_OperationsManager.evtx" }
}

L "Done. Results: $out"
