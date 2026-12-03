<#
  Records how far back the Operations Manager event log reaches on this server,
  and lists any archived copies. Read-only. Run on each management server.
  Output: C:\Temp\SCOMDiag\<SERVER>_OpsMgrLogCoverage.txt
#>
param([string]$OutRoot = 'C:\Temp\SCOMDiag')
New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
$f = Join-Path $OutRoot "$($env:COMPUTERNAME)_OpsMgrLogCoverage.txt"
"Server: $env:COMPUTERNAME   Checked: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')" | Out-File $f
"Oldest event in the live Operations Manager log:" | Out-File $f -Append
Get-WinEvent -LogName 'Operations Manager' -Oldest -MaxEvents 1 | Format-List TimeCreated, Id | Out-File $f -Append
"Archived Operations Manager logs:" | Out-File $f -Append
$arc = Get-ChildItem 'C:\Windows\System32\winevt\Logs\Archive-Operations*' -ErrorAction SilentlyContinue
if ($arc) { $arc | Format-Table Name, LastWriteTime, Length -AutoSize | Out-File $f -Append } else { 'None found' | Out-File $f -Append }
Get-Content $f
