<#
  Collects domain authentication evidence from one server (secure channel, DC locator,
  time sync, DNS SRV records, Kerberos tickets, auth/time events).
  READ-ONLY. Does not reset the secure channel or machine password.
  Run on the server being checked, in an elevated PowerShell (AD admin or server admin).
  Output: C:\Temp\SCOMDiag\DomainAuth_<host>_<time>.zip
#>
param(
    [string]$Domain  = $env:USERDOMAIN,   # NetBIOS domain name
    [string]$OutRoot = 'C:\Temp\SCOMDiag',
    [int]$DaysBack   = 30
)
$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$out = Join-Path $OutRoot ('DomainAuth_' + $env:COMPUTERNAME + '_' + $stamp)
New-Item -ItemType Directory -Path $out -Force | Out-Null
$log = Join-Path $out 'DomainAuth_Results.txt'

function Run([string]$Title, [scriptblock]$Block) {
    $now = Get-Date
    Add-Content $log ('===== ' + $Title + ' | Local ' + $now.ToString('yyyy-MM-dd HH:mm:ss zzz') + ' | UTC ' + $now.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z =====')
    try { Add-Content $log ((& $Block *>&1) | Out-String -Width 300) }
    catch { Add-Content $log ('ERROR: ' + $_.Exception.Message) }
    Add-Content $log ''
}

$dnsDomain = (Get-CimInstance Win32_ComputerSystem).Domain

Run 'Computer / domain / identity' { Get-CimInstance Win32_ComputerSystem | Select-Object Name, Domain, PartOfDomain | Format-List; whoami }
Run ('nltest /sc_query:' + $Domain)  { nltest /sc_query:$Domain }
Run ('nltest /dsgetdc:' + $Domain)   { nltest /dsgetdc:$Domain }
Run 'Test-ComputerSecureChannel -Verbose' { Test-ComputerSecureChannel -Verbose }
Run 'w32tm /query /status' { w32tm /query /status }
Run 'w32tm /query /source' { w32tm /query /source }
Run 'w32tm /query /peers'  { w32tm /query /peers }
Run 'DNS client servers' { Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object ServerAddresses | Format-Table InterfaceAlias, ServerAddresses -AutoSize }

# DC SRV records against each configured DNS server
$dnsServers = (Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object ServerAddresses).ServerAddresses | Select-Object -Unique
foreach ($s in $dnsServers) {
    Run ('DC SRV records via DNS ' + $s) {
        Resolve-DnsName ('_ldap._tcp.dc._msdcs.' + $dnsDomain) -Type SRV -Server $s -DnsOnly | Format-Table Name, NameTarget, Port, Priority -AutoSize
        Resolve-DnsName ('_kerberos._tcp.' + $dnsDomain) -Type SRV -Server $s -DnsOnly | Format-Table Name, NameTarget, Port -AutoSize
    }
}
Run 'Machine (SYSTEM) Kerberos tickets' { klist -li 0x3e7 }

# Auth / time related System events
$providers = 'NETLOGON','Microsoft-Windows-Security-Kerberos','LsaSrv','Microsoft-Windows-Time-Service'
$ev = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $providers; StartTime = (Get-Date).AddDays(-$DaysBack) } -ErrorAction SilentlyContinue
$ev | Select-Object @{n='TimeLocal';e={$_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss zzz')}}, @{n='TimeUTC';e={$_.TimeCreated.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')}}, Id, ProviderName, LevelDisplayName, @{n='Message';e={($_.Message -replace '\s+',' ')}} |
    Export-Csv (Join-Path $out 'System_AuthTimeEvents.csv') -NoTypeInformation
Run 'Auth/time event counts by Id' { $ev | Group-Object ProviderName, Id | Sort-Object Count -Descending | Format-Table Count, Name -AutoSize }

# Full logs
wevtutil epl System (Join-Path $out 'System.evtx')
wevtutil epl Application (Join-Path $out 'Application.evtx')

Compress-Archive -Path (Join-Path $out '*') -DestinationPath ($out + '.zip') -Force
Write-Host ('Done: ' + $out + '.zip')
notepad $log
