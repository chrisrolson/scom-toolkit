<#
  Catches whatever keeps rewriting an unsealed management pack. Exports the MP, then
  watches it for -Minutes. When its LastModified changes, exports it again, diffs the
  two exports, and lists the SDK (TCP 5724) clients that were connected to the
  management servers just before the change.
  READ-ONLY in SCOM (export only). Run on a management server, elevated, with WinRM to
  the management servers. Start it a few minutes before the change is expected
  (for an hourly writer at :05, start at :00).

  Notes:
    - Every SCOM console and SDK script holds 5724 connections, so expect several
      addresses. The useful ones appear only around the change, not all the time.
    - The management servers talk to each other on 5724 too; they are labelled.
    - If LastModified never changes but agents keep logging 1201 for this MP, nothing is
      editing it: the Health Service is dropping and re-downloading it (look for
      1102/1103 load failures instead).

  Examples:
    .\Watch-MPWriter.ps1 -ManagementPack Microsoft.SQLServer.Overrides
    .\Watch-MPWriter.ps1 -ManagementPack Microsoft.SQLServer.Overrides -Minutes 70 -IntervalSeconds 15

  Output (C:\Temp\SCOMDiag\MPWriter_<MP>_<time>\):
    baseline\<MP>.xml               export at start
    change_<HHmmss>\<MP>.xml        export after each change
    Diff_<HHmmss>.txt               lines removed (<=) and added (=>) by each change
    Connections.csv                 every 5724 connection sample: time, MS, remote address, host name
    Changes.txt                     each change with the clients connected in the 2 minutes before it
#>
param(
    [Parameter(Mandatory)][string]$ManagementPack,
    [int]$Minutes = 12,
    [int]$IntervalSeconds = 10,
    [string[]]$ManagementServers,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
Import-Module OperationsManager -ErrorAction Stop
if (-not $ManagementServers) {
    $ManagementServers = @(Get-SCOMManagementServer | Where-Object { -not $_.IsGateway } | ForEach-Object DisplayName)
}
$mp = Get-SCOMManagementPack -Name $ManagementPack
if (-not $mp) { Write-Host "Management pack not found: $ManagementPack"; return }
if ($mp.Sealed) { Write-Host "$ManagementPack is sealed; only unsealed MPs change in place. Watching anyway." }

$out = Join-Path $OutRoot ('MPWriter_' + $ManagementPack + '_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path (Join-Path $out 'baseline') -Force | Out-Null
Export-SCOMManagementPack -ManagementPack $mp -Path (Join-Path $out 'baseline')
$prevXml  = Get-ChildItem (Join-Path $out 'baseline') -Filter *.xml | Select-Object -First 1
$prevMod  = $mp.LastModified
Write-Host ("Baseline exported. Version {0}, LastModified {1}" -f $mp.Version, $prevMod.ToLocalTime())

# Management server IPs, to label MS-to-MS connections
$msIps = @{}
foreach ($m in $ManagementServers) {
    try { foreach ($ip in [System.Net.Dns]::GetHostAddresses($m)) { $msIps[$ip.IPAddressToString] = $m } } catch {}
}
$dns = @{}
function Resolve-Ip([string]$ip) {
    if ($msIps.ContainsKey($ip)) { return "$($msIps[$ip]) (management server)" }
    if (-not $dns.ContainsKey($ip)) {
        try { $dns[$ip] = [System.Net.Dns]::GetHostEntry($ip).HostName } catch { $dns[$ip] = '(no PTR)' }
    }
    $dns[$ip]
}

$samples = New-Object System.Collections.Generic.List[object]
$changes = New-Object System.Collections.Generic.List[string]
$stopAt  = (Get-Date).AddMinutes($Minutes)
$connCsv    = Join-Path $out 'Connections.csv'
$changesTxt = Join-Path $out 'Changes.txt'
Write-Host "Watching until $($stopAt.ToString('HH:mm:ss')). Ctrl+C stops early; files written so far are kept."

while ((Get-Date) -lt $stopAt) {
    $now = Get-Date
    foreach ($m in $ManagementServers) {
        $conns = Invoke-Command -ComputerName $m -ErrorAction SilentlyContinue -ScriptBlock {
            Get-NetTCPConnection -LocalPort 5724 -State Established -ErrorAction SilentlyContinue |
                Select-Object RemoteAddress
        }
        foreach ($ra in @($conns | ForEach-Object RemoteAddress | Select-Object -Unique)) {
            $row = [pscustomobject]@{ Time = $now; MS = ($m -split '\.')[0]; Remote = $ra; Host = (Resolve-Ip $ra) }
            $samples.Add($row)
            $row | Select-Object @{n='Time';e={$_.Time.ToString('yyyy-MM-dd HH:mm:ss')}}, MS, Remote, Host |
                Export-Csv $connCsv -NoTypeInformation -Append
        }
    }

    $cur = Get-SCOMManagementPack -Name $ManagementPack
    if ($cur -and $cur.LastModified -ne $prevMod) {
        $stamp = Get-Date -Format 'HHmmss'
        $dir = Join-Path $out "change_$stamp"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Export-SCOMManagementPack -ManagementPack $cur -Path $dir
        $newXml = Get-ChildItem $dir -Filter *.xml | Select-Object -First 1
        $diff = Compare-Object (Get-Content $prevXml.FullName) (Get-Content $newXml.FullName)
        $diffFile = Join-Path $out "Diff_$stamp.txt"
        if ($diff) { $diff | Format-Table -AutoSize -Wrap | Out-File $diffFile -Width 400 }
        else { 'Exports are identical: the MP was saved with no content change.' | Out-File $diffFile }

        $recent = $samples | Where-Object { $_.Time -ge $now.AddMinutes(-2) } |
            Group-Object Remote | ForEach-Object { $_.Group[0] } | Sort-Object Host
        $header = ("=== Change seen {0}: LastModified {1} -> {2}, version {3}, {4} changed lines (see Diff_{5}.txt)" -f
            $now.ToString('HH:mm:ss'), $prevMod.ToLocalTime(), $cur.LastModified.ToLocalTime(), $cur.Version, @($diff).Count, $stamp)
        $changes.Add($header)
        $changes.Add('SDK clients connected in the 2 minutes before:')
        foreach ($r in $recent) { $changes.Add(("  {0,-16} {1,-45} on {2}" -f $r.Remote, $r.Host, $r.MS)) }
        $changes.Add('')
        $changes | Out-File $changesTxt
        Write-Host $header -ForegroundColor Yellow

        $prevMod = $cur.LastModified; $prevXml = $newXml
    }
    Start-Sleep -Seconds $IntervalSeconds
}

if ($changes.Count -eq 0) { $changes.Add("No change to $ManagementPack in $Minutes minutes (LastModified stayed $($prevMod.ToLocalTime())).") }
$changes | Out-File $changesTxt

Write-Host ''
$changes | ForEach-Object { Write-Host $_ }
Write-Host 'How often each SDK client was seen (clients seen only near a change are the suspects):'
$samples | Group-Object Remote | Sort-Object Count |
    Select-Object Count, @{n='Remote';e={$_.Name}}, @{n='Host';e={$_.Group[0].Host}} | Format-Table -AutoSize
Write-Host "Output: $out"
