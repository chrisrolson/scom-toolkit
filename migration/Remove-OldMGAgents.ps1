<#
.SYNOPSIS
  Deletes agents from the OLD management group that were successfully cut over.

.DESCRIPTION
  Run on a management server in the OLD management group, in the Operations Manager Shell.
  Reads one or more Remove-OldMG LIVE logs and deletes ONLY agents marked "DONE".
  SKIP / WINRM FAILED / ERROR / DRYRUN agents are never touched.
  Log lines use the short computer name, so matching is on the short name of each agent's FQDN.

.EXAMPLE
  .\Remove-OldMGAgents.ps1 -LogFile C:\Temp\RemoveOldMG_batch1_LIVE_0930.txt -DryRun
  .\Remove-OldMGAgents.ps1 -LogFile C:\Temp\RemoveOldMG_batch1_LIVE_0930.txt
  .\Remove-OldMGAgents.ps1 -LogFile (Get-ChildItem C:\Temp\RemoveOldMG_*_LIVE_*.txt).FullName
#>
param(
    [Parameter(Mandatory)][string[]]$LogFile,
    [switch]$DryRun
)

Import-Module OperationsManager -ErrorAction Stop

# Collect short names marked DONE
$done = foreach ($f in $LogFile) {
    Get-Content $f | Where-Object { $_ -match '^(\S+) -- DONE' } | ForEach-Object { $Matches[1].ToUpper() }
}
$done = $done | Sort-Object -Unique
if (-not $done) { Write-Warning 'No DONE entries found in the log(s).'; return }

# Match against agents in the old MG by short name
$agents = Get-SCOMAgent | Where-Object { $done -contains ($_.DisplayName.Split('.')[0].ToUpper()) }
$matched  = $agents | ForEach-Object { $_.DisplayName.Split('.')[0].ToUpper() }
$notFound = $done | Where-Object { $matched -notcontains $_ }

$out = @()
$out += "Mode: $(if ($DryRun) {'DRYRUN'} else {'LIVE'})  DONE in logs: $($done.Count)  Matched in old MG: $(@($agents).Count)  Not found: $(@($notFound).Count)"
$out += ''
$out += $agents | Sort-Object DisplayName | ForEach-Object { "$($_.DisplayName) -- $(if ($DryRun) {'WOULD DELETE'} else {'DELETE'})" }
if ($notFound) { $out += ''; $out += 'Not found in old MG (already deleted?):'; $out += $notFound | ForEach-Object { "  $_" } }

if (-not $DryRun -and $agents) {
    try {
        $list = New-Object 'System.Collections.Generic.List[Microsoft.EnterpriseManagement.Administration.AgentManagedComputer]'
        $agents | ForEach-Object { $list.Add($_) }
        (Get-SCOMManagementGroup).GetAdministration().DeleteAgentManagedComputers($list)
        $out += ''; $out += "Deleted $($list.Count) agents."
    } catch {
        $out += ''; $out += "DELETE FAILED: $($_.Exception.Message)"
    }
}

$log = "C:\Temp\DeleteOldMGAgents_$(if ($DryRun) {'DRYRUN'} else {'LIVE'})_$(Get-Date -Format HHmm).txt"
New-Item -ItemType Directory -Path C:\Temp -Force | Out-Null
$out | Out-File $log
notepad $log
