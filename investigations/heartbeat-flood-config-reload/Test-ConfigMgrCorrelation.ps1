<#
  Tests whether ConfigMgr client activity lines up with the Health Service going silent.
  For each silence in the Operations Manager log, compares how much the ConfigMgr client
  logged around it with how much it logs on average, lists the configuration items it was
  working on, and shows which compliance baselines last evaluated in that window.
  READ-ONLY. Run elevated on the target server itself (runs locally), or from any box
  with WinRM to it.

  How it decides:
    - Silence = no Operations Manager event for more than -GapSeconds (default 120).
    - Window  = the silence plus -PadMinutes either side (default 5).
    - Expected = the component's average lines per minute over the whole period x window length.
    - Ratio = lines in the window / expected. A ratio well above 1 on every silence, and
      quiet hours elsewhere, is the proof. A ratio near 1 means ConfigMgr isn't special then.

  Reads, on the target server:
    - Operations Manager event times (every event since -Days ago) and 15002/15004
    - C:\Windows\CCM\Logs current and rolled-over logs for the compliance and policy
      components (CIDownloader, PolicyEvaluator, DCMAgent, CIAgent, DcmWmiProvider, ...)
    - root\ccm\dcm SMS_DesiredConfiguration: deployed baselines and their last evaluation time
    - root\ccm\policy\machine\actualconfig CCM_Scheduler_ScheduledMessage: baseline schedules

  ConfigMgr keeps one rolled-over copy per log, so history only goes back as far as those
  copies. With -Days 2 the Operations Manager read can take a few minutes on a busy server.

  Examples:
    .\Test-ConfigMgrCorrelation.ps1 -ComputerName ms01.corp.contoso.com
    .\Test-ConfigMgrCorrelation.ps1 -ComputerName ms01 -Days 3 -GapSeconds 90

  Output (C:\Temp\SCOMDiag\ConfigMgrCorrelation_<server>_<time>\):
    Silences.csv      each silence: start, end, CCM lines vs expected per component, ratio,
                      pool events that followed, top configuration item IDs, baselines evaluated
    Hourly.txt        per hour: Operations Manager events and ConfigMgr lines per component
    Baselines.csv     deployed baselines: name, ID, version, last evaluation, compliance
    Schedules.csv     baseline evaluation schedules from client policy (raw trigger strings)
    CIsInSilences.csv configuration item IDs seen in each silence window, with counts
#>
param(
    [Parameter(Mandatory)][string]$ComputerName,
    [int]$Days = 2,
    [int]$GapSeconds = 120,
    [int]$PadMinutes = 5,
    [string]$Components = '^(CIDownloader|PolicyEvaluator|DCMAgent|DcmWmiProvider|CIAgent|CIStateStore|CIStore|PolicyAgent|PolicyAgentProvider|InventoryAgent|ScanAgent|ComplRelayAgent|CcmExec)$',
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
$since = (Get-Date).AddDays(-$Days)
$short = ($ComputerName -split '\.')[0]
$out = Join-Path $OutRoot ('ConfigMgrCorrelation_' + $short + '_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null
Write-Host "Reading $ComputerName since $since (Operations Manager log can take a few minutes)..."

$collect = {
    param($Since, $GapSeconds, $Pad, $CompRx)
    $ErrorActionPreference = 'SilentlyContinue'
    try {
    $inv = [Globalization.CultureInfo]::InvariantCulture

    # ---- Operations Manager: silences and events per hour ----
    $times = @(Get-WinEvent -FilterHashtable @{ LogName = 'Operations Manager'; StartTime = $Since } |
               ForEach-Object TimeCreated | Sort-Object)
    $opsHour = @{}
    foreach ($t in $times) { $k = $t.ToString('yyyy-MM-dd HH'); $opsHour[$k] = 1 + $opsHour[$k] }
    $gaps = New-Object System.Collections.Generic.List[object]
    for ($i = 1; $i -lt $times.Count; $i++) {
        $d = ($times[$i] - $times[$i - 1]).TotalSeconds
        if ($d -gt $GapSeconds) { $gaps.Add([pscustomobject]@{ Start = $times[$i - 1]; End = $times[$i]; Seconds = [int]$d }) }
    }
    $pool = @(Get-WinEvent -FilterHashtable @{ LogName = 'Operations Manager'; StartTime = $Since; Id = 15002, 15004 } |
              ForEach-Object { [pscustomobject]@{ Time = $_.TimeCreated; Id = $_.Id } })

    # ---- ConfigMgr client logs ----
    $rx   = [regex]'time="(\d{2}:\d{2}:\d{2})[^"]*" date="(\d{1,2}-\d{1,2}-\d{4})"'
    $ciRx = [regex]'ScopeId_[0-9A-Fa-f-]+/[A-Za-z]+_[0-9A-Fa-f-]+'
    $minute = @{}; $ciInGap = @{}; $logsRead = @(); $oldest = @{}
    $haveCcm = Test-Path 'C:\Windows\CCM\Logs'
    if ($haveCcm) {
        $files = Get-ChildItem 'C:\Windows\CCM\Logs' -File |
                 Where-Object { $_.LastWriteTime -ge $Since -and $_.Name -match '\.(log|lo_)$' }
        foreach ($f in $files) {
            $base = $f.BaseName -replace '-\d{8}-\d{6}$', ''
            if ($base -notmatch $CompRx) { continue }
            $logsRead += $f.Name
            try {
                foreach ($line in [IO.File]::ReadLines($f.FullName)) {
                    $m = $rx.Match($line)
                    if (-not $m.Success) { continue }
                    $ts = [datetime]::ParseExact("$($m.Groups[2].Value) $($m.Groups[1].Value)", 'M-d-yyyy HH:mm:ss', $inv)
                    if (-not $oldest.ContainsKey($f.Name)) { $oldest[$f.Name] = $ts }
                    if ($ts -lt $Since) { continue }
                    $k = $base + '|' + $ts.ToString('yyyy-MM-dd HH:mm')
                    $minute[$k] = 1 + $minute[$k]
                    for ($g = 0; $g -lt $gaps.Count; $g++) {
                        if ($ts -ge $gaps[$g].Start.AddMinutes(-$Pad) -and $ts -le $gaps[$g].End.AddMinutes($Pad)) {
                            foreach ($cm in $ciRx.Matches($line)) { $ck = "$g|$($cm.Value)"; $ciInGap[$ck] = 1 + $ciInGap[$ck] }
                        }
                    }
                }
            } catch { }
        }
    }

    # ---- Baselines and schedules ----
    $baselines = @(Get-CimInstance -Namespace 'root\ccm\dcm' -ClassName SMS_DesiredConfiguration | ForEach-Object {
        $le = $_.LastEvalTime
        if ($le -is [string] -and $le) { try { $le = [Management.ManagementDateTimeConverter]::ToDateTime($le) } catch { } }
        [pscustomobject]@{
            DisplayName = $_.DisplayName; Name = $_.Name; Version = $_.Version
            LastEvalTime = $le; LastComplianceStatus = $_.LastComplianceStatus; IsMachineTarget = $_.IsMachineTarget
        }
    })
    $sched = @(Get-CimInstance -Namespace 'root\ccm\policy\machine\actualconfig' -ClassName CCM_Scheduler_ScheduledMessage |
        Where-Object { $_.ScheduledMessageID -match 'Baseline|DCM|ScopeId_' } |
        ForEach-Object { [pscustomobject]@{ Id = $_.ScheduledMessageID; Triggers = (@($_.Triggers) -join '; '); Target = $_.TargetEndpoint } })

    [pscustomobject]@{
        HaveCcm   = $haveCcm
        EventCount = $times.Count
        FirstEvent = if ($times.Count) { $times[0] } else { $null }
        OpsHour   = @($opsHour.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Hour = $_.Key; Count = $_.Value } })
        Gaps      = @($gaps)
        Pool      = $pool
        Minute    = @($minute.GetEnumerator() | ForEach-Object { $p = $_.Key -split '\|'; [pscustomobject]@{ Comp = $p[0]; Minute = $p[1]; Count = $_.Value } })
        CiInGap   = @($ciInGap.GetEnumerator() | ForEach-Object { $p = $_.Key -split '\|', 2; [pscustomobject]@{ Gap = [int]$p[0]; CI = $p[1]; Count = $_.Value } })
        LogsRead  = $logsRead
        Oldest    = @($oldest.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Log = $_.Key; OldestEntry = $_.Value } })
        Baselines = $baselines
        Schedules = $sched
    }
    } catch {
        [pscustomobject]@{ Error = ('{0} (script block line {1})' -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber) }
    }
}

# Run locally when the target is this server (no WinRM needed), otherwise remotely
$argList = @($since, $GapSeconds, $PadMinutes, $Components)
$isLocal = $ComputerName -in @('localhost', '.', $env:COMPUTERNAME) -or $ComputerName -like "$env:COMPUTERNAME.*"
$rerr = $null
if ($isLocal) {
    Write-Host 'Target is this server: running locally.'
    $r = & $collect @argList
} else {
    $r = Invoke-Command -ComputerName $ComputerName -ArgumentList $argList -ScriptBlock $collect -ErrorVariable rerr
}
if ($r -and $r.Error) { Write-Host "Collection failed: $($r.Error)" -ForegroundColor Red; return }
if (-not $r) {
    Write-Host "No result from $ComputerName." -ForegroundColor Red
    if ($rerr) { $rerr | ForEach-Object { Write-Host $_ -ForegroundColor Red } }
    return
}
if (-not $r.HaveCcm) { Write-Host 'No ConfigMgr client on this server (C:\Windows\CCM\Logs not found).' }

# ---- Index ConfigMgr lines per component per minute ----
$byMin = @{}; $compTotal = @{}
foreach ($m in $r.Minute) { $byMin["$($m.Comp)|$($m.Minute)"] = [int]$m.Count; $compTotal[$m.Comp] = [int]$m.Count + $compTotal[$m.Comp] }
$comps = @($compTotal.Keys | Sort-Object { -$compTotal[$_] })
$periodMin = [math]::Max(1, ((Get-Date) - $since).TotalMinutes)

# ---- Per silence ----
$silRows = @(); $ciRows = @()
$g = 0
foreach ($gap in $r.Gaps) {
    $from = $gap.Start.AddMinutes(-$PadMinutes); $to = $gap.End.AddMinutes($PadMinutes)
    $winMin = [math]::Max(1, ($to - $from).TotalMinutes)
    $parts = @(); $totIn = 0; $totExp = 0
    foreach ($c in $comps) {
        $n = 0
        for ($t = $from; $t -le $to; $t = $t.AddMinutes(1)) { $n += [int]$byMin["$c|$($t.ToString('yyyy-MM-dd HH:mm'))"] }
        $exp = $compTotal[$c] / $periodMin * $winMin
        $totIn += $n; $totExp += $exp
        if ($n) { $parts += ('{0}={1} (x{2:N1})' -f $c, $n, ($n / [math]::Max(0.1, $exp))) }
    }
    $poolAfter = @($r.Pool | Where-Object { $_.Time -ge $gap.Start -and $_.Time -le $gap.End.AddMinutes(15) })
    $evalIn = @($r.Baselines | Where-Object { $_.LastEvalTime -is [datetime] -and $_.LastEvalTime -ge $from -and $_.LastEvalTime -le $to } |
                ForEach-Object DisplayName)
    $cis = @($r.CiInGap | Where-Object Gap -eq $g | Sort-Object Count -Descending)
    foreach ($ci in $cis) {
        $bl = @($r.Baselines | Where-Object Name -eq $ci.CI | ForEach-Object DisplayName) -join ', '
        $ciRows += [pscustomobject]@{ SilenceStart = $gap.Start; CI = $ci.CI; Count = $ci.Count; Baseline = $bl }
    }
    $silRows += [pscustomobject]@{
        SilenceStart   = $gap.Start
        SilenceEnd     = $gap.End
        Seconds        = $gap.Seconds
        CcmLines       = $totIn
        CcmExpected    = [math]::Round($totExp, 1)
        Ratio          = [math]::Round($totIn / [math]::Max(0.1, $totExp), 1)
        ByComponent    = $parts -join '; '
        PoolEventsNext15Min = (@($poolAfter | ForEach-Object { '{0:HH:mm:ss} {1}' -f $_.Time, $_.Id }) -join ', ')
        BaselinesLastEvaluatedHere = $evalIn -join ', '
        TopCIs         = (@($cis | Select-Object -First 3 | ForEach-Object { "$($_.CI) x$($_.Count)" }) -join '; ')
    }
    $g++
}

# ---- Hourly ----
$hours = @{}
foreach ($h in $r.OpsHour) { $hours[$h.Hour] = [ordered]@{ Hour = $h.Hour; OpsMgrEvents = [int]$h.Count } }
foreach ($m in $r.Minute) {
    $hk = $m.Minute.Substring(0, 13)
    if (-not $hours.ContainsKey($hk)) { $hours[$hk] = [ordered]@{ Hour = $hk; OpsMgrEvents = 0 } }
    $hours[$hk][$m.Comp] = [int]$m.Count + [int]$hours[$hk][$m.Comp]
}
$hourRows = @($hours.Keys | Sort-Object | ForEach-Object {
    $row = $hours[$_]
    $o = [ordered]@{ Hour = $row.Hour; OpsMgrEvents = $row.OpsMgrEvents; CcmTotal = 0 }
    foreach ($c in $comps) { $v = [int]$row[$c]; $o[$c] = $v; $o.CcmTotal += $v }
    $o.Silence = if (@($r.Gaps | Where-Object { $_.Start.ToString('yyyy-MM-dd HH') -eq $row.Hour })) { 'YES' } else { '' }
    [pscustomobject]$o
})

# ---- Write ----
$silRows     | Export-Csv (Join-Path $out 'Silences.csv') -NoTypeInformation
$ciRows      | Export-Csv (Join-Path $out 'CIsInSilences.csv') -NoTypeInformation
$r.Baselines | Export-Csv (Join-Path $out 'Baselines.csv') -NoTypeInformation
$r.Schedules | Export-Csv (Join-Path $out 'Schedules.csv') -NoTypeInformation
$hourRows | Format-Table -AutoSize | Out-File (Join-Path $out 'Hourly.txt') -Width 600

# ---- Console ----
Write-Host ''
Write-Host ("Operations Manager events read: {0} (from {1})" -f $r.EventCount, $r.FirstEvent)
Write-Host 'ConfigMgr logs read (oldest entry in each):' -ForegroundColor Cyan
$r.Oldest | Sort-Object OldestEntry | Format-Table Log, OldestEntry -AutoSize
Write-Host "Health Service silences over $GapSeconds s, with ConfigMgr activity in the window (+/- $PadMinutes min):" -ForegroundColor Cyan
if ($silRows) {
    $silRows | Format-Table SilenceStart, Seconds, CcmLines, CcmExpected, Ratio, PoolEventsNext15Min -AutoSize
    $silRows | ForEach-Object {
        Write-Host ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f $_.SilenceStart, $_.ByComponent)
        if ($_.BaselinesLastEvaluatedHere) { Write-Host ("    baselines last evaluated in this window: {0}" -f $_.BaselinesLastEvaluatedHere) -ForegroundColor Yellow }
        if ($_.TopCIs) { Write-Host ("    top CI IDs: {0}" -f $_.TopCIs) }
    }
} else { Write-Host '   no silences found' }
Write-Host ''
Write-Host 'Busiest ConfigMgr hours:' -ForegroundColor Cyan
$hourRows | Sort-Object CcmTotal -Descending | Select-Object -First 8 | Format-Table Hour, CcmTotal, OpsMgrEvents, Silence -AutoSize
Write-Host 'Deployed baselines (most recently evaluated first):' -ForegroundColor Cyan
$r.Baselines | Sort-Object LastEvalTime -Descending | Format-Table DisplayName, LastEvalTime, LastComplianceStatus, Version -AutoSize
Write-Host ''
$hit = @($silRows | Where-Object { $_.Ratio -ge 3 }).Count
Write-Host ("Verdict: {0} of {1} silences had ConfigMgr activity at 3x or more its average." -f $hit, $silRows.Count) -ForegroundColor Green
Write-Host 'Proof needs: every morning silence well above 1x, and the busiest ConfigMgr hours matching the silence hours.'
Write-Host "Output: $out"
