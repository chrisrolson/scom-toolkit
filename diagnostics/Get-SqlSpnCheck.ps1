<#
  SQL Server SPN / service account evidence. Read-only. Run on each SQL server, elevated.
  Records: SQL service accounts, the TCP port SQL is listening on, SPN messages in the
  current SQL error log, SPNs registered for this host, and SPNs held by each service account.
  Output: C:\Temp\SCOMDiag\<SERVER>_SPN_Check.txt
#>
param([string]$OutRoot = 'C:\Temp\SCOMDiag')
New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
$f = Join-Path $OutRoot "$($env:COMPUTERNAME)_SPN_Check.txt"
function H($t) { "`r`n===== $t =====" | Out-File $f -Append }
"Server: $env:COMPUTERNAME   Checked: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')" | Out-File $f
H 'SQL Windows services'
Get-CimInstance Win32_Service | Where-Object Name -like '*SQL*' | Format-Table Name, StartName, State -AutoSize | Out-File $f -Append
H 'SQL services (sys.dm_server_services)'
sqlcmd -S localhost -E -W -s "|" -Q "SET NOCOUNT ON; SELECT servicename, service_account, status_desc FROM sys.dm_server_services" | Out-File $f -Append
H 'SQL TCP port in use'
sqlcmd -S localhost -E -W -s "|" -Q "SET NOCOUNT ON; SELECT DISTINCT local_net_address, local_tcp_port FROM sys.dm_exec_connections WHERE local_tcp_port IS NOT NULL" | Out-File $f -Append
H 'SPN messages in current SQL error log'
sqlcmd -S localhost -E -W -s "|" -Q "EXEC xp_readerrorlog 0, 1, N'SPN'" | Out-File $f -Append
$fq = [Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName
foreach ($q in "MSSQLSvc/$($env:COMPUTERNAME)*", "MSSQLSvc/$fq*") { H "setspn -Q $q"; setspn -Q $q 2>&1 | Out-File $f -Append }
$accts = Get-CimInstance Win32_Service | Where-Object { $_.Name -like 'MSSQL*' } | Select-Object -ExpandProperty StartName -Unique
foreach ($a in $accts) {
    $t = if ($a -match 'LocalSystem|NT Service|NT AUTHORITY') { $env:COMPUTERNAME } else { $a }
    H "setspn -L $t  (service account: $a)"; setspn -L $t 2>&1 | Out-File $f -Append
}
notepad $f
