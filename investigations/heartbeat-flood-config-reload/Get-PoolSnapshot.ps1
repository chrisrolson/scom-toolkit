<#
  Snapshot of resource pool membership and the health of each management server's SCOM
  services: are both pool members really running and available, and when did their
  services last start?
  READ-ONLY. Run on a management server (OperationsManager module), elevated, with WinRM
  to the management servers.

  Why start times matter: SCOM workflows and the config service run on timers counted
  from when the service started, not from the clock. A daily event that creeps by
  ~30-60 seconds a day usually lines up with a service start time.

  Examples:
    .\Get-PoolSnapshot.ps1
    .\Get-PoolSnapshot.ps1 -ManagementServers ms01.corp.contoso.com,ms02.corp.contoso.com

  Output (C:\Temp\SCOMDiag\PoolSnapshot_<time>\):
    Pools.txt       every resource pool: members, observers, default-observer setting
    Availability.txt  Health Service IsAvailable / health state for each management server
    Services.txt    SCOM service status per management server
    Processes.txt   start time of HealthService, cshost, SDK service and MonitoringHost count
#>
param(
    [string[]]$ManagementServers,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
Import-Module OperationsManager -ErrorAction Stop
if (-not $ManagementServers) {
    $ManagementServers = @(Get-SCOMManagementServer | Where-Object { -not $_.IsGateway } | ForEach-Object DisplayName)
}
$out = Join-Path $OutRoot ('PoolSnapshot_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null

# ---- Pools ----
$pools = foreach ($p in Get-SCOMResourcePool) {
    $obs = ''
    try { $obs = (@($p.Observers) | ForEach-Object DisplayName) -join ', ' } catch {}
    $useDefault = ''
    if ($p.PSObject.Properties['UseDefaultObserver']) { $useDefault = $p.UseDefaultObserver }
    [pscustomobject]@{
        Pool               = $p.DisplayName
        Members            = (@($p.Members) | ForEach-Object DisplayName) -join ', '
        MemberCount        = @($p.Members).Count
        Observers          = $obs
        UseDefaultObserver = $useDefault
        IsDynamic          = $p.IsDynamic
    }
}
$pools | Format-List | Out-File (Join-Path $out 'Pools.txt') -Width 300

# ---- Availability (grey = IsAvailable False) ----
$hsInst = @{}
foreach ($i in (Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthService' | Get-SCOMClassInstance)) { $hsInst[$i.DisplayName] = $i }
$wInst = @{}
foreach ($i in (Get-SCOMClass -Name 'Microsoft.SystemCenter.HealthServiceWatcher' | Get-SCOMClassInstance)) { $wInst[$i.DisplayName] = $i }
$avail = foreach ($m in @(Get-SCOMManagementServer | ForEach-Object DisplayName)) {
    $h = $hsInst[$m]; $w = $wInst[$m]
    [pscustomobject]@{
        Server             = $m
        HS_IsAvailable     = if ($h) { $h.IsAvailable } else { '(not found)' }
        HS_HealthState     = if ($h) { $h.HealthState } else { '' }
        Watcher_Health     = if ($w) { $w.HealthState } else { '(not found)' }
        LastAvailChange    = if ($h -and $h.AvailabilityLastModified) { $h.AvailabilityLastModified.ToLocalTime() } else { '' }
    }
}
$avail | Format-Table -AutoSize | Out-File (Join-Path $out 'Availability.txt') -Width 300

# ---- Services and process start times ----
$svc = @(); $proc = @()
foreach ($m in $ManagementServers) {
    $r = Invoke-Command -ComputerName $m -ErrorAction SilentlyContinue -ScriptBlock {
        $s = Get-Service -Name HealthService, OMSDK, cshost -ErrorAction SilentlyContinue |
             Select-Object Name, DisplayName, Status, StartType
        $p = Get-CimInstance Win32_Process -Filter "Name='HealthService.exe' OR Name='cshost.exe' OR Name='Microsoft.Mom.Sdk.ServiceHost.exe' OR Name='MonitoringHost.exe'" |
             Select-Object Name, ProcessId, CreationDate, WorkingSetSize
        [pscustomobject]@{ Services = $s; Processes = $p }
    }
    if (-not $r) { $svc += [pscustomobject]@{ Server = $m; Name = '(WinRM failed)' }; continue }
    foreach ($s in $r.Services) { $svc += [pscustomobject]@{ Server = $m; Name = $s.Name; DisplayName = $s.DisplayName; Status = "$($s.Status)"; StartType = "$($s.StartType)" } }
    foreach ($n in 'HealthService.exe', 'cshost.exe', 'Microsoft.Mom.Sdk.ServiceHost.exe') {
        $x = @($r.Processes | Where-Object Name -eq $n)
        $proc += [pscustomobject]@{
            Server  = $m
            Process = $n
            Started = if ($x) { ($x | Sort-Object CreationDate | Select-Object -First 1).CreationDate } else { '(not running)' }
            MemMB   = if ($x) { [math]::Round(($x | Measure-Object WorkingSetSize -Sum).Sum / 1MB) } else { '' }
        }
    }
    $mh = @($r.Processes | Where-Object Name -eq 'MonitoringHost.exe')
    $proc += [pscustomobject]@{ Server = $m; Process = "MonitoringHost.exe x$($mh.Count)"; Started = ''; MemMB = [math]::Round(($mh | Measure-Object WorkingSetSize -Sum).Sum / 1MB) }
}
$svc  | Format-Table -AutoSize | Out-File (Join-Path $out 'Services.txt') -Width 300
$proc | Format-Table -AutoSize | Out-File (Join-Path $out 'Processes.txt') -Width 300

Write-Host 'Resource pools:'
$pools | Format-Table Pool, MemberCount, Members, Observers, UseDefaultObserver -AutoSize -Wrap
Write-Host 'Management server availability (grey = HS_IsAvailable False):'
$avail | Format-Table -AutoSize
Write-Host 'SCOM services:'
$svc | Format-Table -AutoSize
Write-Host 'Process start times:'
$proc | Format-Table -AutoSize
Write-Host "Output: $out"
