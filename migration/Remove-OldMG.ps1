<#
.SYNOPSIS
  Removes the old SCOM management group from multi-homed agents and flushes the health service cache.

.DESCRIPTION
  Safety checks per agent (skips and logs if any fail):
    - Agent must already be configured for the new MG
    - Agent must still have the old MG (otherwise already single-homed)
    - Agent must reach its new management server/gateway on TCP 5723
  Only the HealthService is restarted. Nothing else on the server is touched.

.EXAMPLE
  .\Remove-OldMG.ps1 -OldMG OLDMG -NewMG NEWMG -ListFile .\batch1.txt -DryRun
  .\Remove-OldMG.ps1 -OldMG OLDMG -NewMG NEWMG -ListFile .\batch1.txt
  .\Remove-OldMG.ps1 -OldMG OLDMG -NewMG NEWMG -ListFile .\otherdomain_b1.txt -Credential (Get-Credential) -DryRun

  ListFile: one agent name per line.
#>
param(
    [Parameter(Mandatory)][string]$OldMG,
    [Parameter(Mandatory)][string]$NewMG,
    [Parameter(Mandatory)][string]$ListFile,
    [System.Management.Automation.PSCredential]$Credential,
    [switch]$DryRun
)

$targets = Get-Content $ListFile | ForEach-Object { $_.Trim() } | Where-Object { $_ }
if (-not $targets) { Write-Warning "No names in $ListFile"; return }

$batchName = [IO.Path]::GetFileNameWithoutExtension($ListFile)
$mode = if ($DryRun) { 'DRYRUN' } else { 'LIVE' }
New-Item -ItemType Directory -Path C:\Temp -Force | Out-Null
$log = "C:\Temp\RemoveOldMG_${batchName}_${mode}_$(Get-Date -Format HHmm).txt"

$ic = @{
    ComputerName  = $targets
    ThrottleLimit = 10
    ErrorAction   = 'SilentlyContinue'
    ErrorVariable = 'errs'
    ArgumentList  = @($oldMG, $newMG, [bool]$DryRun)
}
if ($Credential) { $ic.Credential = $Credential }

$results = Invoke-Command @ic -ScriptBlock {
    param($oldMG, $newMG, $dry)
    try {
        $c   = New-Object -ComObject AgentConfigManager.MgmtSvcCfg
        $mgs = @($c.GetManagementGroups())
    } catch {
        return "$env:COMPUTERNAME -- SKIP: cannot read agent config ($($_.Exception.Message))"
    }
    $names = ($mgs | ForEach-Object { $_.ManagementGroupName }) -join ','
    $new   = $mgs | Where-Object { $_.ManagementGroupName -eq $newMG } | Select-Object -First 1

    if (-not $new) { return "$env:COMPUTERNAME -- SKIP: no $newMG configured ($names)" }
    if (-not ($mgs | Where-Object { $_.ManagementGroupName -eq $oldMG })) { return "$env:COMPUTERNAME -- SKIP: already single-homed ($names)" }

    # Port check (TcpClient works on older OS versions without Test-NetConnection)
    $ok = $false
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar  = $tcp.BeginConnect($new.ManagementServer, 5723, $null, $null)
        $ok  = $ar.AsyncWaitHandle.WaitOne(3000) -and $tcp.Connected
        $tcp.Close()
    } catch { $ok = $false }
    if (-not $ok) { return "$env:COMPUTERNAME -- SKIP: cannot reach $($new.ManagementServer):5723" }

    if ($dry) { return "$env:COMPUTERNAME -- DRYRUN: would remove $oldMG (new MS $($new.ManagementServer))" }

    try {
        $c.RemoveManagementGroup($oldMG)
        Stop-Service HealthService -Force
        $s = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\HealthService\Parameters' -ErrorAction SilentlyContinue).'State Directory'
        if ($s -and (Test-Path $s)) { Remove-Item $s -Recurse -Force -ErrorAction SilentlyContinue }
        Start-Service HealthService
        "$env:COMPUTERNAME -- DONE: removed $oldMG, cache flushed"
    } catch {
        "$env:COMPUTERNAME -- ERROR: $($_.Exception.Message)"
    }
}

$out = @()
$out += "Batch: $ListFile  Mode: $mode  Targets: $($targets.Count)  Run: $(Get-Date)"
$out += ''
$out += @($results | Sort-Object)
foreach ($e in $errs) {
    $who = if ($e.TargetObject) { $e.TargetObject } else { $e.OriginInfo.PSComputerName }
    $out += "$who -- WINRM FAILED: $($e.Exception.Message)"
}
$out += ''
$out += "DONE: $(@($out | Select-String ' -- DONE').Count)  DRYRUN: $(@($out | Select-String ' -- DRYRUN').Count)  SKIP: $(@($out | Select-String ' -- SKIP').Count)  WINRM FAILED: $(@($errs).Count)  ERROR: $(@($out | Select-String ' -- ERROR').Count)"

$out | Out-File $log
notepad $log
