<#
  Lists the processes that started on a server during a time window, with their parent
  process and command line, from Security event 4688 (and Sysmon event 1 if Sysmon is
  installed). Use it to find what runs at the same clock time every morning.
  READ-ONLY. Run elevated on the target server itself (runs locally), or from any box
  with WinRM to it.

  Needs process-creation auditing. The script reports whether "Process Creation" auditing
  is on, whether command lines are recorded, and how far back the Security log reaches,
  so an empty result can be told apart from "nothing was logged". If it isn't on, use the
  EDR console (e.g. a Falcon Event Search for process executions) for the same window.

  Examples:
    .\Get-ProcessLaunches.ps1 -Start '2026-12-09 08:04'
    .\Get-ProcessLaunches.ps1 -ComputerName ms01.corp.contoso.com -Start '2026-12-08 08:04' -Minutes 8

  Output (C:\Temp\SCOMDiag\ProcessLaunches_<server>_<yyyyMMdd_HHmm>\):
    Launches.csv    every process start: time, source, process, parent, the account it runs as
                    (RunAs), the account that started it (CreatedBy), command line
    Summary.txt     audit status, Security log reach, launches per process
#>
param(
    [string]$ComputerName = $env:COMPUTERNAME,
    [Parameter(Mandatory)][datetime]$Start,
    [int]$Minutes = 6,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
$end = $Start.AddMinutes($Minutes)
$short = ($ComputerName -split '\.')[0]
$out = Join-Path $OutRoot ('ProcessLaunches_' + $short + '_' + $Start.ToString('yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null

$collect = {
    param($Start, $End)
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        $audit = (auditpol /get /subcategory:"Process Creation" 2>$null | Select-String 'Process Creation') -replace '\s{2,}', ' '
        $cmdLine = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit').ProcessCreationIncludeCmdLine_Enabled
        $oldest = (Get-WinEvent -LogName Security -MaxEvents 1 -Oldest).TimeCreated

        $rows = @()
        foreach ($e in Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4688; StartTime = $Start; EndTime = $End }) {
            $d = @{}
            foreach ($n in ([xml]$e.ToXml()).Event.EventData.Data) { $d[$n.Name] = $n.'#text' }
            $rows += [pscustomobject]@{
                Time    = $e.TimeCreated
                Source  = 'Security 4688'
                Process = $d.NewProcessName
                Parent  = $d.ParentProcessName
                Cmd     = $d.CommandLine
                RunAs   = $(if ($d.TargetUserName -and $d.TargetUserName -ne '-') { '{0}\{1}' -f $d.TargetDomainName, $d.TargetUserName } else { '' })
                CreatedBy = ('{0}\{1}' -f $d.SubjectDomainName, $d.SubjectUserName)
            }
        }
        $sysmon = $false
        if (Get-WinEvent -ListLog 'Microsoft-Windows-Sysmon/Operational') {
            $sysmon = $true
            foreach ($e in Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Sysmon/Operational'; Id = 1; StartTime = $Start; EndTime = $End }) {
                $d = @{}
                foreach ($n in ([xml]$e.ToXml()).Event.EventData.Data) { $d[$n.Name] = $n.'#text' }
                $rows += [pscustomobject]@{
                    Time = $e.TimeCreated; Source = 'Sysmon 1'; Process = $d.Image; Parent = $d.ParentImage
                    Cmd = $d.CommandLine; RunAs = $d.User; CreatedBy = $d.ParentUser
                }
            }
        }
        [pscustomobject]@{ Audit = "$audit".Trim(); CmdLine = $cmdLine; Oldest = $oldest; Sysmon = $sysmon; Rows = $rows }
    } catch {
        [pscustomobject]@{ Error = ('{0} (script block line {1})' -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber) }
    }
}

$isLocal = $ComputerName -in @('localhost', '.', $env:COMPUTERNAME) -or $ComputerName -like "$env:COMPUTERNAME.*"
$rerr = $null
if ($isLocal) { $r = & $collect $Start $end }
else { $r = Invoke-Command -ComputerName $ComputerName -ArgumentList $Start, $end -ScriptBlock $collect -ErrorVariable rerr }
if ($r -and $r.Error) { Write-Host "Collection failed: $($r.Error)" -ForegroundColor Red; return }
if (-not $r) {
    Write-Host "No result from $ComputerName." -ForegroundColor Red
    if ($rerr) { $rerr | ForEach-Object { Write-Host $_ -ForegroundColor Red } }
    return
}

$rows = @($r.Rows | Sort-Object Time)
$rows | Select-Object @{n='Time';e={$_.Time.ToString('yyyy-MM-dd HH:mm:ss')}}, Source, Process, Parent, RunAs, CreatedBy, Cmd |
    Export-Csv (Join-Path $out 'Launches.csv') -NoTypeInformation

$summary = @(
    "Server: $ComputerName   Window: $Start to $end"
    "Process Creation auditing: $(if ($r.Audit) { $r.Audit } else { '(could not read auditpol)' })"
    "Command lines recorded: $(if ($r.CmdLine -eq 1) { 'yes' } else { 'no (ProcessCreationIncludeCmdLine_Enabled not set)' })"
    "Security log oldest event: $($r.Oldest)"
    "Sysmon installed: $($r.Sysmon)"
    "Process starts found: $($rows.Count)"
)
$summary | Out-File (Join-Path $out 'Summary.txt')
$rows | Group-Object { if ($_.Process) { Split-Path $_.Process -Leaf } else { '(unknown)' } } | Sort-Object Count -Descending |
    Select-Object Count, @{n='Process';e={$_.Name}} | Format-Table -AutoSize | Out-File (Join-Path $out 'Summary.txt') -Append

$summary | ForEach-Object { Write-Host $_ }
if ($r.Oldest -and $r.Oldest -gt $Start) {
    Write-Host 'The Security log does not reach back to this window; check the EDR console or Splunk instead.' -ForegroundColor Yellow
}
if ($rows.Count -eq 0 -and $r.Audit -notmatch 'Success') {
    Write-Host 'Process Creation auditing looks off, so an empty result proves nothing. Use the EDR console instead.' -ForegroundColor Yellow
}
Write-Host ''
if ($rows) {
    $rows | Format-Table @{n='Time';e={$_.Time.ToString('HH:mm:ss')}},
        @{n='Process';e={ if ($_.Process) { Split-Path $_.Process -Leaf } }}, @{n='Parent';e={ if ($_.Parent) { Split-Path $_.Parent -Leaf } }}, RunAs, Cmd -AutoSize -Wrap
}
Write-Host "Output: $out"
