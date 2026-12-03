<#
  Finds agents still carrying a retired management group's configuration.
  Default is REPORT ONLY. Run on a management server for agents in its domain; for agents in
  other domains, run from a machine in that domain with -ComputerName and -Credential.

  -Remove : removes OldMG from agents that ALSO have NewMG, then reloads agent config.
            No service restart, no cache flush. Run any agent-state capture first.
  Example:
    .\Find-RetiredMGConfig.ps1 -OldMG OLDMG -NewMG NEWMG -RetiredServers oldms01,oldms02
    .\Find-RetiredMGConfig.ps1 -OldMG OLDMG -NewMG NEWMG -ComputerName (Get-Content .\agents.txt) -Credential (Get-Credential)
  Output: C:\Temp\SCOMDiag\RetiredConfig_<time>.csv
#>
param(
    [string[]]$ComputerName,
    [System.Management.Automation.PSCredential]$Credential,
    [Parameter(Mandatory)][string]$OldMG,
    [Parameter(Mandatory)][string]$NewMG,
    [string[]]$RetiredServers = @(),   # short names of retired management servers, e.g. 'oldms01','oldms02'
    [switch]$Remove,
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
if (-not $ComputerName) { Import-Module OperationsManager; $ComputerName = (Get-SCOMAgent).DisplayName }
$ic = @{ ComputerName = $ComputerName; ThrottleLimit = 25; ErrorAction = 'SilentlyContinue'; ErrorVariable = 'errs'; ArgumentList = $OldMG, $NewMG, $RetiredServers, [bool]$Remove }
if ($Credential) { $ic.Credential = $Credential }
$res = Invoke-Command @ic -ScriptBlock { param($old, $new, $retired, $doRemove)
    $c = New-Object -ComObject AgentConfigManager.MgmtSvcCfg
    $mgs = @($c.GetManagementGroups())
    $list = ($mgs | ForEach-Object { $_.ManagementGroupName + '@' + $_.ManagementServer }) -join '; '
    $hasOld = [bool]($mgs | Where-Object { $_.ManagementGroupName -eq $old })
    $hasNew = [bool]($mgs | Where-Object { $_.ManagementGroupName -eq $new })
    $retiredHit = [bool]($mgs | Where-Object { $s = $_.ManagementServer; $retired | Where-Object { $s -like ($_ + '*') } })
    $action = 'none'
    if ($doRemove -and $hasOld) {
        if ($hasNew) { try { $c.RemoveManagementGroup($old); $c.ReloadConfiguration(); $action = 'REMOVED ' + $old } catch { $action = 'REMOVE FAILED: ' + $_.Exception.Message } }
        else { $action = 'SKIPPED: no ' + $new + ' (would leave agent with no MG)' }
    }
    [pscustomobject]@{ HasOldMG = $hasOld; HasNewMG = $hasNew; PointsAtRetiredServer = $retiredHit; ManagementGroups = $list; Action = $action }
}
$rows = @($res | Select-Object @{n='Agent';e={$_.PSComputerName}}, HasOldMG, HasNewMG, PointsAtRetiredServer, ManagementGroups, Action)
$rows += $errs | ForEach-Object { [pscustomobject]@{ Agent = $_.TargetObject; HasOldMG = ''; HasNewMG = ''; PointsAtRetiredServer = ''; ManagementGroups = 'UNREACHABLE: ' + $_.Exception.Message.Split('.')[0]; Action = 'check by hand' } }
$file = Join-Path $OutRoot ('RetiredConfig_' + (Get-Date -Format 'yyyyMMdd_HHmm') + '.csv')
$rows | Export-Csv $file -NoTypeInformation
'Still has ' + $OldMG + ': ' + @($rows | Where-Object { $_.HasOldMG -eq $true }).Count
'Points at retired server: ' + @($rows | Where-Object { $_.PointsAtRetiredServer -eq $true }).Count
'Unreachable: ' + @($rows | Where-Object { $_.ManagementGroups -like 'UNREACHABLE*' }).Count
'Report: ' + $file
