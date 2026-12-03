<#
  SQL access test from a SCOM management server.
  READ-ONLY. Run on each management server, elevated.
  Reads the configured OperationsManager and OperationsManagerDW server names from the
  management server registry, then tests: DNS, TCP port, and a Windows-authenticated
  database connection AS THE IDENTITY RUNNING THE SCRIPT.

  Run it once as yourself. To test as a SCOM service identity (SDK/DAS, DW Write),
  use your approved method (e.g. runas /user:DOMAIN\account if policy allows).
  Every run records which identity it used, so each result file is labelled.

  -OpsDbPort / -DwPort: confirm the real SQL listener ports with the DBA first.
  -Label: optional name for the output folder (use with runas /netonly, where the local
  identity stays yours but SQL sees the other account; SqlLogin records what SQL saw).
  Output: C:\Temp\SCOMDiag\SqlConn_<host>_<identity or label>_<time>.zip
#>
param(
    [int]$OpsDbPort = 1433,
    [int]$DwPort    = 1433,
    [string]$OutRoot = 'C:\Temp\SCOMDiag',
    [int]$DaysBack   = 14,
    [string]$Label   = ''
)
$ErrorActionPreference = 'Continue'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$tag = $me -replace '[\\/]','_'; if ($Label) { $tag = $Label -replace '[\\/ ]','_' }
$out = Join-Path $OutRoot ('SqlConn_' + $env:COMPUTERNAME + '_' + $tag + '_' + $stamp)
New-Item -ItemType Directory -Path $out -Force | Out-Null
$log = Join-Path $out 'SqlConn_Results.txt'
function W([string]$t) { Add-Content $log $t }
function TS { $n = Get-Date; 'Local ' + $n.ToString('yyyy-MM-dd HH:mm:ss zzz') + ' | UTC ' + $n.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z' }

W ('Source server : ' + $env:COMPUTERNAME)
W ('Identity      : ' + $me)
if ($Label) { W ('Label         : ' + $Label + '  (see SqlLogin below for the identity SQL saw)') }
W ('Started       : ' + (TS))
W ''

# Configured database targets
$setup = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft Operations Manager\3.0\Setup' -ErrorAction SilentlyContinue
$targets = @(
    [pscustomobject]@{ Role = 'OperationsManager';   Server = $setup.DatabaseServerName;              Db = $setup.DatabaseName;              Port = $OpsDbPort },
    [pscustomobject]@{ Role = 'OperationsManagerDW'; Server = $setup.DataWarehouseDBServerName;       Db = $setup.DataWarehouseDBName;       Port = $DwPort }
)

$results = foreach ($t in $targets) {
    $srv = '' + $t.Server; $port = $t.Port
    if ($srv -match ',(\d+)$') { $port = [int]$Matches[1]; $srv = $srv -replace ',\d+$','' }
    $hostOnly = ($srv -split '\\')[0]
    $r = [ordered]@{ Time = (TS); Source = $env:COMPUTERNAME; Identity = $me; Role = $t.Role; ConfiguredServer = $t.Server; Database = $t.Db; Port = $port;
                     DnsResult = ''; TcpOpen = ''; SqlConnect = ''; SqlLogin = ''; AuthScheme = ''; Error = '' }
    try { $r.DnsResult = ((Resolve-DnsName $hostOnly -DnsOnly -ErrorAction Stop | Where-Object Type -eq 'A').IPAddress -join ';') } catch { $r.DnsResult = 'FAILED: ' + $_.Exception.Message }
    try { $c = New-Object Net.Sockets.TcpClient; $r.TcpOpen = $c.ConnectAsync($hostOnly, $port).Wait(5000) -and $c.Connected; $c.Close() } catch { $r.TcpOpen = 'FAILED: ' + $_.Exception.InnerException.Message }
    $cs = 'Server=tcp:' + $srv + ',' + $port + ';Database=' + $t.Db + ';Integrated Security=SSPI;Connect Timeout=15;Application Name=SCOMDiag-ConnTest'
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    try {
        $conn.Open(); $r.SqlConnect = 'OK'
        $cmd = $conn.CreateCommand(); $cmd.CommandText = 'SELECT SUSER_SNAME()'; $r.SqlLogin = '' + $cmd.ExecuteScalar()
        try { $cmd.CommandText = 'SELECT auth_scheme FROM sys.dm_exec_connections WHERE session_id = @@SPID'; $r.AuthScheme = '' + $cmd.ExecuteScalar() } catch { $r.AuthScheme = 'n/a (no VIEW SERVER STATE)' }
    } catch {
        $r.SqlConnect = 'FAILED'; $e = $_.Exception; $msgs = @(); while ($e) { $msgs += $e.Message; $e = $e.InnerException }; $r.Error = ($msgs -join ' | ')
    } finally { $conn.Dispose() }
    [pscustomobject]$r
}
$results | Export-Csv (Join-Path $out 'SqlConn_Tests.csv') -NoTypeInformation
W ($results | Format-List | Out-String -Width 300)

# SQL SPNs (Kerberos) for each SQL host
foreach ($t in $targets) {
    $h = (('' + $t.Server) -split '[\\,]')[0]
    try { $fq = [Net.Dns]::GetHostEntry($h).HostName } catch { $fq = $h }
    W ('===== setspn -Q MSSQLSvc/' + $fq + '* =====')
    W ((setspn -Q ('MSSQLSvc/' + $fq + '*') 2>&1) | Out-String)
}

# SCOM service identities on this management server
W '===== SCOM service identities ====='
W ((Get-CimInstance Win32_Service | Where-Object { $_.Name -in 'HealthService','OMSDK','cshost' } | Format-Table Name, StartName, State -AutoSize) | Out-String)

# Run As accounts and profiles (associations: see note at end)
try {
    Import-Module OperationsManager -ErrorAction Stop
    Get-SCOMRunAsAccount | Select-Object Name, AccountType, Domain, UserName | Export-Csv (Join-Path $out 'RunAsAccounts.csv') -NoTypeInformation
    Get-SCOMRunAsProfile | Where-Object { $_.DisplayName -like '*Data Warehouse*' -or $_.DisplayName -like '*Reporting*' } | Select-Object DisplayName, Name | Export-Csv (Join-Path $out 'RunAsProfiles_DW.csv') -NoTypeInformation
} catch { W ('Run As export skipped: ' + $_.Exception.Message) }

# Relevant Operations Manager events
$ids = 2115,29181,31551,31552,31553,31557,31561,31567,31569,33333,26319
$ev = Get-WinEvent -FilterHashtable @{ LogName = 'Operations Manager'; Id = $ids; StartTime = (Get-Date).AddDays(-$DaysBack) } -ErrorAction SilentlyContinue
$ev | Select-Object @{n='TimeLocal';e={$_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss zzz')}}, @{n='TimeUTC';e={$_.TimeCreated.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')}}, Id, LevelDisplayName, @{n='Message';e={($_.Message -replace '\s+',' ')}} |
    Export-Csv (Join-Path $out 'OpsMgr_KeyEvents.csv') -NoTypeInformation
W '===== Key Operations Manager event counts ====='
W (($ev | Group-Object Id | Sort-Object Name | Format-Table Name, Count -AutoSize) | Out-String)

# Full logs, exported now before they roll
wevtutil epl 'Operations Manager' (Join-Path $out 'OperationsManager.evtx')
wevtutil epl System (Join-Path $out 'System.evtx')
wevtutil epl Application (Join-Path $out 'Application.evtx')

W ''
W 'MANUAL: Run As profile associations are not exposed cleanly by cmdlet. Screenshot Administration > Run As Configuration > Profiles >'
W '  "Data Warehouse Account", "Data Warehouse Report Deployment Account", "Data Warehouse SQL Server Authentication Account" (Run As Accounts tab) and add to this folder.'
W ('Finished      : ' + (TS))

Compress-Archive -Path (Join-Path $out '*') -DestinationPath ($out + '.zip') -Force
Write-Host ('Done: ' + $out + '.zip')
if ([Environment]::UserInteractive) { notepad $log }
